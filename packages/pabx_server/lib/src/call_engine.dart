import 'dart:async';
import 'dart:convert';

import 'package:pabx_call/pabx_call.dart';
import 'package:pabx_core/pabx_core.dart';
import 'package:pabx_dialplan/pabx_dialplan.dart';
import 'package:pabx_store/pabx_store.dart';
import 'package:sip_auth/sip_auth.dart';
import 'package:sip_b2bua/sip_b2bua.dart';
import 'package:sip_core/sip_core.dart';
import 'package:sip_registrar/sip_registrar.dart';
import 'package:sip_transaction/sip_transaction.dart';
import 'package:sip_transport/sip_transport.dart';

import 'transports.dart';

/// The per-call half of the PBX: the [CallRouter] and [B2bua] on one
/// SIP transport, the call-event bookkeeping that turns B2BUA events into
/// [ExtensionActivity] and [PabxEvent]s, and park timeouts.
///
/// [PabxSipStack] runs one on its calls lane; with call workers
/// (`pbx.sipWorkers`) each worker isolate runs its own, so the same code
/// handles calls in both modes.
///
/// Toward trunks with [Trunk.fqdnContact] (Microsoft Teams Direct
/// Routing) the PBX's Contact is `<sip:pbx@host:tlsPort;transport=tls>`
/// on calls; trunks without [Trunk.allowRefer] see no REFER in `Allow`.
/// For a tenant's Teams calls the host is its derived-trunk FQDN
/// ([PabxConfig.tenantBaseDomain]): on calls the PBX makes (from the
/// router) and in answers to calls Teams addressed to it.
/// [branchFactory] and [callIdFactory] make the branches and Call-IDs
/// the B2BUA creates (call workers tag them with their number).
final class PabxCallEngine {
  PabxCallEngine({
    required this.config,
    required this.dialplanConfig,
    required this.store,
    required LocationService locations,
    required this.events,
    required SipTransport transport,
    required this.contact,
    Scheduler scheduler = const SystemScheduler(),
    HostResolver? resolveHost,
    bool Function(Trunk trunk, String host)? hostUp,
    B2buaBodyRewriter? bodyRewriter,
    String Function()? branchFactory,
    String Function()? callIdFactory,
    ExtensionActivity? activity,
    Future<int> Function(ExtensionNumber group)? nextRotation,
    this.tenantDialplans = const {},
    bool trackTenantChanges = false,
    void Function(CallRouter router)? onTenantRouter,
    void Function(Object error, StackTrace stack)? onError,
  })  : _scheduler = scheduler,
        tenantDomains = TenantDomains(config.domain) {
    final digest = DigestChallenger(
      realm: config.domain,
      passwordLookup: extensionPasswordLookup(
        store.extensions,
        realm: config.domain,
      ),
    );
    router = CallRouter(
      config: config,
      store: store,
      locations: locations,
      dialplan: Dialplan(dialplanConfig, StoreDialplanDirectory(store)),
      authenticator: digest,
      events: events,
      resolveHost: resolveHost,
      transports: listenerProtocols(config),
      hostUp: hostUp,
      activity: activity,
      nextRotation: nextRotation,
      tenantDialplans: tenantDialplans,
      fqdnContact: _fqdnContact,
      tenantDomains: tenantDomains,
      trackTenantChanges: trackTenantChanges,
      onTenantRouter: onTenantRouter,
      authenticatorFor: (realm) => DigestChallenger(
        realm: realm,
        passwordLookup: tenantPasswordLookup(store, tenantDomains),
      ),
    );
    tlsPort = config.listeners
            .where((l) => l.transport == SipTransportKind.tls)
            .firstOrNull
            ?.port ??
        5061;
    b2bua = B2bua(
      aTransport: transport,
      bTransport: transport,
      aLocalContact: contact,
      bLocalContact: contact,
      routeInvite: router.route,
      onRefer: (r) => router.routerFor(r.aCallId).onRefer(r),
      onJoin: (r) => router.routerFor(r.aCallId).onJoin(r),
      contactFor: contactFor,
      contactForRequest: derivedContact,
      allowFor: (peer) => router.trunkAt(peer.address)?.allowRefer == false
          ? _allowWithoutRefer
          : B2bua.defaultAllow,
      // DTMF INFO is the PBX's to act on: answered even when the other
      // party refuses INFO.
      answersInfo: (contentType) => const {
        'application/dtmf-relay',
        'application/dtmf',
      }.contains(contentType?.split(';').first.trim().toLowerCase()),
      scheduler: scheduler,
      ringTimeout: config.ringTimeout,
      bodyRewriter: bodyRewriter,
      branchFactory: branchFactory,
      callIdFactory: callIdFactory,
      onError: onError,
    );
  }

