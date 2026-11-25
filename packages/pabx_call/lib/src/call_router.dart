import 'dart:convert';
import 'dart:io';

import 'package:pabx_core/pabx_core.dart';
import 'package:pabx_dialplan/pabx_dialplan.dart';
import 'package:pabx_store/pabx_store.dart';
import 'package:sip_auth/sip_auth.dart';
import 'package:sip_b2bua/sip_b2bua.dart';
import 'package:sip_core/sip_core.dart';
import 'package:sip_registrar/sip_registrar.dart';
import 'package:sip_transport/sip_transport.dart';

/// Resolves a trunk host name to an address. `null` when it can't.
typedef HostResolver = Future<InternetAddress?> Function(String host);

Future<InternetAddress?> _defaultResolver(String host) async {
  final literal = InternetAddress.tryParse(host);
  if (literal != null) return literal;
  try {
    final found = await InternetAddress.lookup(host);
    return found.isEmpty ? null : found.first;
  } on SocketException {
    return null;
  }
}

/// [DialplanDirectory] backed by a [PabxStore].
final class StoreDialplanDirectory implements DialplanDirectory {
  const StoreDialplanDirectory(this.store);
  final PabxStore store;

  @override
  Future<Extension?> extension(ExtensionNumber number) =>
      store.extensions.byNumber(number);

  @override
  Future<Trunk?> trunk(TrunkId id) => store.trunks.byId(id);

  @override
  Future<InboundRoute?> inboundRoute(E164Number number) =>
      store.inboundRoutes.byNumber(number);
}

/// The PBX's [B2buaRouteFn] (decision D-007): turns an inbound INVITE into
/// a B2BUA route, fork or rejection.
///
/// 1. **Origin.** A source address matching an enabled trunk's host is
///    that trunk and is trusted without authentication. Anything else
///    must be an extension: it answers a 407 digest challenge, and the
///    digest username must be the `From` user (else 403).
/// 2. **Dial plan.** The Request-URI user is routed by [Dialplan].
/// 3. **Target.** An extension rings every live registered device. One
///    device gives a [B2buaRoute], several give a parallel [B2buaFork],
///    and none gives 480. A trunk gets a [B2buaRoute] to its resolved
///    host, with the caller ID chosen by the dial plan.
///
/// Devices are reached over the flow they registered on ([Binding.source]):
/// same transport, address and port, which works behind NAT and for
/// WebSocket clients. Bindings without a source fall back to their Contact
/// URI. Destinations whose transport the PBX does not listen on
/// ([transports]) are skipped; a trunk on such a transport gets 503.
/// Each extension's [SrtpPolicy] is checked against the SDP offer: a
/// `required` caller or callee needs `a=crypto` in it, and an `off`
/// callee can't take an `RTP/SAVP` offer. Both get 488.
///
/// Publishes [CallStarted] for every INVITE that is routed.
final class CallRouter {
  CallRouter({
    required this.config,
    required this.store,
    required this.locations,
    required this.dialplan,
    required this.authenticator,
    required this.events,
    HostResolver? resolveHost,
    DateTime Function()? clock,
    this.transports = const {TransportProtocol.udp},
  })  : _resolve = resolveHost ?? _defaultResolver,
        _clock = clock ?? DateTime.now;

  final PabxConfig config;
  final PabxStore store;
  final LocationService locations;
  final Dialplan dialplan;

  /// Challenger for the PBX realm, normally backed by
  /// [extensionPasswordLookup].
  final DigestChallenger authenticator;
  final EventBus events;
  final HostResolver _resolve;
  final DateTime Function() _clock;

  /// Transports the PBX has listeners for.
  final Set<TransportProtocol> transports;

