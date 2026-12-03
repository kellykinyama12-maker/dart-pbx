import 'dart:async';

import 'package:pabx_call/pabx_call.dart';
import 'package:pabx_core/pabx_core.dart';
import 'package:pabx_dialplan/pabx_dialplan.dart';
import 'package:pabx_presence/pabx_presence.dart';
import 'package:pabx_store/pabx_store.dart';
import 'package:sip_auth/sip_auth.dart';
import 'package:sip_b2bua/sip_b2bua.dart';
import 'package:sip_core/sip_core.dart';
import 'package:sip_registrar/sip_registrar.dart';
import 'package:sip_transaction/sip_transaction.dart';
import 'package:sip_transport/sip_transport.dart';

import 'transports.dart';

/// The PBX's SIP side on one transport (decision D-006), normally the
/// [MultiSipTransport] from [openSipTransports]:
///
/// ```text
/// transport ─ SipTransportDemux ─┬─ registrar lane → RegistrarRunner
///                                ├─ presence lane ─→ BlfServer
///                                ├─ keepalive lane → TrunkMonitor (OPTIONS)
///                                └─ calls lane ────→ B2bua (A and B legs)
///                                                     └ CallRouter.route
/// ```
///
/// Toward trunks with [Trunk.fqdnContact] (Microsoft Teams Direct
/// Routing) the PBX's Contact is `<sip:pbx@host:tlsPort;transport=tls>`
/// on calls and pings; trunks without [Trunk.allowRefer] see no REFER in
/// `Allow`.
///
/// The caller owns [transport]: start it before [start] and close it
/// after [stop].
final class PabxSipStack {
  PabxSipStack({
    required this.config,
    required this.dialplanConfig,
    required this.store,
    required this.transport,
    EventBus? events,
    LocationService? locations,
    Scheduler scheduler = const SystemScheduler(),
    HostResolver? resolveHost,
    B2buaBodyRewriter? bodyRewriter,
    String? contactHost,
    void Function(Object error, StackTrace stack)? onError,
  })  : events = events ?? EventBus(),
        _scheduler = scheduler {
    this.locations = EventingLocationService(
      inner: locations ?? InMemoryLocationService(),
      extensions: store.extensions,
      events: this.events,
    );
    final digest = DigestChallenger(
      realm: config.domain,
      passwordLookup: extensionPasswordLookup(
        store.extensions,
        realm: config.domain,
      ),
    );
    _demux = SipTransportDemux<PabxLane>(
      inner: transport,
      router: pabxLaneRouter(
        isSubscription: (id) => blf.ownsCallId(id),
        isKeepalive: (id) => trunks.ownsCallId(id),
      ),
      onError: onError,
    );
    registrar = RegistrarRunner(
      transport: _demux.lane(PabxLane.registrar),
      registrar: Registrar(
        locationService: this.locations,
        servedDomains: {config.domain},
        authenticator: digest,
        policy: extensionRegistrationPolicy(store.extensions),
      ),
      onError: onError,
    );
    router = CallRouter(
      config: config,
      store: store,
      locations: this.locations,
      dialplan: Dialplan(dialplanConfig, StoreDialplanDirectory(store)),
      authenticator: digest,
      events: this.events,
      resolveHost: resolveHost,
      transports: listenerProtocols(config),
      hostUp: (trunk, host) => trunks.isUp(trunk, host),
    );
    final ep = transport.localEndpoint;
    final contact = NameAddr.parse(
      '<sip:pbx@${contactHost ?? ep.address.address}:${ep.port}>',
    );
    _tlsPort = config.listeners
            .where((l) => l.transport == SipTransportKind.tls)
            .firstOrNull
            ?.port ??
        5061;
    trunks = TrunkMonitor(
      transport: _demux.lane(PabxLane.keepalive),
      store: store,
      domain: config.domain,
      contactFor: (peer) => contactFor(peer, contact),
      resolveHost: resolveHost,
      scheduler: scheduler,
      onResolved: router.trunkResolved,
      onError: onError,
    );
    blf = BlfServer(
      transport: _demux.lane(PabxLane.presence),
      domain: config.domain,
      store: store,
      activity: router.activity,
      authenticator: digest,
      contact: contact,
      parkSlots: dialplanConfig.features.parkSlots,
      scheduler: scheduler,
      onError: onError,
    );
    final calls = _demux.lane(PabxLane.calls);
    b2bua = B2bua(
      aTransport: calls,
      bTransport: calls,
      aLocalContact: contact,
      bLocalContact: contact,
      routeInvite: router.route,
      onRefer: router.onRefer,
      onJoin: router.onJoin,
      contactFor: (peer) => contactFor(peer, contact),
      allowFor: (peer) => router.trunkAt(peer.address)?.allowRefer == false
          ? _allowWithoutRefer
          : B2bua.defaultAllow,
      scheduler: scheduler,
      ringTimeout: config.ringTimeout,
      bodyRewriter: bodyRewriter,
      onError: onError,
    );
  }