  final PabxConfig config;
  final DialplanConfig dialplanConfig;

  /// Each tenant's dial plan ([CallRouter.tenantDialplans]).
  final Map<TenantId, DialplanConfig> tenantDialplans;
  final PabxStore store;
  final EventBus events;

  /// The PBX's Contact on non-TLS legs.
  final NameAddr contact;

  late final CallRouter router;

  /// Tenants' SIP domains, read at [start].
  final TenantDomains tenantDomains;
  late final B2bua b2bua;
  late final int tlsPort;

  static final _allowWithoutRefer =
      B2bua.defaultAllow.split(', ').where((m) => m != 'REFER').join(', ');

  /// The Contact for [peer]: over TLS always the PBX's host name, TLS port
  /// and `transport=tls` (a trunk's [Trunk.contactHost] when it has one),
  /// so in-dialog requests come back over TLS; otherwise [contact].
  NameAddr contactFor(Endpoint peer) {
    if (peer.protocol != TransportProtocol.tls) return contact;
    return trunkContact(peer) ??
        NameAddr.parse('<sip:pbx@${config.domain}:$tlsPort;transport=tls>');
  }

  NameAddr _fqdnContact(String host) =>
      NameAddr.parse('<sip:pbx@$host:$tlsPort;transport=tls>');

  /// The Contact answering [request] from [peer]: a [Trunk.fqdnContact]
  /// trunk (Teams) that addressed a tenant's derived-trunk FQDN gets that
  /// FQDN back, so its dialog stays with the tenant; `null` otherwise.
  NameAddr? derivedContact(SipRequest request, Endpoint peer) {
    if (peer.protocol != TransportProtocol.tls) return null;
    final trunk = router.trunkAt(peer.address);
    if (trunk == null || !trunk.fqdnContact) return null;
    final String host;
    try {
      host = SipUri.parse(request.requestUri).host.toLowerCase();
    } on Object {
      return null;
    }
    return config.derivedTenant(host) == null ? null : _fqdnContact(host);
  }

  /// The Contact for [peer] when it is a trunk host that wants the PBX's
  /// host name ([Trunk.fqdnContact]) over TLS; `null` otherwise.
  NameAddr? trunkContact(Endpoint peer) {
    if (peer.protocol != TransportProtocol.tls) return null;
    final trunk = router.trunkAt(peer.address);
    if (trunk == null || !trunk.fqdnContact) return null;
    return NameAddr.parse(
      '<sip:pbx@${trunk.contactHost ?? config.domain}:$tlsPort;'
      'transport=tls>',
    );
  }

  /// Starts the B2BUA; the transport must be started already.
  Future<void> start() async {
    _callEventsSub = b2bua.callEvents.listen(_onCallEvent);
    _startedSub =
        events.on<CallStarted>().listen((e) => _started.add(e.callId));
    await tenantDomains.refresh(store);
    await router.refreshTrunks();
    await b2bua.start();
  }

  Future<void> stop() async {
    for (final t in _parkTimers.values) {
      t.cancel();
    }
    _parkTimers.clear();
    await b2bua.stop();
    await _callEventsSub?.cancel();
    await _startedSub?.cancel();
  }

