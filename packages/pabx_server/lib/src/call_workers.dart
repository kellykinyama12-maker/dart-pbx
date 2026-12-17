import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:pabx_call/pabx_call.dart';
import 'package:pabx_core/pabx_core.dart';
import 'package:pabx_dialplan/pabx_dialplan.dart';
import 'package:pabx_store/pabx_store.dart';
import 'package:sip_core/sip_core.dart';
import 'package:sip_media/sip_media.dart';
import 'package:sip_registrar/sip_registrar.dart';
import 'package:sip_transport/sip_transport.dart';

import 'call_engine.dart';
import 'media.dart';

/// Call workers for a server with [cores] CPU cores (`sipWorkers: auto`):
/// one per core but one, between 1 and 8.
int autoSipWorkers(int cores) => (cores - 1).clamp(1, 8);

/// Call worker isolates for [config] on a machine with [cores] (default:
/// this one's) CPU cores: `sipWorkers`, or [autoSipWorkers] for `auto`.
int sipWorkersFor(PabxConfig config, {int? cores}) =>
    config.sipWorkers ?? autoSipWorkers(cores ?? Platform.numberOfProcessors);

/// Which of [workers] call workers handles [message] (CONCURRENCY.md, C4):
///
/// 1. a response whose top Via branch is `z9hG4bKw<k>-…`: worker `k`,
///    which sent the request;
/// 2. a Call-ID `w<k>.…`: worker `k`, whose B2BUA made the dialog (B
///    legs);
/// 3. any other Call-ID: a stable hash of it, so every message of a
///    dialog the PBX did not create (A legs) reaches the same worker.
///
/// Prefixes naming no worker (`k >= workers`) fall through to the hash.
/// [CallWorkerPool] puts some new calls elsewhere (pickup, park
/// retrieve, an extension's further calls) and remembers them by Call-ID.
int callWorkerFor(SipMessage message, int workers) =>
    taggedWorker(message, workers) ?? _fnv1a(message.callId ?? '') % workers;

/// The worker [message]'s branch (responses) or Call-ID names, if any
/// ([callWorkerFor] rules 1 and 2).
int? taggedWorker(SipMessage message, int workers) {
  if (message is SipResponse) {
    final via = message.firstHeader('via')?.value();
    final k = via == null ? null : _branchWorker(via);
    if (k != null && k < workers) return k;
  }
  final k = _callIdWorker(message.callId ?? '');
  return k != null && k < workers ? k : null;
}

const _cookie = 'z9hG4bK';

int? _branchWorker(String via) {
  final at = via.indexOf('branch=$_cookie' 'w');
  if (at < 0) return null;
  return _digitsBefore(via, at + 'branch='.length + _cookie.length + 1, '-');
}

int? _callIdWorker(String callId) =>
    callId.startsWith('w') ? _digitsBefore(callId, 1, '.') : null;

/// The number in [s] from [start] up to [end], when it is all digits.
int? _digitsBefore(String s, int start, String end) {
  var n = 0;
  for (var i = start; i < s.length && i < start + 3; i++) {
    final c = s.codeUnitAt(i);
    if (s[i] == end) return i == start ? null : n;
    if (c < 0x30 || c > 0x39) return null;
    n = n * 10 + c - 0x30;
  }
  return null;
}

int _fnv1a(String s) {
  var h = 0x811c9dc5;
  for (var i = 0; i < s.length; i++) {
    h = ((h ^ s.codeUnitAt(i)) * 0x01000193) & 0xffffffff;
  }
  return h;
}

/// One side's media policy, as `ExtensionActivity` gives it.
typedef SideMediaPolicy = ({List<String>? codecs, SrtpPolicy? srtp});

