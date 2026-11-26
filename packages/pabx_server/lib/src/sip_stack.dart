import 'dart:async';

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

/// The PBX's SIP side on one transport (decision D-006), normally the
/// [MultiSipTransport] from [openSipTransports]:
///
/// ```text
/// transport ─ SipTransportDemux ─┬─ registrar lane → RegistrarRunner
///                                └─ calls lane ────→ B2bua (A and B legs)
///                                                     └ CallRouter.route
/// ```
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
  }) : events = events ?? EventBus() {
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
      router: routePabxLane,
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
    );
    final ep = transport.localEndpoint;
    final contact = NameAddr.parse(
      '<sip:pbx@${contactHost ?? ep.address.address}:${ep.port}>',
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
  late final SipTransportDemux<PabxLane> _demux;

  Future<void> start() async {
    _callEventsSub = b2bua.callEvents.listen(_onCallEvent);
    _startedSub =
        events.on<CallStarted>().listen((e) => _started.add(e.callId));
    await registrar.start();
    await b2bua.start();
    _demux.start();
  }

  Future<void> stop() async {
    await b2bua.stop();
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
    if (!_started.contains(event.aCallId)) return;
    final now = DateTime.now();
    switch (event) {
      case B2buaCallAnswered(:final aCallId, :final target):
        events.emit(
          CallAnswered(
            now,
            callId: aCallId,
            answeredBy: router.activity.answered(aCallId, target),
          ),
        );
      case B2buaCallTransferred(
          :final aCallId,
          :final callerReplaced,
          :final target,
          :final joinedCallId,
        ):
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
            ),
            joinedCallId: joinedCallId,
          ),
        );
      case B2buaCallEnded(:final aCallId, :final statusCode):
        _started.remove(aCallId);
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