  // A-leg Call-IDs the CallRouter routed. INVITEs it refused before
  // routing (digest challenges, malformed requests) are not calls.
  final Set<String> _started = <String>{};
  StreamSubscription<B2buaCallEvent>? _callEventsSub;
  StreamSubscription<CallStarted>? _startedSub;

  /// Fires with the A-leg Call-ID of every call that ended (also calls
  /// that were never routed, e.g. a failed pickup).
  Stream<String> get callsEnded => _ended.stream;
  final StreamController<String> _ended = StreamController.broadcast();

  void _onCallEvent(B2buaCallEvent event) {
    // A pickup or retrieve INVITE that failed: not a call of its own.
    if (event is B2buaCallEnded) {
      router.routerFor(event.aCallId).activity.notTaking(event.aCallId);
      if (!_ended.isClosed) _ended.add(event.aCallId);
    }
    if (!_started.contains(event.aCallId)) return;
    final now = DateTime.now();
    switch (event) {
      case B2buaCallAnswered(
          :final aCallId,
          :final target,
          :final pickupCallId
        ):
        events.emit(
          CallAnswered(
            now,
            tenant: router.routerFor(aCallId).tenant,
            callId: aCallId,
            answeredBy: router.routerFor(aCallId).activity.answered(
                  aCallId,
                  target,
                  pickupCallId: pickupCallId,
                ),
            pickedUp: pickupCallId != null,
          ),
        );
      case B2buaOriginatorAnswered():
        // The router dials the second party ([CallRouter.originate]).
        break;
      case B2buaCallParked(:final aCallId, :final callerParked):
        final parked = router.routerFor(aCallId).activity.parked(aCallId);
        if (parked == null) return;
        events.emit(
          CallParked(
            now,
            tenant: router.routerFor(aCallId).tenant,
            callId: aCallId,
            slot: parked.slot,
            callerParked: callerParked,
            parkedBy: parked.parker,
          ),
        );
        _armParkTimeout(aCallId, parked.parker);
      case B2buaCallTransferred(
          :final aCallId,
          :final callerReplaced,
          :final target,
          :final joinedCallId,
          :final retrieveCallId,
        ):
        _parkTimers.remove(aCallId)?.cancel();
        events.emit(
          CallTransferred(
            now,
            tenant: router.routerFor(aCallId).tenant,
            callId: aCallId,
            callerReplaced: callerReplaced,
            connectedTo: router.routerFor(aCallId).activity.transferred(
                  aCallId,
                  callerReplaced: callerReplaced,
                  target: target,
                  joinedCallId: joinedCallId,
                  retrieveCallId: retrieveCallId,
                ),
            joinedCallId: joinedCallId,
          ),
        );
      case B2buaCallInfo(
          :final aCallId,
          :final fromCaller,
          :final contentType,
          :final body,
        ):
        final dtmf =
            dtmfFromInfo(contentType, utf8.decode(body, allowMalformed: true));
        if (dtmf == null) return;
        events.emit(
          DtmfReceived(
            now,
            tenant: router.routerFor(aCallId).tenant,
            callId: aCallId,
            fromCaller: fromCaller,
            digit: dtmf.digit,
            duration: dtmf.duration,
            source: DtmfSource.info,
          ),
        );
      case B2buaCallEnded(:final aCallId, :final statusCode):
        _started.remove(aCallId);
        _parkTimers.remove(aCallId)?.cancel();
        final owner = router.routerFor(aCallId)..activity.ended(aCallId);
        router.forget(aCallId);
        events.emit(
          CallEnded(
            now,
            tenant: owner.tenant,
            callId: aCallId,
            disposition: dispositionFor(event),
            sipStatus: statusCode,
          ),
        );
    }
  }

  /// Click-to-dial from [number] to [dial] ([CallRouter.originate]);
  /// returns the call's A-leg Call-ID. Throws [OriginateRefused].
  Future<String> originate(
    ExtensionNumber number,
    String dial, {
    OriginateOptions options = const OriginateOptions(),
  }) =>
      router.originate(
        number,
        dial,
        options: options,
        start: (first, then) =>
            b2bua.originate(first: first, then: then).aCallId,
      );