/// Calls (routing and the B2BUA) spread over worker isolates started up
/// front (`pbx.sipWorkers`, docs/plans/CONCURRENCY.md, C4).
///
/// The main isolate keeps the sockets, registrar, presence and trunk
/// monitor and hands each message of its calls lane to a worker
/// ([dispatch], [callWorkerFor]). Each worker runs a [PabxCallEngine] on
/// a copy of the store, and comes back to the main isolate to send, to
/// look up registrations, for media and with its call events, which are
/// published on [events] as if the calls ran here.
///
/// Workers start with the store as it is: entities changed later are not
/// seen by calls until restart.
///
/// Calls share state through the main isolate (C4 S2): each worker
/// reports its calls' changes ([CallSnapshot]s), merged into [activity]
/// (busy lamps read it), and is told which extensions are in a call on
/// another worker (busy when call waiting is off). A new INVITE goes to
/// the worker with the call it takes over (pickup, park retrieve), else
/// to the worker of the caller's latest call (so an attended transfer's
/// two calls meet in one B2BUA), else by [callWorkerFor]; the choice is
/// remembered by Call-ID for the dialog's later messages. Round-robin
/// ring groups rotate here.
///
/// A worker that dies is logged; its calls are lost, and messages for
/// it go to the next live worker, which rejects what it doesn't know.
final class CallWorkerPool {
  CallWorkerPool._(
    this.transport,
    this.locations,
    this.events,
    this.media,
    this.onError,
    this.activity,
    this._features,
  );

  /// Every worker's calls, merged.
  final MergedActivity activity;
  final FeatureCodes _features;

  /// Each other tenant's calls on every worker, merged
  /// (docs/plans/MULTITENANCY.md, T2).
  final Map<TenantId, MergedActivity> _tenantActivity = {};
  late final TenantDomains _tenantDomains;
  final Map<TenantId, FeatureCodes> _tenantFeatures = {};
  final Map<TenantId, Map<String, Extension>> _tenantBySipUser = {};
  final Map<TenantId, Map<String, Set<ExtensionNumber>>> _tenantPickup = {};

  /// Tenant [tenant]'s calls on every worker, merged.
  MergedActivity tenantActivity(TenantId tenant) => tenant.isDefault
      ? activity
      : _tenantActivity[tenant] ??= MergedActivity(activity.workers);

  /// Call [callId]'s parties, whichever tenant has it.
  CallState? callState(String callId) {
    if (activity.callState(callId) case final c?) return c;
    for (final a in _tenantActivity.values) {
      if (a.callState(callId) case final c?) return c;
    }
    return null;
  }

  /// Extensions by SIP user, and pickup groups' members, from the store
  /// at start (like the workers' copies).
  final Map<String, Extension> _bySipUser = {};
  final Map<String, Set<ExtensionNumber>> _pickupGroups = {};

  /// Call-IDs of calls put on a worker other than their hash's, with when
  /// a message for them was last seen ([_sweep]).
  final Map<String, ({int worker, int seenMs})> _pins = {};
  final Stopwatch _clock = Stopwatch()..start();
  Timer? _sweeper;

  final Map<ExtensionNumber, int> _rotation = {};

  /// The calls lane the workers send through.
  final SipTransport transport;
  final LocationService locations;
  final EventBus events;

  /// The media engine (or rtpengine) the workers' media anchors use.
  final RtpengineTransport? media;
  final void Function(Object error, StackTrace stack)? onError;

  final ReceivePort _inbox = ReceivePort();
  final List<_Worker> _workers = [];
  final Map<String, ({SideMediaPolicy caller, SideMediaPolicy callee})>
      _policies = {};
  var _closed = false;

