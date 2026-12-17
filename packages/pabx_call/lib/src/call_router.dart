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

import 'activity.dart';
import 'tenants.dart';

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
/// 1. **Origin.** A source address matching an enabled trunk's host (or
///    one of its [Trunk.sourceSubnets]) is that trunk and is trusted
///    without authentication; for TCP and TLS trunks only when the
///    INVITE came over that transport, as UDP sources can be forged. Anything else
///    must be an extension: it answers a 407 digest challenge, and the
///    digest username must be the `From` user (else 403).
/// 2. **Dial plan.** The Request-URI user is routed by [Dialplan].
/// 3. **Target.** An extension rings every live registered device. One
///    device gives a [B2buaRoute], several give a parallel [B2buaFork],
///    and none gives 480. A trunk gets a [B2buaRoute] to its resolved
///    host, with the caller ID chosen by the dial plan.
/// 4. **Extension features** ([Extension.forward], [Extension.dnd],
///    [Extension.callWaiting]), checked in this order:
///    - `always`: the extension doesn't ring; the call goes to the
///      forward target.
///    - busy (DND on, or in an answered call with call waiting off): the
///      `busy` target, else 486.
///    - unreachable (no usable device): the `unreachable` target, else
///      480.
///    - otherwise the devices ring, in a [B2buaHunt] when `busy` or
///      `noAnswer` forwarding is set: devices for `noAnswerAfter`, then
///      the busy target on 486, the no-answer target on timeout.
///
///    Forward targets are dial strings routed as if the forwarding
///    extension dialled them. A target extension's own `always`
///    forwarding is followed (each extension once, at most
///    [maxForwardHops]); its DND makes it unusable; its other forwarding
///    is not followed. The callee keeps seeing the original caller.
/// 5. **Ring groups** ([RingGroup]): available members (enabled, no DND,
///    not busy with call waiting off, not the caller) ring all at once
///    for `ringTime`, or one by one for `memberRingTime` each
///    (sequential, or round-robin starting one further each call). The
///    overflow target, dialled as the caller, follows any outcome.
///
/// Devices are reached over the flow they registered on ([Binding.source]):
/// same transport, address and port, which works behind NAT and for
/// WebSocket clients. Bindings without a source fall back to their Contact
/// URI. Destinations whose transport the PBX does not listen on
/// ([transports]) are skipped; a trunk on such a transport gets 503.
/// Each extension's and trunk's [SrtpPolicy] is checked against the SDP
/// offer: a `required` caller needs `a=crypto` in it (else 488). With
/// `media: inprocess` the engine converts between RTP and SRTP for the
/// callee ([ExtensionActivity.srtpFor]); otherwise a `required` callee
/// needs `a=crypto` and an `off` callee can't take an `RTP/SAVP` offer
/// (488).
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
    ExtensionActivity? activity,
    this.hostUp,
    this.nextRotation,
    this.tenantDialplans = const {},
    this.fqdnContact,
    this.tenant = TenantId.defaultTenant,
    this.tenantDomains,
    this.authenticatorFor,
    this.trackTenantChanges = false,
    this.onTenantRouter,
  })  : activity = activity ?? ExtensionActivity(),
        _resolve = resolveHost ?? _defaultResolver,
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

  /// Who is in a call; the router records every routed call here.
  final ExtensionActivity activity;

  /// Whether a trunk host answers its OPTIONS pings (`TrunkMonitor`);
  /// hosts that don't are tried last. `null`: all are tried in order.
  final bool Function(Trunk trunk, String host)? hostUp;

  /// Each tenant's dial plan (docs/plans/MULTITENANCY.md); a tenant not
  /// listed gets the defaults. The default tenant's is [dialplan].
  final Map<TenantId, DialplanConfig> tenantDialplans;

  /// The PBX's Contact when it names itself by host name [host] toward
  /// a [Trunk.fqdnContact] trunk: a tenant's derived-trunk FQDN on its
  /// calls to Teams ([PabxConfig.tenantBaseDomain]).
  final NameAddr Function(String host)? fqdnContact;

  /// The tenant this router serves. The default tenant's router is the
  /// front: it finds each call's tenant and hands other tenants' calls to
  /// their own routers ([routerFor]), each with its own store view,
  /// realm, dial plan and [activity].
  final TenantId tenant;

  /// Tenants' SIP domains: a phone's call is the tenant's of its From
  /// domain.
  final TenantDomains? tenantDomains;

  /// The digest challenger for a tenant's realm (its SIP domain).
  final DigestChallenger? Function(String realm)? authenticatorFor;

  /// Tenant routers' [ExtensionActivity] collects changed calls
  /// ([ExtensionActivity.takeChanges]), for a call worker to report.
  final bool trackTenantChanges;

  /// Called with each tenant router when it is made.
  final void Function(CallRouter router)? onTenantRouter;

  final Map<TenantId, CallRouter> _tenantRouters = {};
  final Map<String, CallRouter> _byCall = {};

  /// The router that has call [callId]: its tenant's, else this one.
  CallRouter routerFor(String callId) => _byCall[callId] ?? this;

  /// Call [callId] ended: forget whose it was.
  void forget(String callId) => _byCall.remove(callId);

  /// Tenant [id]'s router, made on first use.
  CallRouter tenantRouter(TenantId id) {
    if (id == tenant) return this;
    if (_tenantRouters[id] case final known?) return known;
    final made = _tenantRouters[id] = () {
      final realm = tenantDomains?.realmOf(id);
      final base = config.tenantBaseDomain;
      final domain =
          realm ?? (base == null ? config.domain : '${id.value}.$base');
      final view = TenantStoreView(store, id);
      return CallRouter(
        config: config.withDomain(domain),
        store: view,
        locations: locations,
        dialplan: Dialplan(
          tenantDialplans[id] ?? DialplanConfig(),
          StoreDialplanDirectory(view),
        ),
        // A tenant without phones authenticates nobody.
        authenticator: (realm == null ? null : authenticatorFor?.call(realm)) ??
            DigestChallenger(
              realm: domain,
              passwordLookup: (username, realm) async => null,
            ),
        events: events,
        resolveHost: _resolve,
        clock: _clock,
        transports: transports,
        hostUp: hostUp,
        nextRotation: nextRotation,
        fqdnContact: fqdnContact,
        tenant: id,
        activity: ExtensionActivity(trackChanges: trackTenantChanges),
      );
    }();
    onTenantRouter?.call(made);
    return made;
  }

  /// A trunk is trusted only on its own transport when TCP or TLS: a UDP
  /// source address can be forged, a connection's can't.
  static bool _viaOwnTransport(InboundSipMessage inbound, Trunk trunk) =>
      trunk.transport == TrunkTransport.udp ||
      inbound.source.protocol ==
          (trunk.transport == TrunkTransport.tls
              ? TransportProtocol.tls
              : TransportProtocol.tcp);

  /// The tenant an INVITE is for (front router only): a platform trunk's
  /// call by [_tenantOf]; a tenant's own trunk's call is that tenant's; a
  /// phone's call is the tenant's of its From domain (any other domain:
  /// the default tenant, as before tenants). `null`: nobody's.
  Future<TenantId?> _requestTenant(
    InboundSipMessage inbound,
    SipRequest req,
    NameAddr from,
    String dialled,
  ) async {
    final source = inbound.source.address;
    Trunk? platform;
    for (final t in await store.trunks.byHost(source.address)) {
      if (t.enabled && _viaOwnTransport(inbound, t)) platform = t;
      if (platform != null) break;
    }
    if (platform == null) {
      await refreshTrunks();
      if (trunkAt(source) case final t? when _viaOwnTransport(inbound, t)) {
        platform = t;
      }
    }
    if (platform != null) return _tenantOf(FromTrunk(platform), req, dialled);
    for (final t in await store.tenants.all()) {
      if (t.id.isDefault) continue;
      for (final trunk
          in await store.tenant(t.id).trunks.byHost(source.address)) {
        if (trunk.enabled && _viaOwnTransport(inbound, trunk)) return t.id;
      }
    }
    return tenantDomains?.tenantOf(from.uri.host) ?? TenantId.defaultTenant;
  }

  /// The tenant of a call from [origin] to [dialled] (D-017: by name,
  /// never by number alone): a trunk call addressed to a tenant's
  /// derived-trunk FQDN or one of its domains is that tenant's (an
  /// unknown derived FQDN: `null`); else the owner of the dialled DID;
  /// else the default tenant. Extension callers are the default tenant's
  /// until phones per tenant land (T2).
  Future<TenantId?> _tenantOf(
    CallOrigin origin,
    SipRequest req,
    String dialled,
  ) async {
    if (origin is! FromTrunk) return TenantId.defaultTenant;
    final host = SipUri.parse(req.requestUri).host.toLowerCase();
    if (config.derivedTenant(host) case final id?) {
      return await store.tenants.byId(id) == null ? null : id;
    }
    if (await store.tenants.byDomain(host) case final t?) return t.id;
    for (final n in {dialled, '+$dialled'}) {
      if (E164Number.tryParse(n) case final number?) {
        if (await store.didOwner(number) case final owner?) return owner;
      }
    }
    return TenantId.defaultTenant;
  }

  /// Trunks as last loaded ([refreshTrunks]), for synchronous lookups.
  List<Trunk> _trunks = const [];

  /// Addresses trunk hosts resolved to.
  final Map<InternetAddress, Trunk> _trunkAddresses = {};

  /// Reloads the trunks [trunkAt] knows; done on every call too.
  Future<void> refreshTrunks() async {
    _trunks = await store.trunks.all();
    _trunkAddresses.removeWhere(
      (_, t) => !_trunks.any((n) => n.id == t.id),
    );
  }

  /// The enabled trunk [address] belongs to (its host's address, or one
  /// of its source subnets); `null` for anything else. Synchronous, for
  /// per-peer Contact and Allow headers.
  Trunk? trunkAt(InternetAddress address) {
    final resolved = _trunkAddresses[address];
    if (resolved != null && resolved.enabled) return resolved;
    for (final t in _trunks) {
      if (!t.enabled) continue;
      if (t.host == address.address || t.isSource(address)) return t;
    }
    return null;
  }

  /// Remembers that [trunk]'s host resolved to [address].
  void trunkResolved(Trunk trunk, InternetAddress address) =>
      _trunkAddresses[address] = trunk;

  /// Longest chain of `always` forwards followed.
  static const maxForwardHops = 5;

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

    final callId = req.callId ?? '';
    if (tenant.isDefault && (await store.tenants.all()).isNotEmpty) {
      final owner = await _requestTenant(inbound, req, from, dialled);
      if (owner == null) return const B2buaReject(404, 'Not Found');
      if (!owner.isDefault) {
        final router = tenantRouter(owner);
        _byCall[callId] = router;
        return router.route(inbound);
      }
    }

    final origin = await _origin(inbound, req, from);
    if (origin case _Rejected(:final reject)) return reject;
    final callOrigin = (origin as _Identified).origin;

    final (dial, withheld) = dialplan.config.features.stripWithhold(dialled);
    final privacy = switch (callOrigin) {
      FromExtension(:final extension) => withheld || extension.privacy,
      FromTrunk() => _privacyRequested(req),
    };
    final decision = await dialplan.route(callOrigin, dial);
    // Pickup and retrieve take another call over; they are not calls.
    switch (decision) {
      case ToPickup(:final target):
        return _pickup(callId, callOrigin, target);
      case ToParkSlot(:final slot):
        return _retrieve(callId, callOrigin, slot);
      default:
        break;
    }
    final identity = _callerIdentity(callOrigin, req, from, privacy: privacy);
    events.emit(
      CallStarted(
        _clock(),
        tenant: tenant,
        callId: callId,
        from: from.uri.toString(),
        to: dial,
        callerExtension: switch (callOrigin) {
          FromExtension(:final extension) => extension.number,
          FromTrunk() => null,
        },
        fromTrunk: switch (callOrigin) {
          FromTrunk(:final trunk) => trunk.id,
          FromExtension() => null,
        },
        toTrunk: switch (decision) {
          ToTrunk(:final trunk) => trunk.id,
          _ => null,
        },
      ),
    );
    final offer = _SrtpOffer.of(
      req,
      converted: config.media == MediaMode.inprocess,
    );
    final callerSrtp = switch (callOrigin) {
      FromExtension(:final extension) => extension.srtp,
      FromTrunk(:final trunk) => trunk.srtp,
    };
    if (callerSrtp == SrtpPolicy.required && !offer.hasCrypto) {
      return _notAcceptable;
    }
    final targets = <B2buaRoute, ExtensionNumber>{};
    final result = switch (decision) {
      Reject(:final status, :final reason) => B2buaReject(status, reason),
      ToExtension(:final extension, :final dialString) =>
        offer.acceptableTo(extension.srtp)
            ? await _toExtension(
                extension,
                identity,
                targets,
                dialString: dialString,
              )
            : _notAcceptable,
      ToTrunk(:final trunk) => offer.acceptableTo(trunk.srtp)
          ? await _toTrunk(
              decision,
              callOrigin,
              privacy: privacy,
              callerNumber: switch (callOrigin) {
                FromExtension(:final extension) when extension.trunk =>
                  identity.uri.user,
                // Trunk to trunk (a Teams user calling out, a carrier's
                // call to Teams): the caller's own E.164 number.
                FromTrunk()
                    when E164Number.tryParse(
                          identity.uri.user ?? '',
                        ) !=
                        null =>
                  identity.uri.user,
                _ => null,
              },
            )
          : _notAcceptable,
      ToRingGroup(:final group) => await _toRingGroup(
          group,
          callOrigin,
          identity,
          offer,
          targets,
        ),
      ToPickup() || ToParkSlot() => const B2buaReject(500, 'Server Error'),
    };
    activity.routed(
      callId,
      caller: switch (callOrigin) {
        FromExtension(:final extension) => extension.number,
        FromTrunk() => null,
      },
      callerIdentity: identity,
      targets: targets,
      callerCodecs: switch (callOrigin) {
        FromExtension(:final extension) => extension.codecs,
        FromTrunk() => null,
      },
      // The dialled extension's list, also for its forward targets.
      calleeCodecs: switch (decision) {
        ToExtension(:final extension) => extension.codecs,
        _ => null,
      },
      callerSrtp: callerSrtp,
      calleeSrtp: _srtpOf(decision),
    );
    return result;
  }

  /// Authorises an attended transfer ([B2bua.onJoin]): the transferor
  /// must be the same extension in both calls.
  bool onJoin(B2buaJoinRequest request) {
    final transferor = activity
        .transferParties(request.aCallId, fromCaller: request.fromCaller)
        ?.transferor;
    final joined = activity
        .transferParties(
          request.joinedCallId,
          fromCaller: request.joinedFromCaller,
        )
        ?.transferor;
    return transferor != null && transferor == joined;
  }

  /// Routes a blind transfer ([B2bua.onRefer]): the transferor must be
  /// an enabled extension, and dials the Refer-To user through the dial
  /// plan as itself; the transferee keeps the identity the transferor
  /// saw. `null` (403) for anyone else.
  Future<B2buaRouteResult?> onRefer(B2buaTransferRequest request) async {
    final parties = activity.transferParties(
      request.aCallId,
      fromCaller: request.fromCaller,
    );
    final number = parties?.transferor;
    if (parties == null || number == null) return null;
    final transferor = await store.extensions.byNumber(number);
    if (transferor == null || !transferor.enabled) return null;
    final dial = request.referTo.uri.user;
    if (dial == null) return const B2buaReject(484, 'Address Incomplete');
    return _transferTarget(
      request.aCallId,
      transferor,
      parties.transferee ?? NameAddr.parse('<sip:anonymous@${config.domain}>'),
      dial,
      fromCaller: request.fromCaller,
      allowPark: true,
    );
  }

  /// Where a redirect of answered call [callId] goes (`B2bua.redirect`):
  /// [dial] through the dial plan as the party being replaced (the
  /// callee when [callerStays]) when it is an extension, else as the
  /// party staying; the new party sees the one staying. `null` when the
  /// call isn't answered; a [B2buaReject] when no extension can dial or
  /// the dial plan refuses (park and pickup codes too).
  Future<B2buaRouteResult?> redirectRoute(
    String callId, {
    required bool callerStays,
    required String dial,
  }) async {
    final replaced = activity.transferParties(callId, fromCaller: !callerStays);
    if (replaced == null) return null;
    final staying = activity.transferParties(callId, fromCaller: callerStays);
    final number = replaced.transferor ?? staying?.transferor;
    final dialler =
        number == null ? null : await store.extensions.byNumber(number);
    if (dialler == null || !dialler.enabled) {
      return const B2buaReject(403, 'No Extension To Dial As');
    }
    return _transferTarget(
      callId,
      dialler,
      replaced.transferee ?? NameAddr.parse('<sip:anonymous@${config.domain}>'),
      dial,
      fromCaller: !callerStays,
      allowPark: false,
    );
  }

  /// Reserves park slot [slot] (else the first free one) for parking one
  /// party of answered call [callId] (the caller when [parkCaller]); the
  /// other party counts as the parker (ring-back). Returns the slot.
  /// Throws [CallControlRefused]; free the slot with
  /// [ExtensionActivity.notParking] if the park then fails.
  String reserveParkSlot(
    String callId, {
    required bool parkCaller,
    String? slot,
  }) {
    if (activity.transferParties(callId, fromCaller: !parkCaller) == null) {
      throw const CallControlRefused(481, 'Call Not Answered');
    }
    final slots = dialplan.config.features.parkSlots;
    final chosen =
        slot ?? slots.where((s) => activity.parkedAt(s) == null).firstOrNull;
    if (chosen == null) {
      throw const CallControlRefused(486, 'Every Park Slot Is Taken');
    }
    if (!slots.contains(chosen)) {
      throw const CallControlRefused(404, 'No Such Park Slot');
    }
    if (activity.parkedAt(chosen) != null) {
      throw const CallControlRefused(486, 'Park Slot Taken');
    }
    activity.parking(callId, slot: chosen, parkerIsCaller: !parkCaller);
    return chosen;
  }

  /// [transferor] dials [dial] for a transfer of [callId] whose new
  /// party sees [transferee]. A park slot parks ([allowPark]).
  Future<B2buaRouteResult> _transferTarget(
    String callId,
    Extension transferor,
    NameAddr transferee,
    String dial, {
    required bool fromCaller,
    required bool allowPark,
  }) async {
    final origin = FromExtension(transferor);
    final decision = await dialplan.route(origin, dial);
    final targets = <B2buaRoute, ExtensionNumber>{};
    // The transferee's media was already negotiated with the PBX, so the
    // SRTP policy is not re-checked here.
    final result = switch (decision) {
      Reject(:final status, :final reason) => B2buaReject(status, reason),
      ToExtension(:final extension) =>
        await _toExtension(extension, transferee, targets),
      ToTrunk() => await _toTrunk(decision, origin),
      ToRingGroup(:final group) =>
        await _toRingGroup(group, origin, transferee, null, targets),
      ToParkSlot() when !allowPark => const B2buaReject(403, 'Not Dialable'),
      ToParkSlot(:final slot) => activity.parkedAt(slot) != null
          ? const B2buaReject(486, 'Busy Here')
          : const B2buaPark(),
      ToPickup() => const B2buaReject(403, 'Forbidden'),
    };
    if (result is B2buaPark) {
      activity.parking(
        callId,
        slot: (decision as ToParkSlot).slot,
        parkerIsCaller: fromCaller,
      );
      return result;
    }
    if (result is! B2buaReject) {
      activity.referred(
        callId,
        targets,
        codecs: switch (decision) {
          ToExtension(:final extension) => extension.codecs,
          _ => null,
        },
        srtp: _srtpOf(decision),
      );
    }
    return result;
  }

  /// The SRTP policy of the dialled extension (also for its forward
  /// targets) or trunk.
  static SrtpPolicy _srtpOf(RouteDecision decision) => switch (decision) {
        ToExtension(:final extension) => extension.srtp,
        ToTrunk(:final trunk) => trunk.srtp,
        _ => SrtpPolicy.optional,
      };

  /// Group pickup ([target] `null`): the oldest call ringing an
  /// extension in the picker's pickup group. Directed pickup: one ringing
  /// at [target].
  Future<B2buaRouteResult> _pickup(
    String callId,
    CallOrigin origin,
    ExtensionNumber? target,
  ) async {
    if (origin is! FromExtension) return const B2buaReject(403, 'Forbidden');
    final picker = origin.extension;
    final Set<ExtensionNumber> at;
    if (target != null) {
      at = {target};
    } else {
      final group = picker.pickupGroup;
      if (group == null) return const B2buaReject(403, 'No Pickup Group');
      at = {
        for (final e in await store.extensions.all())
          if (e.pickupGroup == group) e.number,
      };
    }
    final ringing = activity.ringingCall(at.contains, notFrom: picker.number);
    if (ringing == null) return const B2buaReject(404, 'Nothing To Pick Up');
    activity.taking(
      callId,
      targetCallId: ringing,
      number: picker.number,
      identity: _extensionIdentity(picker),
      codecs: picker.codecs,
      srtp: picker.srtp,
    );
    return B2buaPickup(ringing);
  }

  /// Retrieves the call parked in [slot].
  Future<B2buaRouteResult> _retrieve(
    String callId,
    CallOrigin origin,
    String slot,
  ) async {
    if (origin is! FromExtension) return const B2buaReject(403, 'Forbidden');
    final parked = activity.parkedAt(slot);
    if (parked == null) return const B2buaReject(404, 'Nothing Parked');
    final retriever = origin.extension;
    activity.taking(
      callId,
      targetCallId: parked,
      number: retriever.number,
      identity: _extensionIdentity(retriever),
      codecs: retriever.codecs,
      srtp: retriever.srtp,
    );
    return B2buaRetrieve(parked);
  }

  /// Rings [parker]'s devices for parked call [callId] (park timeout);
  /// the call's parked party is who they see. `null` when [parker] has
  /// no device.
  Future<B2buaRouteResult?> ringBackRoute(
    String callId,
    ExtensionNumber parker,
  ) async {
    final extension = await store.extensions.byNumber(parker);
    if (extension == null || !extension.enabled) return null;
    final identity = activity.parkedIdentity(callId) ??
        NameAddr.parse('<sip:anonymous@${config.domain}>');
    final targets = <B2buaRoute, ExtensionNumber>{};
    final route = _ring(await _devices(extension, identity, targets));
    if (route == null) return null;
    activity.referred(
      callId,
      targets,
      codecs: extension.codecs,
      srtp: extension.srtp,
    );
    return route;
  }

  /// Click-to-dial (third-party call control): rings [number]'s devices,
  /// showing them [dial]; when one answers, dials [dial] through the dial
  /// plan as [number], as if the extension had dialled it. [start] places
  /// the call ([B2bua.originate]) and returns its A-leg Call-ID, which
  /// this returns too.
  ///
  /// Throws [OriginateRefused] when the extension doesn't exist, is
  /// disabled or has no registered device, or the dial plan refuses
  /// [dial] (pickup and park codes are refused too). [options] set how
  /// long the extension rings and who it sees.
  Future<String> originate(
    ExtensionNumber number,
    String dial, {
    required String Function(
      B2buaRouteResult first,
      Future<B2buaRouteResult?> Function(B2buaRoute? answered) then,
    ) start,
    OriginateOptions options = const OriginateOptions(),
  }) async {
    final extension = await store.extensions.byNumber(number);
    if (extension == null || !extension.enabled) {
      throw const OriginateRefused(404, 'No Such Extension');
    }
    final (dialString, withheld) = dialplan.config.features.stripWithhold(
      dial,
    );
    final origin = FromExtension(extension);
    final decision = await dialplan.route(origin, dialString);
    switch (decision) {
      case Reject(:final status, :final reason):
        throw OriginateRefused(status, reason);
      case ToPickup() || ToParkSlot():
        throw const OriginateRefused(403, 'Not Dialable');
      default:
        break;
    }
    final ringTime = options.ringTime;
    final devices = await _devices(
      extension,
      _nameAddr(
        options.callerName,
        'sip:${options.callerNumber ?? dialString}@${config.domain}',
      ),
      {},
    );
    final first = ringTime == null
        ? _ring(devices)
        : switch (devices) {
            [] => null,
            [final one] => B2buaRoute(
                destination: one.destination,
                requestUri: one.requestUri,
                to: one.to,
                from: one.from,
                ringTimeout: ringTime,
                headers: one.headers,
              ),
            _ => B2buaFork(targets: devices, ringTimeout: ringTime),
          };
    if (first == null) {
      throw const OriginateRefused(480, 'Temporarily Unavailable');
    }
    final privacy = withheld || extension.privacy;
    final identity = privacy ? _anonymous : _extensionIdentity(extension);
    late final String callId;
    Future<B2buaRouteResult?> then(B2buaRoute? answered) async {
      final targets = <B2buaRoute, ExtensionNumber>{};
      final result = switch (decision) {
        ToExtension(:final extension, :final dialString) => await _toExtension(
            extension,
            identity,
            targets,
            dialString: dialString,
          ),
        ToTrunk() => await _toTrunk(decision, origin, privacy: privacy),
        ToRingGroup(:final group) =>
          await _toRingGroup(group, origin, identity, null, targets),
        Reject() ||
        ToPickup() ||
        ToParkSlot() =>
          const B2buaReject(500, 'Server Error'),
      };
      activity.dialling(callId, targets);
      return result;
    }

    callId = start(first, then);
    events.emit(
      CallStarted(
        _clock(),
        tenant: tenant,
        callId: callId,
        from: 'sip:${extension.number}@${config.domain}',
        to: dialString,
        callerExtension: extension.number,
        toTrunk: switch (decision) {
          ToTrunk(:final trunk) => trunk.id,
          _ => null,
        },
      ),
    );
    activity.routed(
      callId,
      caller: extension.number,
      callerIdentity: identity,
      callerCodecs: extension.codecs,
      calleeCodecs: switch (decision) {
        ToExtension(:final extension) => extension.codecs,
        _ => null,
      },
      callerSrtp: extension.srtp,
      calleeSrtp: _srtpOf(decision),
    );
    return callId;
  }

  /// The carrier asked to hide the caller (RFC 3323 `Privacy: id`).
  static bool _privacyRequested(SipRequest req) {
    final privacy = req.firstHeader('privacy')?.value().toLowerCase() ?? '';
    return privacy.split(RegExp(r'[;,\s]+')).any(
          (p) => p == 'id' || p == 'user' || p == 'header',
        );
  }

  NameAddr _extensionIdentity(Extension e) =>
      _nameAddr(e.displayName, 'sip:${e.number}@${config.domain}');

  static final _anonymous =
      NameAddr.parse('"Anonymous" <sip:anonymous@anonymous.invalid>');

  Future<_Origin> _origin(
    InboundSipMessage inbound,
    SipRequest req,
    NameAddr from,
  ) async {
    final source = inbound.source.address;
    bool viaOwnTransport(Trunk trunk) => _viaOwnTransport(inbound, trunk);
    final trunks = await store.trunks.byHost(source.address);
    for (final trunk in trunks) {
      if (trunk.enabled && viaOwnTransport(trunk)) {
        return _Identified(FromTrunk(trunk));
      }
    }
    await refreshTrunks();
    if (trunkAt(source) case final trunk? when viaOwnTransport(trunk)) {
      return _Identified(FromTrunk(trunk));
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
    // A registered trunk (another PBX) sends its callers' numbers in From.
    if (caller == null || (!caller.trunk && from.uri.user != username)) {
      return const _Rejected(B2buaReject(403, 'Forbidden'));
    }
    return _Identified(FromExtension(caller));
  }

  /// Who the callee sees: extension callers by number and display name;
  /// trunk callers by their number in E.164 at the PBX domain (so a call
  /// back routes out), read from the carrier's `P-Asserted-Identity`
  /// when the trunk is trusted, else from `From`. Anonymous when the
  /// caller withheld it ([privacy]).
  NameAddr _callerIdentity(
    CallOrigin origin,
    SipRequest req,
    NameAddr from, {
    bool privacy = false,
  }) {
    if (privacy) return _anonymous;
    switch (origin) {
      case FromExtension(:final extension) when extension.trunk:
        // Another PBX: its caller, from P-Asserted-Identity or From.
        NameAddr? asserted;
        final pai = req.firstHeader('p-asserted-identity');
        if (pai != null) {
          try {
            asserted = NameAddr.parse(pai.value().split(',').first.trim());
          } on Object {
            asserted = null;
          }
        }
        final who = asserted ?? from;
        final user = who.uri.user;
        if (user == null ||
            user == extension.sipUser.value ||
            !RegExp(r'^\+?[0-9]{2,20}$').hasMatch(user)) {
          return _extensionIdentity(extension);
        }
        return _nameAddr(
          who.displayName ?? from.displayName,
          'sip:$user@${config.domain}',
        );
      case FromExtension(:final extension):
        return _extensionIdentity(extension);
      case FromTrunk(:final trunk):
        final pai =
            trunk.trustPai ? req.firstHeader('p-asserted-identity') : null;
        NameAddr? asserted;
        if (pai != null) {
          try {
            asserted = NameAddr.parse(pai.value().split(',').first.trim());
          } on Object {
            asserted = null;
          }
        }
        final user = asserted?.uri.user ?? from.uri.user;
        final number = user == null ? null : trunk.normalise(user);
        return _nameAddr(
          from.displayName ?? asserted?.displayName,
          number == null
              ? (asserted ?? from).uri.toString()
              : 'sip:${number.value}@${config.domain}',
        );
    }
  }

  /// [targets] collects which extension each dialled route belongs to.
  Future<B2buaRouteResult> _toExtension(
    Extension callee,
    NameAddr caller,
    Map<B2buaRoute, ExtensionNumber> targets, {
    String? dialString,
  }) async {
    final fwd = callee.forward;
    final visited = {callee.number};
    Future<List<B2buaRoute>?> forwardTo(String? dial) async => dial == null
        ? null
        : _forwardTargets(
            FromExtension(callee),
            dial,
            caller,
            targets,
            visited,
          );

    if (fwd.always != null) {
      return _ring(await forwardTo(fwd.always)) ??
          const B2buaReject(480, 'Temporarily Unavailable');
    }
    final busy =
        callee.dnd || (!callee.callWaiting && activity.isInCall(callee.number));
    if (busy) {
      return _ring(await forwardTo(fwd.busy)) ??
          const B2buaReject(486, 'Busy Here');
    }
    final devices =
        await _devices(callee, caller, targets, dialString: dialString);
    if (devices.isEmpty) {
      return _ring(await forwardTo(fwd.unreachable)) ??
          const B2buaReject(480, 'Temporarily Unavailable');
    }
    final onBusy = await forwardTo(fwd.busy);
    final onNoAnswer = await forwardTo(fwd.noAnswer);
    if (onBusy == null && onNoAnswer == null) return _ring(devices)!;
    return B2buaHunt(
      stages: [
        B2buaHuntStage(
          targets: devices,
          ringTimeout:
              onNoAnswer == null ? config.ringTimeout : fwd.noAnswerAfter,
        ),
        if (onBusy != null)
          B2buaHuntStage(
            targets: onBusy,
            ringTimeout: config.ringTimeout,
            when: const {B2buaHuntOutcome.busy},
          ),
        if (onNoAnswer != null)
          B2buaHuntStage(
            targets: onNoAnswer,
            ringTimeout: config.ringTimeout,
            when: const {B2buaHuntOutcome.noAnswer},
          ),
      ],
    );
  }

  /// One target as a route, several as a parallel fork; `null` for none.
  B2buaRouteResult? _ring(List<B2buaRoute>? routes) {
    if (routes == null || routes.isEmpty) return null;
    if (routes.length == 1) return routes.single;
    return B2buaFork(targets: routes, ringTimeout: config.ringTimeout);
  }

  /// Routes for a forward or overflow target, dialled as [dialler];
  /// `null` when it can't be reached (rejected by the dial plan,
  /// unregistered, DND, or a forwarding loop). A ring group target rings
  /// all its available members at once.
  Future<List<B2buaRoute>?> _forwardTargets(
    CallOrigin dialler,
    String dial,
    NameAddr caller,
    Map<B2buaRoute, ExtensionNumber> targets,
    Set<ExtensionNumber> visited,
  ) async {
    final decision = await dialplan.route(dialler, dial);
    switch (decision) {
      case ToExtension(:final extension):
        if (visited.length > maxForwardHops || !visited.add(extension.number)) {
          return null;
        }
        if (extension.forward.always case final next?) {
          return _forwardTargets(
            FromExtension(extension),
            next,
            caller,
            targets,
            visited,
          );
        }
        if (extension.dnd) return null;
        final devices = await _devices(extension, caller, targets);
        return devices.isEmpty ? null : devices;
      case ToTrunk():
        return switch (await _toTrunk(decision, dialler)) {
          final B2buaRoute route => [route],
          B2buaHunt(:final stages) => stages.first.targets,
          _ => null,
        };
      case ToRingGroup(:final group):
        if (!visited.add(group.number)) return null;
        final members = await _groupMembers(group, dialler, null);
        final devices = [
          for (final m in members)
            // The original caller may be a member too.
            if (m.number.value != caller.uri.user)
              ...await _devices(m, caller, targets),
        ];
        return devices.isEmpty ? null : devices;
      case Reject() || ToPickup() || ToParkSlot():
        return null;
    }
  }

  /// Per-group position for [RingStrategy.roundRobin].
  final Map<ExtensionNumber, int> _roundRobin = {};

  /// Where the next call to a round-robin ring group starts (a count
  /// that grows by one per call). Call workers ask the main isolate, so
  /// the rotation is shared; `null`: counted here.
  final Future<int> Function(ExtensionNumber group)? nextRotation;

  /// Rings [group]'s available members by its strategy, then its
  /// overflow target (for any outcome); 480 when nobody can ring.
  Future<B2buaRouteResult> _toRingGroup(
    RingGroup group,
    CallOrigin origin,
    NameAddr caller,
    _SrtpOffer? offer,
    Map<B2buaRoute, ExtensionNumber> targets,
  ) async {
    var members = await _groupMembers(group, origin, offer);
    if (group.strategy == RingStrategy.roundRobin && members.isNotEmpty) {
      final int start;
      if (nextRotation case final next?) {
        start = await next(group.number);
      } else {
        start = _roundRobin[group.number] ?? 0;
        _roundRobin[group.number] = start + 1;
      }
      final i = start % members.length;
      members = [...members.skip(i), ...members.take(i)];
    }
    final memberDevices = [
      for (final m in members)
        // A transferee may be a member.
        if (m.number.value != caller.uri.user)
          if (await _devices(m, caller, targets) case final d when d.isNotEmpty)
            d,
    ];
    final stages = switch (group.strategy) {
      RingStrategy.ringAll => [
          if (memberDevices.isNotEmpty)
            B2buaHuntStage(
              targets: [for (final d in memberDevices) ...d],
              ringTimeout: group.ringTime,
            ),
        ],
      RingStrategy.sequential || RingStrategy.roundRobin => [
          for (final d in memberDevices)
            B2buaHuntStage(targets: d, ringTimeout: group.memberRingTime),
        ],
    };
    final overflow = group.overflow == null
        ? null
        : await _forwardTargets(
            origin,
            group.overflow!,
            caller,
            targets,
            {group.number},
          );
    if (overflow != null) {
      stages.add(
        B2buaHuntStage(targets: overflow, ringTimeout: config.ringTimeout),
      );
    }
    if (stages.isEmpty) {
      return const B2buaReject(480, 'Temporarily Unavailable');
    }
    return B2buaHunt(stages: stages);
  }

  /// [group]'s members that can take a call now, in list order: enabled,
  /// not on DND, not busy with call waiting off, not the caller, and
  /// (when [offer] is given) accepting its SRTP.
  Future<List<Extension>> _groupMembers(
    RingGroup group,
    CallOrigin origin,
    _SrtpOffer? offer,
  ) async {
    final caller = switch (origin) {
      FromExtension(:final extension) => extension.number,
      FromTrunk() => null,
    };
    return [
      for (final number in group.members)
        if (await store.extensions.byNumber(number) case final m?)
          if (m.enabled &&
              !m.dnd &&
              m.number != caller &&
              (m.callWaiting || !activity.isInCall(m.number)) &&
              (offer == null || offer.acceptableTo(m.srtp)))
            m,
    ];
  }

  /// Every live registered device of [callee] the PBX can reach.
  /// For an [Extension.trunk], [dialString] replaces the user part of the
  /// Request-URI and `To`, so the other PBX routes on the dialled number.
  Future<List<B2buaRoute>> _devices(
    Extension callee,
    NameAddr caller,
    Map<B2buaRoute, ExtensionNumber> targets, {
    String? dialString,
  }) async {
    final aor = canonicalAor(
      SipUri.parse('sip:${callee.sipUser.value}@${config.domain}'),
    );
    final now = _clock();
    final live = (await locations.get(aor))
        .where((b) => b.expiresAt.isAfter(now))
        .toList()
      ..sort((a, b) => (b.q ?? 1.0).compareTo(a.q ?? 1.0));
    final dial = callee.trunk ? dialString : null;
    final to = _nameAddr(
      dial == null ? callee.displayName : null,
      'sip:${dial ?? callee.number}@${config.domain}',
    );
    SipUri requestUri(SipUri contact) => dial == null
        ? contact
        : SipUri(
            scheme: contact.scheme,
            user: dial,
            host: contact.host,
            port: contact.port,
            params: contact.params,
          );
    final routes = <B2buaRoute>[
      for (final binding in live)
        if (_deviceEndpoint(binding) case final destination?)
          B2buaRoute(
            destination: destination,
            requestUri: requestUri(binding.contact.uri),
            to: to,
            from: caller,
            ringTimeout: config.ringTimeout,
          ),
    ];
    for (final r in routes) {
      targets[r] = callee.number;
    }
    return routes;
  }

  /// Outbound to a carrier: `From` and `P-Asserted-Identity` carry the
  /// extension's [Extension.callerId], else the trunk's; with [privacy]
  /// `From` is anonymous and `Privacy: id` asks the carrier to withhold
  /// the asserted number (never for emergency calls). Calls from an
  /// [Extension.trunk] or another trunk keep their own caller number
  /// ([callerNumber]).
  ///
  /// A trunk with [Trunk.failoverHosts] gets a [B2buaHunt] over its
  /// hosts (those [hostUp] reports down last) that moves on when a host
  /// fails (5xx, timeout, unreachable) but not on busy, no answer or
  /// 6xx. [Trunk.fqdnContact] puts the PBX's host name in `From`;
  /// [Trunk.userPhone] adds `user=phone` to `+` numbers.
  Future<B2buaRouteResult> _toTrunk(
    ToTrunk decision,
    CallOrigin origin, {
    bool privacy = false,
    String? callerNumber,
  }) async {
    final trunk = decision.trunk;
    // Toward Teams for a tenant: its derived-trunk FQDN in Contact (how
    // Microsoft finds the customer) and in From.
    final base = config.tenantBaseDomain;
    final derived = !tenant.isDefault && trunk.fqdnContact && base != null
        ? '${tenant.value}.$base'
        : null;
    final protocol = switch (trunk.transport) {
      TrunkTransport.udp => TransportProtocol.udp,
      TrunkTransport.tcp => TransportProtocol.tcp,
      TrunkTransport.tls => TransportProtocol.tls,
    };
    if (!transports.contains(protocol)) {
      return const B2buaReject(503, 'Service Unavailable');
    }
    final dial = decision.dialString;
    final fromUser = switch (origin) {
      // A registered trunk's caller, when it sent a number.
      FromExtension(:final extension)
          when extension.trunk && callerNumber != null =>
        callerNumber,
      FromExtension(:final extension) =>
        (extension.callerId ?? decision.callerId)?.value ??
            extension.number.value,
      FromTrunk() => callerNumber ?? decision.callerId?.value ?? 'anonymous',
    };
    final fromDomain = trunk.fromDomain ??
        derived ??
        (trunk.fqdnContact ? trunk.contactHost ?? config.domain : trunk.host);
    final contact = derived == null ? null : fqdnContact?.call(derived);
    String phone(String user) =>
        trunk.userPhone && user.startsWith('+') ? ';user=phone' : '';
    final withhold = privacy && !decision.emergency;
    final asserted = '<sip:$fromUser@$fromDomain${phone(fromUser)}>';
    final transportParam = protocol == TransportProtocol.udp
        ? ''
        : ';transport=${protocol.token.toLowerCase()}';

    final hosts = [...trunk.hosts];
    final up = hostUp;
    if (up != null) {
      // Stable: up hosts first, each group in configured order.
      final live = hosts.where((h) => up(trunk, h)).toList();
      hosts
        ..removeWhere(live.contains)
        ..insertAll(0, live);
    }
    final routes = <B2buaRoute>[];
    for (final host in hosts) {
      final address = await _resolve(host);
      if (address == null) continue;
      trunkResolved(trunk, address);
      routes.add(
        B2buaRoute(
          destination: Endpoint(
            address: address,
            port: trunk.port,
            protocol: protocol,
          ),
          requestUri: SipUri.parse(
            'sip:$dial@$host:${trunk.port}$transportParam${phone(dial)}',
          ),
          to: NameAddr.parse('<sip:$dial@$host${phone(dial)}>'),
          from: withhold
              ? NameAddr.parse('<sip:anonymous@anonymous.invalid>')
              : NameAddr.parse(asserted),
          headers: [
            MapEntry('P-Asserted-Identity', asserted),
            if (withhold) const MapEntry('Privacy', 'id'),
          ],
          contact: contact,
        ),
      );
    }
    if (routes.isEmpty) return const B2buaReject(503, 'Service Unavailable');
    if (routes.length == 1) return routes.single;
    return B2buaHunt(
      stages: [
        for (final r in routes)
          B2buaHuntStage(
            targets: [r],
            ringTimeout: r.ringTimeout,
            when: const {B2buaHuntOutcome.failure},
          ),
      ],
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
      (_, 'quic') => TransportProtocol.quic,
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
  const _SrtpOffer({
    required this.secureProfile,
    required this.dtlsProfile,
    required this.roqProfile,
    required this.hasCrypto,
    required this.converted,
  });

  /// [converted]: the media engine converts between RTP and SRTP.
  factory _SrtpOffer.of(SipRequest req, {required bool converted}) {
    var inAudio = false;
    var secureProfile = false;
    var dtlsProfile = false;
    var roqProfile = false;
    var hasCrypto = false;
    for (final raw
        in utf8.decode(req.bodyBytes(), allowMalformed: true).split('\n')) {
      final line = raw.trim();
      if (line.startsWith('m=')) {
        inAudio = line.startsWith('m=audio ');
        if (inAudio) {
          final fields = line.split(RegExp(r'\s+'));
          secureProfile = fields.length > 2 && fields[2].contains('SAVP');
          dtlsProfile = fields.length > 2 && fields[2].startsWith('UDP/TLS/');
          roqProfile = fields.length > 2 && fields[2].startsWith('QUIC/');
        }
      } else if (inAudio && line.startsWith('a=crypto:')) {
        hasCrypto = true;
      }
    }
    return _SrtpOffer(
      secureProfile: secureProfile,
      dtlsProfile: dtlsProfile,
      roqProfile: roqProfile,
      hasCrypto: hasCrypto,
      converted: converted,
    );
  }

  /// `RTP/SAVP` (or `SAVPF`): the offerer accepts SRTP only.
  final bool secureProfile;

  /// WebRTC's DTLS-SRTP (`UDP/TLS/RTP/SAVPF`).
  final bool dtlsProfile;

  /// RTP over QUIC (`QUIC/RTP/AVP`).
  final bool roqProfile;

  /// SDES keys (`a=crypto`) are offered.
  final bool hasCrypto;

  final bool converted;

  /// RTP over QUIC needs the media engine: both ends dial (the phones
  /// are QUIC clients), so it can't go through untouched.
  bool acceptableTo(SrtpPolicy callee) => roqProfile
      ? converted
      : converted ||
          switch (callee) {
            SrtpPolicy.off => !secureProfile,
            SrtpPolicy.optional => true,
            SrtpPolicy.required => hasCrypto,
            SrtpPolicy.dtls => dtlsProfile,
            SrtpPolicy.roq => roqProfile,
          };
}

/// How [CallRouter.originate] rings the extension.
final class OriginateOptions {
  const OriginateOptions({this.ringTime, this.callerName, this.callerNumber});

  /// How long the extension rings (else the PBX's ring timeout).
  final Duration? ringTime;

  /// Who the extension's phones show as calling (else the number to be
  /// dialled, without a name).
  final String? callerName;
  final String? callerNumber;
}

/// The PBX won't do what call control (the ARI) asked: [status] and
/// [reason] as SIP would report them.
base class CallControlRefused implements Exception {
  const CallControlRefused(this.status, this.reason);

  final int status;
  final String reason;

  @override
  String toString() => '$runtimeType: $status $reason';
}

/// [CallRouter.originate] could not place the call.
final class OriginateRefused extends CallControlRefused {
  const OriginateRefused(super.status, super.reason);
}
