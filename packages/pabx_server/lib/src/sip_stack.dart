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

import 'call_engine.dart';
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
    final ep = transport.localEndpoint;
    final contact = NameAddr.parse(
      '<sip:pbx@${contactHost ?? ep.address.address}:${ep.port}>',
    );
    calls = PabxCallEngine(
      config: config,
      dialplanConfig: dialplanConfig,
      store: store,
      locations: this.locations,
      events: this.events,
      transport: _demux.lane(PabxLane.calls),
      contact: contact,
      scheduler: scheduler,
      resolveHost: resolveHost,
      hostUp: (trunk, host) => trunks.isUp(trunk, host),
      bodyRewriter: bodyRewriter,
      onError: onError,
    );
    trunks = TrunkMonitor(
      transport: _demux.lane(PabxLane.keepalive),
      store: store,
      domain: config.domain,
      contactFor: calls.contactFor,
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
  }

  final PabxConfig config;
  final DialplanConfig dialplanConfig;
  final PabxStore store;
  final SipTransport transport;
  final EventBus events;

  /// Bindings of registered devices, publishing registration events.
  late final LocationService locations;
  late final RegistrarRunner registrar;

  /// Routing and the B2BUA for calls ([PabxCallEngine]).
  late final PabxCallEngine calls;
  CallRouter get router => calls.router;
  B2bua get b2bua => calls.b2bua;

  /// Busy lamp fields (SUBSCRIBE `Event: dialog`).
  late final BlfServer blf;

  /// OPTIONS pings to trunk hosts; [TrunkMonitor.changes] reports hosts
  /// going up and down.
  late final TrunkMonitor trunks;

  /// The Contact for [peer]: over TLS always the PBX's host name, TLS port
  /// and `transport=tls` (a trunk's [Trunk.contactHost] when it has one),
  /// so in-dialog requests come back over TLS; otherwise [fallback].
  NameAddr contactFor(Endpoint peer, NameAddr fallback) =>
      peer.protocol == TransportProtocol.tls
          ? calls.contactFor(peer)
          : fallback;

  /// The Contact for [peer] when it is a trunk host that wants the PBX's
  /// host name ([Trunk.fqdnContact]) over TLS; `null` otherwise.
  NameAddr? trunkContact(Endpoint peer) => calls.trunkContact(peer);

  late final SipTransportDemux<PabxLane> _demux;

  Future<void> start() async {
    await calls.start();
    await registrar.start();
    await blf.start();
    _demux.start();
    await trunks.start();
  }

  Future<void> stop() async {
    await trunks.stop();
    await calls.stop();
    await blf.stop();
    await registrar.stop();
    await _demux.stop();
  }

  /// How a finished B2BUA call is reported in [CallEnded].
  static CallDisposition dispositionFor(B2buaCallEnded event) =>
      PabxCallEngine.dispositionFor(event);
}