  /// Starts [workers] isolates and completes when all are ready.
  static Future<CallWorkerPool> start({
    required int workers,
    required PabxConfig config,
    required DialplanConfig dialplanConfig,
    Map<TenantId, DialplanConfig> tenantDialplans = const {},
    required PabxStore store,
    required SipTransport transport,
    required LocationService locations,
    required EventBus events,
    required NameAddr contact,
    RtpengineTransport? media,
    MergedActivity? activity,
    void Function(Object error, StackTrace stack)? onError,
  }) async {
    if (workers < 1) throw ArgumentError.value(workers, 'workers', '>= 1');
    final pool = CallWorkerPool._(
      transport,
      locations,
      events,
      media,
      onError,
      activity ?? MergedActivity(workers),
      dialplanConfig.features,
    );
    final ready = <int, Completer<SendPort>>{
      for (var i = 0; i < workers; i++) i: Completer<SendPort>(),
    };
    pool._inbox.listen((msg) => pool._onMessage(msg, ready));
    final extensions = await store.extensions.all();
    for (final e in extensions) {
      pool._bySipUser[e.sipUser.value] = e;
      if (e.pickupGroup case final g?) {
        (pool._pickupGroups[g] ??= {}).add(e.number);
      }
    }
    pool._tenantDomains = TenantDomains(config.domain);
    await pool._tenantDomains.refresh(store);
    for (final t in await store.tenants.all()) {
      if (t.id.isDefault) continue;
      pool._tenantFeatures[t.id] =
          tenantDialplans[t.id]?.features ?? FeatureCodes();
      final users = pool._tenantBySipUser[t.id] = {};
      final groups = pool._tenantPickup[t.id] = {};
      for (final e in await store.tenant(t.id).extensions.all()) {
        users[e.sipUser.value] = e;
        if (e.pickupGroup case final g?) (groups[g] ??= {}).add(e.number);
      }
    }
    pool._sweeper = Timer.periodic(const Duration(seconds: 30), (_) {
      pool._sweep();
    });
    final trunks = await store.trunks.all();
    final routes = await store.inboundRoutes.all();
    final tenants = [
      for (final t in await store.tenants.all())
        (
          tenant: t,
          extensions: await store.tenant(t.id).extensions.all(),
          trunks: await store.tenant(t.id).trunks.all(),
          inboundRoutes: await store.tenant(t.id).inboundRoutes.all(),
        ),
    ];
    try {
      for (var i = 0; i < workers; i++) {
        final isolate = await Isolate.spawn(
          _callWorkerMain,
          _WorkerSetup(
            index: i,
            toFront: pool._inbox.sendPort,
            config: config,
            dialplanConfig: dialplanConfig,
            tenantDialplans: tenantDialplans,
            extensions: extensions,
            trunks: trunks,
            inboundRoutes: routes,
            tenants: tenants,
            localEndpoint: transport.localEndpoint,
            contact: '$contact',
            media: media != null,
          ),
          debugName: 'calls-$i',
          paused: true,
          errorsAreFatal: false,
        );
        isolate
          ..addOnExitListener(pool._inbox.sendPort, response: ['exit', i])
          ..addErrorListener(pool._inbox.sendPort)
          ..resume(isolate.pauseCapability!);
        pool._workers.add(_Worker(i, isolate));
      }
      for (final w in pool._workers) {
        w.port = await ready[w.index]!.future.timeout(
              const Duration(seconds: 30),
            );
      }
    } catch (_) {
      await pool.stop();
      rethrow;
    }
    return pool;
  }

  int get workerCount => _workers.length;

  /// Answered and ringing calls per worker, as last reported (about once
  /// a second).
  List<({int active, int ringing})> get callsPerWorker =>
      [for (final w in _workers) (active: w.active, ringing: w.ringing)];

  int get activeCalls => _workers.fold(0, (n, w) => n + w.active);
  int get ringingCalls => _workers.fold(0, (n, w) => n + w.ringing);

  /// Hands [inbound] to its worker.
  void dispatch(InboundSipMessage inbound) =>
      _live(workerFor(inbound.message))?.port?.send(inbound);

  /// The worker for [message] (see the class comment).
  int workerFor(SipMessage message) {
    final n = _workers.length;
    final tagged = taggedWorker(message, n);
    if (tagged != null) return tagged;
    final callId = message.callId ?? '';
    final pin = _pins[callId];
    if (pin != null) {
      _pins[callId] = (worker: pin.worker, seenMs: _clock.elapsedMilliseconds);
      return pin.worker;
    }
    if (message is SipRequest && message.method == 'INVITE') {
      final k = _newCallWorker(message);
      if (k != null && k < n) {
        _pins[callId] = (worker: k, seenMs: _clock.elapsedMilliseconds);
        return k;
      }
    }
    return _fnv1a(callId) % n;
  }