  final PabxConfig config;
  final DialplanConfig dialplanConfig;
  final PabxStore store;
  final SipTransport transport;
  final EventBus events;

  /// Bindings of registered devices, publishing registration events.
  late final LocationService locations;
  late final RegistrarRunner registrar;
  late final CallRouter router;
  late final B2bua b2bua;

  /// Busy lamp fields (SUBSCRIBE `Event: dialog`).
  late final BlfServer blf;

  /// OPTIONS pings to trunk hosts; [TrunkMonitor.changes] reports hosts
  /// going up and down.
  late final TrunkMonitor trunks;
  late final int _tlsPort;

  static final _allowWithoutRefer =
      B2bua.defaultAllow.split(', ').where((m) => m != 'REFER').join(', ');

  /// The Contact for [peer]: over TLS always the PBX's host name, TLS port
  /// and `transport=tls` (a trunk's [Trunk.contactHost] when it has one),
  /// so in-dialog requests come back over TLS; otherwise [fallback].
  NameAddr contactFor(Endpoint peer, NameAddr fallback) {
    if (peer.protocol != TransportProtocol.tls) return fallback;
    return trunkContact(peer) ??
        NameAddr.parse(
          '<sip:pbx@${config.domain}:$_tlsPort;transport=tls>',
        );
  }

  /// The Contact for [peer] when it is a trunk host that wants the PBX's
  /// host name ([Trunk.fqdnContact]) over TLS; `null` otherwise.
  NameAddr? trunkContact(Endpoint peer) {
    if (peer.protocol != TransportProtocol.tls) return null;
    final trunk = router.trunkAt(peer.address);
    if (trunk == null || !trunk.fqdnContact) return null;
    return NameAddr.parse(
      '<sip:pbx@${trunk.contactHost ?? config.domain}:$_tlsPort;'
      'transport=tls>',
    );
  }

  late final SipTransportDemux<PabxLane> _demux;

  Future<void> start() async {
    _callEventsSub = b2bua.callEvents.listen(_onCallEvent);
    _startedSub =
        events.on<CallStarted>().listen((e) => _started.add(e.callId));
    await router.refreshTrunks();
    await registrar.start();
    await blf.start();
    await b2bua.start();
    _demux.start();
    await trunks.start();
  }

  Future<void> stop() async {
    for (final t in _parkTimers.values) {
      t.cancel();
    }
    _parkTimers.clear();
    await trunks.stop();
    await b2bua.stop();
    await blf.stop();
    await registrar.stop();
    await _demux.stop();
    await _callEventsSub?.cancel();
    await _startedSub?.cancel();
  }

  // A-leg Call-IDs the CallRouter routed. INVITEs it refused before
  // routing (digest challenges, malformed requests) are not calls.
  final Set<String> _started = <String>{};
  StreamSubscription<B2buaCallEvent>? _callEventsSub;
  StreamSubscription<CallStarted>? _startedSub;

  void _onCallEvent(B2buaCallEvent event) {
    // A pickup or retrieve INVITE that failed: not a call of its own.
    if (event is B2buaCallEnded) router.activity.notTaking(event.aCallId);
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
            callId: aCallId,
            answeredBy: router.activity.answered(
              aCallId,
              target,
              pickupCallId: pickupCallId,
            ),
            pickedUp: pickupCallId != null,
          ),
        );
      case B2buaCallParked(:final aCallId, :final callerParked):
        final parked = router.activity.parked(aCallId);
        if (parked == null) return;
        events.emit(
          CallParked(
            now,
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
            callId: aCallId,
            callerReplaced: callerReplaced,
            connectedTo: router.activity.transferred(
              aCallId,
              callerReplaced: callerReplaced,
              target: target,
              joinedCallId: joinedCallId,
              retrieveCallId: retrieveCallId,
            ),
            joinedCallId: joinedCallId,
          ),
        );
      case B2buaCallEnded(:final aCallId, :final statusCode):
        _started.remove(aCallId);
        _parkTimers.remove(aCallId)?.cancel();
        router.activity.ended(aCallId);
        events.emit(
          CallEnded(
            now,
            callId: aCallId,
            disposition: dispositionFor(event),
            sipStatus: statusCode,
          ),
        );
    }
  }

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
        : await router.ringBackRoute(callId, parker);
    if (route == null) {
      await b2bua.hangup(callId);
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