  Future<B2buaRouteResult?> route(InboundSipMessage inbound) async {
    final req = inbound.message as SipRequest;
    final String? dialled;
    final NameAddr from;
    try {
      dialled = SipUri.parse(req.requestUri).user;
      from = req.parseFrom();
    } on SipParseError {
      return const B2buaReject(400, 'Bad Request');
    }
    if (dialled == null) return const B2buaReject(484, 'Address Incomplete');

    final origin = await _origin(inbound, req, from);
    if (origin case _Rejected(:final reject)) return reject;
    final callOrigin = (origin as _Identified).origin;

    final decision = await dialplan.route(callOrigin, dialled);
    events.emit(
      CallStarted(
        _clock(),
        callId: req.callId ?? '',
        from: from.uri.toString(),
        to: dialled,
      ),
    );
    final offer = _SrtpOffer.of(req);
    if (callOrigin case FromExtension(:final extension)
        when extension.srtp == SrtpPolicy.required && !offer.hasCrypto) {
      return _notAcceptable;
    }
    return switch (decision) {
      Reject(:final status, :final reason) => B2buaReject(status, reason),
      ToExtension(:final extension) => offer.acceptableTo(extension)
          ? _toExtension(extension, _callerIdentity(callOrigin, from))
          : _notAcceptable,
      ToTrunk() => _toTrunk(decision, callOrigin),
    };
  }

  Future<_Origin> _origin(
    InboundSipMessage inbound,
    SipRequest req,
    NameAddr from,
  ) async {
    final trunks = await store.trunks.byHost(inbound.source.address.address);
    for (final trunk in trunks) {
      if (trunk.enabled) return _Identified(FromTrunk(trunk));
    }

    final verdict = await authenticator.verifyRequest(
      req,
      headerName: 'proxy-authorization',
    );
    if (!verdict.authenticated) {
      final challenge = authenticator.buildChallenge(
        stale: verdict.result == AuthResult.stale,
      );
      return _Rejected(
        B2buaReject(
          407,
          'Proxy Authentication Required',
          extraHeaders: [MapEntry('Proxy-Authenticate', '$challenge')],
        ),
      );
    }
    final username = verdict.username!;
    final user = SipUser.tryParse(username);
    final caller = user == null ? null : await store.extensions.bySipUser(user);
    if (caller == null || from.uri.user != username) {
      return const _Rejected(B2buaReject(403, 'Forbidden'));
    }
    return _Identified(FromExtension(caller));
  }

  /// Who the callee sees: extension callers by number and display name,
  /// trunk callers as the carrier presented them.
  NameAddr _callerIdentity(CallOrigin origin, NameAddr from) =>
      switch (origin) {
        FromExtension(:final extension) => _nameAddr(
            extension.displayName,
            'sip:${extension.number}@${config.domain}',
          ),
        FromTrunk() => _nameAddr(from.displayName, from.uri.toString()),
      };

  Future<B2buaRouteResult> _toExtension(
    Extension callee,
    NameAddr caller,
  ) async {
    final aor = canonicalAor(
      SipUri.parse('sip:${callee.sipUser.value}@${config.domain}'),
    );
    final now = _clock();
    final live = (await locations.get(aor))
        .where((b) => b.expiresAt.isAfter(now))
        .toList()
      ..sort((a, b) => (b.q ?? 1.0).compareTo(a.q ?? 1.0));
    final to = _nameAddr(
      callee.displayName,
      'sip:${callee.number}@${config.domain}',
    );
    final targets = <B2buaRoute>[
      for (final binding in live)
        if (_deviceEndpoint(binding) case final destination?)
          B2buaRoute(
            destination: destination,
            requestUri: binding.contact.uri,
            to: to,
            from: caller,
            ringTimeout: config.ringTimeout,
          ),
    ];
    if (targets.isEmpty) {
      return const B2buaReject(480, 'Temporarily Unavailable');
    }
    if (targets.length == 1) return targets.single;
    return B2buaFork(targets: targets, ringTimeout: config.ringTimeout);
  }

