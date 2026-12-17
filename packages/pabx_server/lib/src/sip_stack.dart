import 'dart:async';

import 'package:pabx_call/pabx_call.dart';
import 'package:pabx_core/pabx_core.dart';
import 'package:pabx_dialplan/pabx_dialplan.dart';
import 'package:pabx_presence/pabx_presence.dart';
import 'package:pabx_store/pabx_store.dart';
import 'package:sip_auth/sip_auth.dart';
import 'package:sip_b2bua/sip_b2bua.dart';
import 'package:sip_core/sip_core.dart';
import 'package:sip_media/sip_media.dart';
import 'package:sip_registrar/sip_registrar.dart';
import 'package:sip_transaction/sip_transaction.dart';
import 'package:sip_transport/sip_transport.dart';

import 'call_engine.dart';
import 'call_workers.dart';
import 'in_call_features.dart';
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
/// With `pbx.sipWorkers` above 0 the calls lane feeds a [CallWorkerPool]
/// instead: calls run on worker isolates started by [start], each with
/// its own [PabxCallEngine]; [media] is the engine their media anchors
/// use. [router] then only answers trunk lookups on this isolate.
///
/// Keys extensions press in answered calls drive [inCallFeatures]
/// (transfer, park) when the dial plan has their codes; [log] reports
/// what they did.
///
/// The caller owns [transport]: start it before [start] and close it
/// after [stop].
final class PabxSipStack {
  PabxSipStack({
    required this.config,
    required this.dialplanConfig,
    this.tenantDialplans = const {},
    required this.store,
    required this.transport,
    EventBus? events,
    LocationService? locations,
    Scheduler scheduler = const SystemScheduler(),
    HostResolver? resolveHost,
    B2buaBodyRewriter? bodyRewriter,
    this.media,
    String? contactHost,
    void Function(Object error, StackTrace stack)? onError,
    void Function(String message)? log,
  })  : events = events ?? EventBus(),
        _onError = onError {
    inCallFeatures = InCallFeatures(
      codes: dialplanConfig.features,
      callState: callState,
      transfer: redirect,
      park: (id, {required parkCaller}) => park(id, parkCaller: parkCaller),
      log: log,
      onError: onError,
    );
    tenantDomains = TenantDomains(config.domain);
    this.locations = EventingLocationService(
      inner: locations ?? InMemoryLocationService(),
      extensions: store.extensions,
      events: this.events,
      store: store,
      domains: tenantDomains,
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
        // Tenants' phones register in their own domain and realm.
        serves: tenantDomains.serves,
        authenticatorFor: (domain) => domain == config.domain.toLowerCase()
            ? digest
            : challengerFor(domain),
        policy: tenantRegistrationPolicy(store, tenantDomains),
      ),
      onError: onError,
    );
    final ep = transport.localEndpoint;
    _callsLane = _demux.lane(PabxLane.calls);
    final contact = _contact = NameAddr.parse(
      '<sip:pbx@${contactHost ?? ep.address.address}:${ep.port}>',
    );
    calls = PabxCallEngine(
      config: config,
      dialplanConfig: dialplanConfig,
      tenantDialplans: tenantDialplans,
      store: store,
      locations: this.locations,
      events: this.events,
      transport: _callsLane,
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
      onResolved: (trunk, address) {
        router.trunkResolved(trunk, address);
        _workers?.trunkResolved(trunk, address);
      },
      onError: onError,
    );
    final callWorkers = sipWorkersFor(config);
    _merged = callWorkers == 0 ? null : MergedActivity(callWorkers);
    blf = BlfServer(
      transport: _demux.lane(PabxLane.presence),
      domain: config.domain,
      store: store,
      activity: _merged ?? router.activity,
      authenticator: digest,
      contact: contact,
      parkSlots: dialplanConfig.features.parkSlots,
      lamps: lamps,
      scheduler: scheduler,
      tenantFor: _blfTenant,
      onError: onError,
    );
  }

  final Map<TenantId, BlfTenant> _blfTenants = {};

  /// Tenant busy lamps: the domain's tenant, its extensions, call state
  /// and park slots. On the main isolate's calls only: with call workers
  /// a tenant's lamps don't see its calls yet.
  BlfTenant? _blfTenant(String domain) {
    final tenant = tenantDomains.tenantOf(domain);
    if (tenant == null || tenant.isDefault) return null;
    final realm = tenantDomains.realmOf(tenant);
    final challenger = realm == null ? null : challengerFor(realm);
    if (realm == null || challenger == null) return null;
    return _blfTenants[tenant] ??= BlfTenant(
      domain: realm,
      extensions: store.tenant(tenant).extensions,
      activity: _workers?.tenantActivity(tenant) ??
          router.tenantRouter(tenant).activity,
      authenticator: challenger,
      parkSlots: tenantDialplans[tenant]?.features.parkSlots ?? const [],
    );
  }

  /// Call [callId]'s parties, whichever tenant has it (on this isolate
  /// or the call workers).
  CallState? callState(String callId) =>
      _workers?.callState(callId) ??
      router.routerFor(callId).activity.callState(callId);

  /// SIP domains of tenants (their phones' realms), read at [start].
  late final TenantDomains tenantDomains;
  final Map<String, DigestChallenger> _challengers = {};

  /// The digest challenger for tenant domain [domain] (its realm);
  /// `null` for a domain no tenant has.
  DigestChallenger? challengerFor(String domain) {
    final d = domain.toLowerCase();
    if (tenantDomains.tenantOf(d) == null) return null;
    return _challengers[d] ??= DigestChallenger(
      realm: d,
      passwordLookup: tenantPasswordLookup(store, tenantDomains),
    );
  }

  /// Lamps apps set (ARI `custom:<name>`), shown on busy lamp keys.
  final CustomLamps lamps = CustomLamps();

  final PabxConfig config;
  final DialplanConfig dialplanConfig;

  /// Each tenant's dial plan (`tenants:` in the config).
  final Map<TenantId, DialplanConfig> tenantDialplans;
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

  /// The media engine call workers' anchors use (`pbx.sipWorkers`).
  final RtpengineTransport? media;

  /// The call workers, once started with `pbx.sipWorkers` above 0.
  CallWorkerPool? get workers => _workers;
  CallWorkerPool? _workers;

  late final SipTransportDemux<PabxLane> _demux;
  late final SipTransport _callsLane;

  /// The call workers' calls, merged (`pbx.sipWorkers` above 0).
  late final MergedActivity? _merged;
  late final NameAddr _contact;
  final void Function(Object error, StackTrace stack)? _onError;
  final List<StreamSubscription<Object?>> _workerSubs = [];

  /// In-call feature codes pressed by extensions.
  late final InCallFeatures inCallFeatures;
  StreamSubscription<PabxEvent>? _featureSub;

  /// Who is in which call, as busy lamps see it: this isolate's calls, or
  /// every call worker's, merged.
  ActivityView get activity => _merged ?? router.activity;

  /// Answered calls, on this isolate or its call workers.
  int get activeCalls => _workers?.activeCalls ?? b2bua.activeCallIds.length;

  /// Calls still ringing, on this isolate or its call workers.
  int get ringingCalls => _workers?.ringingCalls ?? b2bua.pendingCallIds.length;

  /// Hangs up the call with A-leg [callId] (cancels it while it rings),
  /// wherever it runs.
  Future<void> hangup(String callId) async {
    final w = _workers;
    if (w == null) {
      await calls.hangup(callId);
    } else {
      w.hangup(callId);
    }
  }

  /// [PabxCallEngine.redirect], wherever call [callId] runs.
  Future<void> redirect(
    String callId, {
    required bool callerStays,
    required String dial,
  }) {
    final w = _workers;
    return w == null
        ? calls.redirect(callId, callerStays: callerStays, dial: dial)
        : w.redirect(callId, callerStays: callerStays, dial: dial);
  }

  /// [PabxCallEngine.park], wherever call [callId] runs.
  Future<String> park(String callId, {required bool parkCaller, String? slot}) {
    final w = _workers;
    return w == null
        ? calls.park(callId, parkCaller: parkCaller, slot: slot)
        : w.park(callId, parkCaller: parkCaller, slot: slot);
  }

  /// Sets extension [number]'s features (`null`: unchanged) in the store
  /// and on every call worker, for new calls; returns the extension as
  /// it is now, `null` when there is none.
  Future<Extension?> setExtensionFeatures(
    ExtensionNumber number, {
    bool? dnd,
    bool? callWaiting,
    CallForwarding? forward,
  }) async {
    final e = await store.extensions.byNumber(number);
    if (e == null) return null;
    final updated = e.copyWith(
      dnd: dnd,
      callWaiting: callWaiting,
      forward: forward,
    );
    await store.extensions.put(updated);
    _workers?.extensionChanged(updated);
    return updated;
  }

  /// Click-to-dial from [number] to [dial] ([CallRouter.originate]),
  /// wherever calls run; returns the call's A-leg Call-ID. Throws
  /// [OriginateRefused].
  Future<String> originate(
    ExtensionNumber number,
    String dial, {
    OriginateOptions options = const OriginateOptions(),
  }) {
    final w = _workers;
    return w == null
        ? calls.originate(number, dial, options: options)
        : w.originate(number, dial, options: options);
  }

  /// The codecs a side of [callId] may use (`ExtensionActivity.codecsFor`
  /// of the isolate the call runs on), for the media engine.
  List<String>? codecsFor(String callId, {required bool caller}) {
    final w = _workers?.mediaPolicy(callId, caller: caller);
    return w != null
        ? w.codecs
        : router.routerFor(callId).activity.codecsFor(callId, caller: caller);
  }

  /// A side's SRTP policy for [callId] (`ExtensionActivity.srtpFor`).
  SrtpPolicy? srtpFor(String callId, {required bool caller}) {
    final w = _workers?.mediaPolicy(callId, caller: caller);
    return w != null
        ? w.srtp
        : router.routerFor(callId).activity.srtpFor(callId, caller: caller);
  }

  Future<void> start() async {
    await tenantDomains.refresh(store);
    final n = _merged?.workers ?? 0;
    if (n == 0) {
      await calls.start();
    } else {
      await router.refreshTrunks();
      final pool = _workers = await CallWorkerPool.start(
        workers: n,
        config: config,
        dialplanConfig: dialplanConfig,
        tenantDialplans: tenantDialplans,
        store: store,
        transport: _callsLane,
        locations: locations,
        events: events,
        contact: _contact,
        media: media,
        activity: _merged,
        onError: _onError,
      );
      _workerSubs
        ..add(_callsLane.incoming.listen(pool.dispatch))
        ..add(trunks.changes.listen(pool.trunkChanged));
    }
    await registrar.start();
    await blf.start();
    _demux.start();
    await trunks.start();
    if (inCallFeatures.enabled) {
      _featureSub = events.events.listen(inCallFeatures.onEvent);
    }
  }

  Future<void> stop() async {
    await _featureSub?.cancel();
    inCallFeatures.close();
    for (final s in _workerSubs) {
      await s.cancel();
    }
    await trunks.stop();
    if (_workers case final w?) {
      await w.stop();
      await _merged?.close();
    } else {
      await calls.stop();
    }
    await blf.stop();
    await registrar.stop();
    await _demux.stop();
  }

  /// How a finished B2BUA call is reported in [CallEnded].
  static CallDisposition dispositionFor(B2buaCallEnded event) =>
      PabxCallEngine.dispositionFor(event);
}