  /// Where a new INVITE from an extension must go, if it matters: the
  /// worker of the call it picks up or retrieves, or of the caller's
  /// latest call. As the dial plan reads it, synchronously.
  int? _newCallWorker(SipRequest req) {
    final String? dialled;
    final String? fromUser;
    final String fromHost;
    try {
      if (req.parseTo().tag != null) return null;
      dialled = SipUri.parse(req.requestUri).user;
      final from = req.parseFrom().uri;
      fromUser = from.user;
      fromHost = from.host;
    } on SipParseError {
      return null;
    }
    // A tenant's phone: its tenant's extensions, codes and calls.
    final tenant = _tenantDomains.tenantOf(fromHost);
    final own = tenant == null || tenant.isDefault;
    final activity = own ? this.activity : tenantActivity(tenant);
    final users = own ? _bySipUser : _tenantBySipUser[tenant] ?? const {};
    final pickupGroups =
        own ? _pickupGroups : _tenantPickup[tenant] ?? const {};
    final caller = fromUser == null ? null : users[fromUser];
    if (dialled == null || caller == null) return null;
    final f = own ? _features : _tenantFeatures[tenant] ?? _features;
    final dial = f.stripWithhold(dialled).$1;
    if (dial == f.pickup) {
      final group = pickupGroups[caller.pickupGroup];
      if (group == null) return null;
      return activity
          .ringingCall(group.contains, notFrom: caller.number)
          ?.worker;
    }
    if (f.parkSlots.contains(dial)) return activity.workerOfParked(dial);
    if (dial.startsWith(f.directedPickup)) {
      final target =
          ExtensionNumber.tryParse(dial.substring(f.directedPickup.length));
      if (target != null) {
        return activity
            .ringingCall((n) => n == target, notFrom: caller.number)
            ?.worker;
      }
    }
    // Another PBX registered as an extension places many calls at once.
    if (caller.trunk) return null;
    return activity.workerOf(caller.number);
  }

  /// Forgets pins of calls that ended (or never started) and saw no
  /// message for 64 s (RFC 3261 64*T1: retransmissions are over).
  void _sweep() {
    final now = _clock.elapsedMilliseconds;
    _pins.removeWhere(
      (id, p) => now - p.seenMs > 64000 && _workerOfAnyCall(id) == null,
    );
  }

  /// Hangs up the call with A-leg [callId] on the worker that has it.
  void hangup(String callId) => _live(_workerOfCall(callId) % _workers.length)
      ?.port
      ?.send(('hangup', callId));

  /// Click-to-dial from [number] to [dial] on the worker with
  /// [number]'s latest call (else the next in turn); returns the call's
  /// A-leg Call-ID. Throws [OriginateRefused], or [StateError] when no
  /// worker is alive or it failed.
  Future<String> originate(
    ExtensionNumber number,
    String dial, {
    OriginateOptions options = const OriginateOptions(),
  }) async {
    final k = activity.workerOf(number) ?? _nextOriginate++;
    try {
      return await _ask(
        k,
        (reply) => ('originate', number, dial, options, reply),
      ) as String;
    } on CallControlRefused catch (e) {
      throw OriginateRefused(e.status, e.reason);
    }
  }

  int _nextOriginate = 0;

  /// [PabxCallEngine.redirect] on the worker with call [callId].
  Future<void> redirect(
    String callId, {
    required bool callerStays,
    required String dial,
  }) =>
      _ask(
        _workerOfCall(callId),
        (reply) => ('redirect', callId, callerStays, dial, reply),
      );

  /// [PabxCallEngine.park] on the worker with call [callId].
  Future<String> park(
    String callId, {
    required bool parkCaller,
    String? slot,
  }) async =>
      await _ask(
        _workerOfCall(callId),
        (reply) => ('park', callId, parkCaller, slot, reply),
      ) as String;

  /// Sends worker [k] (or the next live one) the message [build] makes
  /// with a reply port; its answer, or a [CallControlRefused] it threw.
  Future<Object?> _ask(int k, Object Function(SendPort reply) build) async {
    final port = _live(k % _workers.length)?.port;
    if (port == null) throw StateError('no call worker is alive');
    final reply = ReceivePort();
    try {
      port.send(build(reply.sendPort));
      return switch (await reply.first.timeout(const Duration(seconds: 10))) {
        (final int status, final String reason) =>
          throw CallControlRefused(status, reason),
        ('error', final String message) => throw StateError(message),
        final value => value,
      };
    } finally {
      reply.close();
    }
  }