  Future<B2buaRouteResult> _toTrunk(ToTrunk decision, CallOrigin origin) async {
    final trunk = decision.trunk;
    final protocol = switch (trunk.transport) {
      TrunkTransport.udp => TransportProtocol.udp,
      TrunkTransport.tcp => TransportProtocol.tcp,
      TrunkTransport.tls => TransportProtocol.tls,
    };
    if (!transports.contains(protocol)) {
      return const B2buaReject(503, 'Service Unavailable');
    }
    final address = await _resolve(trunk.host);
    if (address == null) return const B2buaReject(503, 'Service Unavailable');
    final dial = decision.dialString;
    final fromUser = decision.callerId?.value ??
        switch (origin) {
          FromExtension(:final extension) => extension.number.value,
          FromTrunk() => 'anonymous',
        };
    final fromDomain = trunk.fromDomain ?? trunk.host;
    return B2buaRoute(
      destination: Endpoint(
        address: address,
        port: trunk.port,
        protocol: protocol,
      ),
      requestUri: SipUri.parse(
        'sip:$dial@${trunk.host}:${trunk.port}'
        '${protocol == TransportProtocol.udp ? '' : ';transport=${protocol.token.toLowerCase()}'}',
      ),
      to: NameAddr.parse('<sip:$dial@${trunk.host}>'),
      from: NameAddr.parse('<sip:$fromUser@$fromDomain>'),
    );
  }

  /// Where to send a device's INVITE: its registration flow, else its
  /// Contact URI. `null` when the PBX can't reach it.
  Endpoint? _deviceEndpoint(Binding binding) {
    final source = binding.source;
    if (source != null) {
      return transports.contains(source.protocol) ? source : null;
    }
    final uri = binding.contact.uri;
    final protocol = switch ((uri.scheme, uri.transport)) {
      ('sips', _) || (_, 'tls') => TransportProtocol.tls,
      (_, null || 'udp') => TransportProtocol.udp,
      (_, 'tcp') => TransportProtocol.tcp,
      (_, 'ws') => TransportProtocol.ws,
      (_, 'wss') => TransportProtocol.wss,
      _ => null,
    };
    final address = InternetAddress.tryParse(uri.host);
    if (protocol == null || address == null || !transports.contains(protocol)) {
      return null;
    }
    return Endpoint(
      address: address,
      port: uri.port ?? protocol.defaultPort,
      protocol: protocol,
    );
  }

  static const _notAcceptable = B2buaReject(488, 'Not Acceptable Here');

  static NameAddr _nameAddr(String? displayName, String uri) {
    final name = displayName?.replaceAll(RegExp(r'["\\\r\n]'), '').trim();
    return NameAddr.parse(
      name == null || name.isEmpty ? '<$uri>' : '"$name" <$uri>',
    );
  }
}

sealed class _Origin {
  const _Origin();
}

final class _Identified extends _Origin {
  const _Identified(this.origin);
  final CallOrigin origin;
}

final class _Rejected extends _Origin {
  const _Rejected(this.reject);
  final B2buaReject reject;
}

/// What an INVITE's SDP offer says about SRTP on its audio stream.
final class _SrtpOffer {
  const _SrtpOffer({required this.secureProfile, required this.hasCrypto});

  factory _SrtpOffer.of(SipRequest req) {
    var inAudio = false;
    var secureProfile = false;
    var hasCrypto = false;
    for (final raw
        in utf8.decode(req.bodyBytes(), allowMalformed: true).split('\n')) {
      final line = raw.trim();
      if (line.startsWith('m=')) {
        inAudio = line.startsWith('m=audio ');
        if (inAudio) {
          final fields = line.split(RegExp(r'\s+'));
          secureProfile = fields.length > 2 && fields[2].contains('SAVP');
        }
      } else if (inAudio && line.startsWith('a=crypto:')) {
        hasCrypto = true;
      }
    }
    return _SrtpOffer(secureProfile: secureProfile, hasCrypto: hasCrypto);
  }

  /// `RTP/SAVP` (or `SAVPF`): the offerer accepts SRTP only.
  final bool secureProfile;

  /// SDES keys (`a=crypto`) are offered.
  final bool hasCrypto;

  bool acceptableTo(Extension callee) => switch (callee.srtp) {
        SrtpPolicy.off => !secureProfile,
        SrtpPolicy.optional => true,
        SrtpPolicy.required => hasCrypto,
      };
}
