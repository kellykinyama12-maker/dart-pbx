import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:typed_data';

import 'package:sip_core/sip_core.dart';
import 'package:sip_transport/sip_transport.dart';

/// Something a SIP scanner or password guesser did, for fail2ban.
final class SipGuardEvent {
  SipGuardEvent(this.kind, this.source, this.detail);

  /// `scan` or `auth-failure`.
  final String kind;
  final Endpoint source;
  final String detail;

  /// The log line fail2ban matches (`deploy/fail2ban/pabx.conf`):
  /// `sip scan from 192.0.2.7 port 5060 UDP: OPTIONS sip:1@1`.
  @override
  String toString() => 'sip $kind from ${source.address.address} '
      'port ${source.port} ${source.protocol.token}: $detail';
}

/// Spots SIP scanners and password guessing on the PBX's listeners and
/// reports them on [events]; the server logs them for fail2ban.
///
/// Passive: it only watches. Wrap each listener with [watch] (see
/// `openSipTransports`' `wrap`).
///
/// * **scan**: an out-of-dialog request whose Request-URI host is not the
///   PBX (not [domains], not one of [addresses] or a listener's address),
///   like the `OPTIONS sip:1@1` probes of SIPVicious-style scanners, or
///   one with a known scanner User-Agent.
/// * **auth-failure**: a request that carried credentials and was
///   answered 401, 407 or 403 (wrong password or unknown user), unless
///   the challenge only says the nonce went stale.
///
/// Sources for which [isTrusted] is true (trunks) are never reported.
final class SipGuard {
  SipGuard({
    required Set<String> domains,
    Set<String> addresses = const {},
    this.isTrusted,
  })  : domains = {for (final d in domains) d.toLowerCase()},
        addresses = {...addresses};

  final Set<String> domains;
  final Set<String> addresses;
  final bool Function(InternetAddress address)? isTrusted;

  final StreamController<SipGuardEvent> _events =
      StreamController.broadcast(sync: true);
  Stream<SipGuardEvent> get events => _events.stream;

  /// Requests with credentials awaiting their response, by
  /// source + Call-ID + CSeq; oldest dropped beyond [_maxPending].
  final LinkedHashMap<String, String> _pending = LinkedHashMap();
  static const _maxPending = 4096;

  static final _scannerAgents = RegExp(
    'friendly-scanner|sipvicious|sipcli|sip-scan|sipscan|sundayddr|'
    'iWar|pplsip|VaxSIPUserAgent|sipsak|smap|Cisco-SIPGateway/IOS-12',
    caseSensitive: false,
  );

  /// [listener], with its traffic inspected here; otherwise transparent.
  SipTransport watch(SipTransport listener) =>
      _GuardedTransport(listener, this);

  Future<void> close() => _events.close();

  void _inbound(InboundSipMessage m) {
    final msg = m.message;
    if (msg is! SipRequest || !_events.hasListener) return;
    if (isTrusted?.call(m.source.address) ?? false) return;
    final credentials = msg.firstHeader('authorization') ??
        msg.firstHeader('proxy-authorization');
    if (credentials != null) {
      final key = _key(m.source, msg);
      if (key != null) {
        _pending.remove(key);
        _pending[key] = '${msg.method} ${_user(credentials.value())}';
        if (_pending.length > _maxPending) {
          _pending.remove(_pending.keys.first);
        }
      }
    }
    if (_inDialog(msg)) return;
    final agent = msg.firstHeader('user-agent')?.value() ?? '';
    final host = requestUriHost(msg.requestUri);
    final foreign = host != null &&
        !domains.contains(host) &&
        !addresses.contains(host) &&
        host != m.local.address.address;
    if (foreign || _scannerAgents.hasMatch(agent)) {
      _events.add(
        SipGuardEvent(
          'scan',
          m.source,
          '${msg.method} ${msg.requestUri}'
              '${agent.isEmpty ? '' : ' (User-Agent "$agent")'}',
        ),
      );
    }
  }

  void _outbound(List<int> bytes, Endpoint destination) {
    if (_pending.isEmpty || bytes.length < 12) return;
    // "SIP/2.0 4xx": only responses to pending requests are parsed.
    if (bytes[0] != 0x53 || bytes[1] != 0x49 || bytes[2] != 0x50) return;
    final SipMessage msg;
    try {
      msg = const SipParser().parse(
        bytes is Uint8List ? bytes : Uint8List.fromList(bytes),
      );
    } on Object {
      return;
    }
    if (msg is! SipResponse || msg.statusCode < 200) return;
    final key = _key(destination, msg);
    final request = key == null ? null : _pending.remove(key);
    if (request == null) return;
    final code = msg.statusCode;
    if (code != 401 && code != 407 && code != 403) return;
    final challenge = msg.firstHeader('www-authenticate') ??
        msg.firstHeader('proxy-authenticate');
    if (challenge != null &&
        challenge.value().toLowerCase().contains('stale=true')) {
      return;
    }
    _events.add(
      SipGuardEvent('auth-failure', destination, '$request -> $code'),
    );
  }

  static String? _key(Endpoint peer, SipMessage msg) {
    final callId = msg.callId;
    final cseq = msg.firstHeader('cseq')?.value();
    if (callId == null || cseq == null) return null;
    return '${peer.address.address}|${peer.port}|$callId|$cseq';
  }

  static bool _inDialog(SipRequest msg) {
    final to = msg.firstHeader('to')?.value().toLowerCase() ?? '';
    return to.contains(';tag=');
  }

  static String _user(String credentials) {
    final m = RegExp(r'username\s*=\s*"([^"]*)"', caseSensitive: false)
        .firstMatch(credentials);
    return m == null ? '' : 'user "${m[1]}"';
  }

  /// The host of a `sip:`/`sips:` Request-URI, lower-cased; `null` for
  /// other schemes.
  static String? requestUriHost(String uri) {
    final lower = uri.toLowerCase();
    final colon = lower.indexOf(':');
    if (colon < 0) return null;
    final scheme = lower.substring(0, colon);
    if (scheme != 'sip' && scheme != 'sips') return null;
    var rest = lower.substring(colon + 1);
    final at = rest.lastIndexOf('@');
    if (at >= 0) rest = rest.substring(at + 1);
    if (rest.startsWith('[')) {
      final end = rest.indexOf(']');
      return end < 0 ? rest : rest.substring(1, end);
    }
    final end = rest.indexOf(RegExp('[:;?>]'));
    return end < 0 ? rest : rest.substring(0, end);
  }
}

final class _GuardedTransport implements SipTransport {
  _GuardedTransport(this.inner, this.guard);

  final SipTransport inner;
  final SipGuard guard;

  @override
  Stream<InboundSipMessage> get incoming => inner.incoming.map((m) {
        guard._inbound(m);
        return m;
      });

  @override
  Future<void> send(List<int> bytes, Endpoint destination) {
    guard._outbound(bytes, destination);
    return inner.send(bytes, destination);
  }

  @override
  Stream<TransportEvent> get events => inner.events;

  @override
  Endpoint get localEndpoint => inner.localEndpoint;

  @override
  Future<void> start() => inner.start();

  @override
  Future<void> close() => inner.close();
}