  /// The worker of call [callId], whichever tenant has it.
  int? _workerOfAnyCall(String callId) {
    if (activity.workerOfCall(callId) case final k?) return k;
    for (final a in _tenantActivity.values) {
      if (a.workerOfCall(callId) case final k?) return k;
    }
    return null;
  }

  int _workerOfCall(String callId) =>
      _workerOfAnyCall(callId) ??
      _pins[callId]?.worker ??
      _callIdWorker(callId) ??
      _fnv1a(callId);

  /// Extension [e] changed (its features): every worker takes the new
  /// one for its next calls.
  void extensionChanged(Extension e) {
    _bySipUser[e.sipUser.value] = e;
    _broadcast(('ext', e));
  }

  /// A trunk host went up or down (`TrunkMonitor.changes`).
  void trunkChanged(TrunkHostChange change) => _broadcast(('trunk', change));

  /// A trunk host resolved to [address] (`TrunkMonitor.onResolved`).
  void trunkResolved(Trunk trunk, InternetAddress address) =>
      _broadcast(('resolved', trunk.id, address));

  /// [callId]'s media policy for one side, as its worker sent it with the
  /// latest offer; `null` when none came.
  SideMediaPolicy? mediaPolicy(String callId, {required bool caller}) {
    final p = _policies[callId];
    return p == null ? null : (caller ? p.caller : p.callee);
  }

  /// Kills worker [index] at once, as a crash would (tests, drills).
  void killWorker(int index) =>
      _workers[index].isolate.kill(priority: Isolate.immediate);

  Future<void> stop() async {
    if (_closed) return;
    _closed = true;
    _sweeper?.cancel();
    for (final w in _workers) {
      if (w.alive && w.port != null) {
        w.port!.send('stop');
        await w.stopped.future
            .timeout(const Duration(seconds: 5), onTimeout: () {});
      }
      w.alive = false;
      w.isolate.kill(priority: Isolate.immediate);
    }
    _inbox.close();
  }

  /// Worker [k], or the next live one when it died.
  _Worker? _live(int k) {
    for (var i = 0; i < _workers.length; i++) {
      final w = _workers[(k + i) % _workers.length];
      if (w.alive) return w;
    }
    return null;
  }

  void _broadcast(Object message) {
    for (final w in _workers) {
      if (w.alive) w.port?.send(message);
    }
  }

  void _onMessage(Object? msg, Map<int, Completer<SendPort>> ready) {
    switch (msg) {
      case (
          'send',
          final int k,
          final int id,
          final List<int> bytes,
          final Endpoint to
        ):
        _reply(k, id, () => transport.send(bytes, to).then((_) => null));
      case ('loc', final int k, final int id, final String aor):
        _reply(k, id, () => locations.get(aor));
      case (
          'media',
          final int k,
          final int id,
          final RtpengineRequest req,
          final String? callId,
          final ({SideMediaPolicy caller, SideMediaPolicy callee})? policy,
        ):
        if (callId != null && policy != null) _policies[callId] = policy;
        final engine = media;
        _reply(
          k,
          id,
          () async =>
              await engine?.request(req) ??
              RtpengineResponse(statusCode: 503, bodyBytes: Uint8List(0)),
        );
      case ('event', final PabxEvent event):
        events.emit(event);
      case ('act', final int k, final String callId, final CallSnapshot? c):
        _pushBusy(activity.apply(k, callId, c));
      case (
          'tact',
          final int k,
          final TenantId tenant,
          final String callId,
          final CallSnapshot? c,
        ):
        _pushBusy(tenantActivity(tenant).apply(k, callId, c), tenant: tenant);
      case ('rr', final int k, final int id, final ExtensionNumber group):
        final start = _rotation[group] ?? 0;
        _rotation[group] = start + 1;
        _reply(k, id, () async => start);
      case ('ended', final String callId):
        _policies.remove(callId);
      case ('load', final int k, final int active, final int ringing):
        final w = _workers.elementAtOrNull(k);
        if (w != null) {
          w.active = active;
          w.ringing = ringing;
        }
      case ('error', final int k, final String error):
        onError?.call('call worker $k: $error', StackTrace.empty);
      case ('ready', final int k, final SendPort port):
        ready[k]?.complete(port);
      case ('stopped', final int k):
        final w = _workers.elementAtOrNull(k);
        if (w != null && !w.stopped.isCompleted) w.stopped.complete();
      case ['exit', final int k]:
        _died(k);
      case [final Object? error, final Object? stack]:
        onError?.call(
          'call worker: $error',
          StackTrace.fromString('$stack'),
        );
    }
  }

