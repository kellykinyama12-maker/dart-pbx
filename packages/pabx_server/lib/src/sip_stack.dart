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

/// The PBX's SIP side on one socket (decision D-006):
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
    await registrar.start();
    await b2bua.start();
    _demux.start();
  }

  Future<void> stop() async {
    await b2bua.stop();
    await registrar.stop();
    await _demux.stop();
  }
}