  /// Connects one party of answered call [callId] (the caller when
  /// [callerStays]) to [dial] in place of its peer
  /// ([CallRouter.redirectRoute], `B2bua.redirect`). Returns once the
  /// new party rings; `CallTransferred` follows if it answers. Throws
  /// [CallControlRefused].
  Future<void> redirect(
    String callId, {
    required bool callerStays,
    required String dial,
  }) async {
    final route = await router.routerFor(callId).redirectRoute(
          callId,
          callerStays: callerStays,
          dial: dial,
        );
    switch (route) {
      case null:
        throw const CallControlRefused(481, 'Call Not Answered');
      case B2buaReject(:final statusCode, :final reasonPhrase):
        throw CallControlRefused(statusCode, reasonPhrase);
      default:
        unawaited(
          b2bua.redirect(callId, callerStays: callerStays, route: route),
        );
    }
  }

  /// Parks one party of answered call [callId] (the caller when
  /// [parkCaller]) in [slot] or the first free slot, and releases its
  /// peer; returns the slot. Throws [CallControlRefused].
  Future<String> park(
    String callId, {
    required bool parkCaller,
    String? slot,
  }) async {
    final chosen = router.routerFor(callId).reserveParkSlot(
          callId,
          parkCaller: parkCaller,
          slot: slot,
        );
    if (!await b2bua.park(callId, parkCaller: parkCaller)) {
      router.routerFor(callId).activity.notParking(callId);
      throw const CallControlRefused(500, 'Park Failed');
    }
    return chosen;
  }

  /// Ends the call with A-leg [callId]: hangs it up when answered or
  /// parked, cancels it while it rings. `false` when there is no such
  /// call.
  Future<bool> hangup(String callId) async =>
      await b2bua.hangup(callId) || await b2bua.cancelPending(callId);

  final Scheduler _scheduler;
  final Map<String, ScheduledTask> _parkTimers = {};

  /// A parked call rings back [parker] after the park timeout, and again
  /// after each unanswered ring-back, [maxRingBacks] times; then it is
  /// hung up. With no [parker] device to ring it is hung up at once.
  void _armParkTimeout(String callId, ExtensionNumber? parker, [int n = 0]) {
    _parkTimers.remove(callId)?.cancel();
    _parkTimers[callId] = _scheduler.schedule(
      dialplanConfig.features.parkTimeout,
      () => unawaited(_ringBack(callId, parker, n)),
    );
  }

  /// Ring-backs before an unretrieved parked call is hung up.
  static const maxRingBacks = 3;

  Future<void> _ringBack(String callId, ExtensionNumber? parker, int n) async {
    _parkTimers.remove(callId);
    if (!b2bua.parkedCallIds.contains(callId)) return;
    final route = parker == null || n >= maxRingBacks
        ? null
        : await router.routerFor(callId).ringBackRoute(callId, parker);
    if (route == null) {
      await hangup(callId);
      return;
    }
    final connected = await b2bua.ringBack(callId, route);
    if (!connected && b2bua.parkedCallIds.contains(callId)) {
      _armParkTimeout(callId, parker, n + 1);
    }
  }

  /// How a finished B2BUA call is reported in [CallEnded].
  static CallDisposition dispositionFor(B2buaCallEnded event) =>
      switch (event.reason) {
        B2buaEndReason.callerHangup ||
        B2buaEndReason.calleeHangup ||
        B2buaEndReason.terminated ||
        B2buaEndReason.transferred =>
          CallDisposition.answered,
        B2buaEndReason.cancelled => CallDisposition.cancelled,
        B2buaEndReason.noAnswer => CallDisposition.noAnswer,
        B2buaEndReason.rejected => switch (event.statusCode) {
            486 || 600 => CallDisposition.busy,
            final code? when code >= 500 && code < 600 =>
              CallDisposition.failed,
            _ => CallDisposition.rejected,
          },
      };
}