  void _pushBusy(List<BusyChange> changes, {TenantId? tenant}) {
    for (final c in changes) {
      final w = _workers.elementAtOrNull(c.worker);
      if (w == null || !w.alive) continue;
      w.port?.send(
        tenant == null
            ? ('busy', c.number, c.busy)
            : ('tbusy', tenant, c.number, c.busy),
      );
    }
  }

  void _reply(int k, int id, Future<Object?> Function() result) {
    Future.sync(result).then(
      (v) => _workers.elementAtOrNull(k)?.port?.send(('r', id, v, null)),
      onError: (Object e) =>
          _workers.elementAtOrNull(k)?.port?.send(('r', id, null, '$e')),
    );
  }

  void _died(int k) {
    final w = _workers.elementAtOrNull(k);
    if (w == null || !w.alive) return;
    w.alive = false;
    if (!w.stopped.isCompleted) w.stopped.complete();
    if (_closed) return;
    onError?.call(
      'call worker $k exited; its ${w.active + w.ringing} calls are lost',
      StackTrace.empty,
    );
    w.active = w.ringing = 0;
    _pushBusy(activity.dropWorker(k));
    for (final MapEntry(key: t, value: a) in _tenantActivity.entries) {
      _pushBusy(a.dropWorker(k), tenant: t);
    }
  }
}

final class _Worker {
  _Worker(this.index, this.isolate);

  final int index;
  final Isolate isolate;
  SendPort? port;
  var alive = true;
  var active = 0;
  var ringing = 0;
  final stopped = Completer<void>();
}

final class _WorkerSetup {
  const _WorkerSetup({
    required this.index,
    required this.toFront,
    required this.config,
    required this.dialplanConfig,
    required this.tenantDialplans,
    required this.extensions,
    required this.trunks,
    required this.inboundRoutes,
    required this.tenants,
    required this.localEndpoint,
    required this.contact,
    required this.media,
  });

  final int index;
  final SendPort toFront;
  final PabxConfig config;
  final DialplanConfig dialplanConfig;
  final Map<TenantId, DialplanConfig> tenantDialplans;
  final List<Extension> extensions;
  final List<Trunk> trunks;
  final List<InboundRoute> inboundRoutes;

  /// The other tenants and what they own (the above is the default's).
  final List<
      ({
        Tenant tenant,
        List<Extension> extensions,
        List<Trunk> trunks,
        List<InboundRoute> inboundRoutes,
      })> tenants;
  final Endpoint localEndpoint;
  final String contact;
  final bool media;
}

/// A call worker isolate: a [PabxCallEngine] whose transport, locations
/// and media are the main isolate's.
Future<void> _callWorkerMain(_WorkerSetup s) async {
  final k = s.index;
  final front = s.toFront;
  final inbox = ReceivePort();
  final pending = <int, Completer<Object?>>{};
  var nextId = 0;
  Future<Object?> ask(Object Function(int id) message) {
    final id = nextId++;
    final done = Completer<Object?>();
    pending[id] = done;
    front.send(message(id));
    return done.future;
  }

  final store = InMemoryPabxStore();
  for (final e in s.extensions) {
    await store.extensions.put(e);
  }
  for (final t in s.trunks) {
    await store.trunks.put(t);
  }
  for (final r in s.inboundRoutes) {
    await store.inboundRoutes.put(r);
  }
  for (final t in s.tenants) {
    await store.tenants.put(t.tenant);
    final scope = store.tenant(t.tenant.id);
    for (final e in t.extensions) {
      await scope.extensions.put(e);
    }
    for (final tr in t.trunks) {
      await scope.trunks.put(tr);
    }
    for (final r in t.inboundRoutes) {
      await scope.inboundRoutes.put(r);
    }
  }

  final transport = _FrontTransport(s.localEndpoint, (bytes, to) async {
    try {
      await ask((id) => ('send', k, id, bytes, to));
    } on String catch (e) {
      throw TransportError(e);
    }
  });
  final events = EventBus();
  events.events.listen((e) => front.send(('event', e)));
  final activity = ExtensionActivity(trackChanges: true);
  activity.changes.listen((_) {
    for (final (id, call) in activity.takeChanges()) {
      front.send(('act', k, id, call));
    }
  });
  final up = <(TrunkId, String), bool>{};
  late final PabxCallEngine engine;
  final anchor = s.media
      ? MediaAnchor(
          client: RtpengineClient(
            transport: _MediaProxy(k, ask, (callId) {
              SideMediaPolicy side(bool caller) => (
                    codecs: engine.router
                        .routerFor(callId)
                        .activity
                        .codecsFor(callId, caller: caller),
                    srtp: engine.router
                        .routerFor(callId)
                        .activity
                        .srtpFor(callId, caller: caller),
                  );
              return (caller: side(true), callee: side(false));
            }),
          ),
          defaultFlags: sipPhoneFlags,
        )
      : null;
  final rng = Random.secure();
  String token(int length) => String.fromCharCodes([
        for (var i = 0; i < length; i++)
          _tokenChars.codeUnitAt(rng.nextInt(_tokenChars.length)),
      ]);
  engine = PabxCallEngine(
    config: s.config,
    dialplanConfig: s.dialplanConfig,
    tenantDialplans: s.tenantDialplans,
    store: store,
    locations: _RemoteLocations(k, ask),
    events: events,
    transport: transport,
    contact: NameAddr.parse(s.contact),
    hostUp: (trunk, host) => up[(trunk.id, host)] ?? true,
    activity: activity,
    nextRotation: (group) async =>
        (await ask((id) => ('rr', k, id, group)))! as int,
    bodyRewriter: anchor == null ? null : anchorBodyRewriter(anchor),
    branchFactory: () => 'w$k-${token(16)}',
    callIdFactory: () => 'w$k.${token(20)}',
    // Tenants' calls are reported like the default tenant's, by tenant.
    trackTenantChanges: true,
    onTenantRouter: (r) => r.activity.changes.listen((_) {
      for (final (id, call) in r.activity.takeChanges()) {
        front.send(('tact', k, r.tenant, id, call));
      }
    }),
    onError: (e, st) => front.send(('error', k, '$e')),
  );
  engine.callsEnded.listen((id) => front.send(('ended', id)));
  await engine.start();

  var lastLoad = (-1, -1);
  final load = Timer.periodic(const Duration(seconds: 1), (_) {
    final now = (
      engine.b2bua.activeCallIds.length,
      engine.b2bua.pendingCallIds.length,
    );
    if (now == lastLoad) return;
    lastLoad = now;
    front.send(('load', k, now.$1, now.$2));
  });
  front.send(('ready', k, inbox.sendPort));

  await for (final msg in inbox) {
    switch (msg) {
      case InboundSipMessage():
        transport.deliver(msg);
      case ('r', final int id, final Object? value, final String? error):
        final done = pending.remove(id);
        if (done == null) break;
        error == null ? done.complete(value) : done.completeError(error);
      case ('trunk', final TrunkHostChange c):
        up[(c.trunk, c.host)] = c.up;
      case ('resolved', final TrunkId id, final InternetAddress address):
        final trunk = await store.trunks.byId(id);
        if (trunk != null) engine.router.trunkResolved(trunk, address);
      case ('hangup', final String callId):
        unawaited(engine.hangup(callId));
      case (
          'originate',
          final ExtensionNumber number,
          final String dial,
          final OriginateOptions options,
          final SendPort reply,
        ):
        _answer(
          reply,
          () => engine.originate(number, dial, options: options),
        );
      case (
          'redirect',
          final String callId,
          final bool callerStays,
          final String dial,
          final SendPort reply,
        ):
        _answer(
          reply,
          () async {
            await engine.redirect(
              callId,
              callerStays: callerStays,
              dial: dial,
            );
            return true;
          },
        );
      case (
          'park',
          final String callId,
          final bool parkCaller,
          final String? slot,
          final SendPort reply,
        ):
        _answer(
          reply,
          () => engine.park(callId, parkCaller: parkCaller, slot: slot),
        );
      case ('ext', final Extension e):
        await store.extensions.put(e);
      case ('busy', final ExtensionNumber number, final bool busy):
        activity.setBusyElsewhere(number, busy: busy);
      case (
          'tbusy',
          final TenantId tenant,
          final ExtensionNumber number,
          final bool busy,
        ):
        engine.router
            .tenantRouter(tenant)
            .activity
            .setBusyElsewhere(number, busy: busy);
      case 'stop':
        load.cancel();
        await engine.stop();
        await transport.close();
        front.send(('stopped', k));
        inbox.close();
    }
  }
}

/// Runs [work] and sends its result to [reply]: the value, `(status,
/// reason)` for a [CallControlRefused], or `('error', message)`.
void _answer(SendPort reply, Future<Object> Function() work) {
  unawaited(() async {
    try {
      reply.send(await work());
    } on CallControlRefused catch (e) {
      reply.send((e.status, e.reason));
    } catch (e) {
      reply.send(('error', '$e'));
    }
  }());
}

const _tokenChars =
    'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789';

/// The worker's [SipTransport]: messages the main isolate hands it, and
/// sends through the main isolate's socket.
final class _FrontTransport implements SipTransport {
  _FrontTransport(this.localEndpoint, this._send);

  @override
  final Endpoint localEndpoint;
  final Future<void> Function(List<int> bytes, Endpoint to) _send;
  final _incoming = StreamController<InboundSipMessage>.broadcast();
  final _events = StreamController<TransportEvent>.broadcast();

  @override
  Stream<InboundSipMessage> get incoming => _incoming.stream;

  @override
  Stream<TransportEvent> get events => _events.stream;

  void deliver(InboundSipMessage message) {
    if (!_incoming.isClosed) _incoming.add(message);
  }

  @override
  Future<void> start() async {}

  @override
  Future<void> close() async {
    await _incoming.close();
    await _events.close();
  }

  @override
  Future<void> send(List<int> bytes, Endpoint destination) =>
      _send(bytes, destination);
}

/// Registrations, looked up on the main isolate's registrar.
final class _RemoteLocations implements LocationService {
  _RemoteLocations(this._k, this._ask);

  final int _k;
  final Future<Object?> Function(Object Function(int id)) _ask;

  @override
  Future<List<Binding>> get(String aor) async =>
      ((await _ask((id) => ('loc', _k, id, aor))) as List<Object?>)
          .cast<Binding>();

  @override
  Future<void> upsert(Binding binding) => throw UnsupportedError('upsert');

  @override
  Future<bool> remove(String aor, String contactUriKey) =>
      throw UnsupportedError('remove');

  @override
  Future<void> removeAll(String aor) => throw UnsupportedError('removeAll');

  @override
  Future<void> sweep(DateTime now) => throw UnsupportedError('sweep');
}

/// Media requests, served by the main isolate's engine. Offers carry the
/// call's policy from this worker's `ExtensionActivity`
/// ([CallWorkerPool.mediaPolicy]).
final class _MediaProxy implements RtpengineTransport {
  _MediaProxy(this._k, this._ask, this._policyFor);

  final int _k;
  final Future<Object?> Function(Object Function(int id)) _ask;
  final ({SideMediaPolicy caller, SideMediaPolicy callee}) Function(
    String callId,
  ) _policyFor;

  @override
  Future<RtpengineResponse> request(RtpengineRequest req) async {
    final segs = req.path.split('/').where((s) => s.isNotEmpty).toList();
    final callId = segs.length >= 2 && segs[0] == 'calls'
        ? Uri.decodeComponent(segs[1])
        : null;
    final offer = callId != null &&
        req.method == 'POST' &&
        segs.length == 3 &&
        segs[2] == 'offer';
    final policy = offer ? _policyFor(callId) : null;
    return (await _ask((id) => ('media', _k, id, req, callId, policy)))!
        as RtpengineResponse;
  }

  @override
  Future<void> close() async {}
}
