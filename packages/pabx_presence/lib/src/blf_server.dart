import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:pabx_call/pabx_call.dart';
import 'package:pabx_core/pabx_core.dart';
import 'package:pabx_store/pabx_store.dart';
import 'package:sip_auth/sip_auth.dart';
import 'package:sip_core/sip_core.dart';
import 'package:sip_event/sip_event.dart';
import 'package:sip_transaction/sip_transaction.dart';
import 'package:sip_transport/sip_transport.dart';

/// Busy lamp fields: the dialog event package (RFC 4235) for
/// extensions, park slots and custom lamps.
///
/// A device SUBSCRIBEs (`Event: dialog`, digest-authenticated like
/// REGISTER) to `sip:<number>@<domain>`, where the number is an
/// extension or a park slot. It gets a NOTIFY with the resource's
/// `dialog-info` at once and after every change [ActivityView]
/// reports. An extension shows `early` while ringing or calling out
/// and `confirmed` in a call; a slot is `confirmed` while a call is
/// parked there. Any other name starting with a letter is a custom lamp
/// ([lamps]): `confirmed` when `INUSE`, `BUSY` or `ONHOLD`, `early` when
/// `RINGING`, dark otherwise (also before an app sets it). Subscriptions end on expiry, on `Expires: 0`, or when a
/// NOTIFY gets 481 or no answer.
///
/// Runs on its own lane of the PBX socket ([PabxLane.presence]) with its
/// own transactions; NOTIFYs go back over the flow the SUBSCRIBE came in
/// on.
/// A tenant's side of the [BlfServer] (docs/plans/MULTITENANCY.md): its
/// domain and realm, extensions, call state and park slots. Custom lamps
/// stay the default tenant's.
final class BlfTenant {
  BlfTenant({
    required this.domain,
    required this.extensions,
    required this.activity,
    required this.authenticator,
    this.parkSlots = const [],
  });

  final String domain;
  final ExtensionRepository extensions;
  final ActivityView activity;
  final DigestChallenger authenticator;
  final List<String> parkSlots;
}

final class BlfServer {
  BlfServer({
    required this.transport,
    required this.domain,
    required this.store,
    required this.activity,
    required DigestChallenger authenticator,
    required this.contact,
    this.parkSlots = const [],
    CustomLamps? lamps,
    Scheduler scheduler = const SystemScheduler(),
    DateTime Function()? clock,
    this.tenantFor,
    this.onError,
  })  : lamps = lamps ?? CustomLamps(),
        _scheduler = scheduler,
        _clock = clock ?? DateTime.now {
    _registry.register(
      const StaticEventPackage(
        name: 'dialog',
        defaultExpires: 3600,
        minExpires: 30,
        maxExpires: 7200,
      ),
    );
    _handler = SubscribeHandler(
      registry: _registry,
      store: _subscriptions,
      contact: contact.toString(),
      authenticator: authenticator,
      clock: _clock,
    );
    _composer = NotifyComposer(store: _subscriptions);
    _manager = TransactionManager(
      scheduler: scheduler,
      send: (bytes, dest) => unawaited(
        transport.send(bytes, dest).catchError((Object e, StackTrace st) {
          onError?.call(e, st);
        }),
      ),
      onNewServerRequest: _onRequest,
    );
  }

  final SipTransport transport;

  /// The tenant whose domain a SUBSCRIBE names (its Request-URI host);
  /// `null` for the default tenant (this server's own [domain]).
  final BlfTenant? Function(String domain)? tenantFor;
  final Map<BlfTenant, SubscribeHandler> _tenantHandlers = {};
  final Set<ActivityView> _watchedActivity = {};
  final List<StreamSubscription<void>> _tenantChanges = [];
  final String domain;
  final PabxStore store;
  final ActivityView activity;

  /// The PBX's Contact for the subscription dialogs.
  final NameAddr contact;
  final List<String> parkSlots;

  /// Lamps apps set (ARI `custom:<name>`).
  final CustomLamps lamps;
  final void Function(Object error, StackTrace stack)? onError;
  final Scheduler _scheduler;
  final DateTime Function() _clock;

  final EventPackageRegistry _registry = EventPackageRegistry();
  final InMemorySubscriptionStore _subscriptions = InMemorySubscriptionStore();
  late final SubscribeHandler _handler;
  late final NotifyComposer _composer;
  late final TransactionManager _manager;
  final Map<SubscriptionId, _Watch> _watches = {};
  StreamSubscription<InboundSipMessage>? _incoming;
  StreamSubscription<void>? _changes;
  StreamSubscription<String>? _lampChanges;
  ScheduledTask? _sweep;

  static const _event = EventHeader(packageName: 'dialog');

  /// Live subscriptions.
  int get subscriptionCount => _watches.length;

  /// [callId] is one of this server's subscription dialogs.
  bool ownsCallId(String callId) => _callIds.containsKey(callId);

  /// Subscription Call-IDs, kept a minute after the subscription ends
  /// for the last NOTIFY's response.
  final Map<String, int> _callIds = {};

  void _forgetLater(String callId) => _scheduler.schedule(
        const Duration(minutes: 1),
        () {
          if (!_watches.keys.any((id) => id.callId == callId)) {
            _callIds.remove(callId);
          }
        },
      );

  Future<void> start() async {
    _incoming = transport.incoming.listen((inbound) {
      try {
        _manager.handle(inbound);
      } catch (e, st) {
        onError?.call(e, st);
      }
    });
    _changes = activity.changes.listen((_) => unawaited(_refresh()));
    _lampChanges = lamps.changes.listen((_) => unawaited(_refresh()));
    _armSweep();
  }

  Future<void> stop() async {
    _sweep?.cancel();
    await _changes?.cancel();
    await _lampChanges?.cancel();
    for (final s in _tenantChanges) {
      await s.cancel();
    }
    await _incoming?.cancel();
    _watches.clear();
  }

  void _armSweep() {
    _sweep = _scheduler.schedule(const Duration(seconds: 15), () {
      unawaited(_expire());
      _armSweep();
    });
  }

  // ---------------- SUBSCRIBE ----------------

  void _onRequest(InboundSipMessage inbound) {
    final req = inbound.message;
    if (req is! SipRequest || req.method == 'ACK') return;
    final ServerTransaction tx;
    try {
      tx = _manager.createServerTransaction(req, inbound.source);
    } catch (e, st) {
      onError?.call(e, st);
      return;
    }
    unawaited(
      _subscribe(req, inbound).then(
        (wire) {
          final rsp = const SipParser().parse(wire) as SipResponse;
          tx.sendResponse(rsp, wire);
        },
        onError: (Object e, StackTrace st) => onError?.call(e, st),
      ),
    );
  }

  Future<Uint8List> _subscribe(
    SipRequest req,
    InboundSipMessage inbound,
  ) async {
    if (req.method != 'SUBSCRIBE') {
      return _status(req, 405, 'Method Not Allowed');
    }
    final user = _userOf(req.requestUri);
    final tenant = _tenantOf(req.requestUri);
    final resource = user == null
        ? null
        : tenant == null
            ? await _resource(user)
            : await _tenantResource(user, tenant);
    if (resource == null) return _status(req, 404, 'Not Found');
    final handler = tenant == null
        ? _handler
        : _tenantHandlers[tenant] ??= SubscribeHandler(
            registry: _registry,
            store: _subscriptions,
            contact: contact.toString(),
            authenticator: tenant.authenticator,
            clock: _clock,
          );
    if (tenant != null && _watchedActivity.add(tenant.activity)) {
      _tenantChanges.add(
        tenant.activity.changes.listen((_) => unawaited(_refresh())),
      );
    }
    final outcome = await handler.handle(req);
    final sub = outcome.subscription;
    if (outcome.statusCode != 200 || sub == null) return outcome.wire;

    final watch = _watches[sub.id] ??
        _Watch(
          resource: resource,
          target: _contactOf(req) ?? req.parseFrom().uri,
          destination: inbound.source,
          local: _withTag(req.parseTo(), sub.id.toTag),
          remote: req.parseFrom(),
        );
    _watches[sub.id] = watch;
    _callIds[sub.id.callId] = 1;
    final ending = outcome.isTermination;
    // RFC 6665 §4.2.2: NOTIFY at once, after the 200.
    scheduleMicrotask(
      () => unawaited(
        _notify(
          sub.id,
          watch,
          terminated: ending,
          reason: TerminationReason.noresource,
        ),
      ),
    );
    return outcome.wire;
  }

  BlfTenant? _tenantOf(String requestUri) {
    final String host;
    try {
      host = SipUri.parse(requestUri).host.toLowerCase();
    } on SipParseError {
      return null;
    }
    if (host == domain.toLowerCase()) return null;
    return tenantFor?.call(host);
  }

  /// [tenant]'s extension or park slot `user` (no custom lamps).
  Future<_Resource?> _tenantResource(String user, BlfTenant tenant) async {
    final d = tenant.domain;
    final a = tenant.activity;
    if (tenant.parkSlots.contains(user)) return _Resource.slot(user, d, a);
    final byNumber = ExtensionNumber.tryParse(user);
    var ext =
        byNumber == null ? null : await tenant.extensions.byNumber(byNumber);
    if (ext == null) {
      final sipUser = SipUser.tryParse(user);
      if (sipUser != null) ext = await tenant.extensions.bySipUser(sipUser);
    }
    return ext == null ? null : _Resource.extension(ext.number, d, a);
  }

  /// `sip:<number>@domain`: an extension (by number or SIP user) or a
  /// park slot.
  Future<_Resource?> _resource(String user) async {
    if (parkSlots.contains(user)) return _Resource.slot(user, domain);
    final byNumber = ExtensionNumber.tryParse(user);
    var ext =
        byNumber == null ? null : await store.extensions.byNumber(byNumber);
    if (ext == null) {
      final sipUser = SipUser.tryParse(user);
      if (sipUser != null) ext = await store.extensions.bySipUser(sipUser);
    }
    if (ext != null) return _Resource.extension(ext.number, domain);
    return CustomLamps.isValidName(user) ? _Resource.lamp(user, domain) : null;
  }

  // ---------------- NOTIFY ----------------

  DialogInfo _infoFor(_Resource r, int version) {
    if (r.lamp case final name?) {
      final state = switch (lamps[name]) {
        LampState.inUse ||
        LampState.busy ||
        LampState.onHold =>
          DialogInfoState.confirmed,
        LampState.ringing => DialogInfoState.early,
        _ => null,
      };
      return DialogInfo(
        entity: r.entity,
        version: version,
        dialogs: [
          if (state != null)
            DialogInfoEntry(
              id: _id('lamp:$name'),
              state: state,
              direction: DialogDirection.recipient,
            ),
        ],
      );
    }
    final activity = r.activity ?? this.activity;
    if (r.slot case final slot?) {
      final callId = activity.parkedAt(slot);
      return DialogInfo(
        entity: r.entity,
        version: version,
        dialogs: [
          if (callId != null)
            DialogInfoEntry(
              id: _id(callId),
              state: DialogInfoState.confirmed,
              callId: callId,
              remoteIdentity: activity.parkedIdentity(callId)?.uri.toString(),
            ),
        ],
      );
    }
    return DialogInfo(
      entity: r.entity,
      version: version,
      dialogs: [
        for (final d in activity.dialogsOf(r.extension!))
          DialogInfoEntry(
            id: _id(d.callId),
            state:
                d.answered ? DialogInfoState.confirmed : DialogInfoState.early,
            callId: d.callId,
            direction: d.outgoing
                ? DialogDirection.initiator
                : DialogDirection.recipient,
            remoteIdentity: d.remote?.uri.toString(),
            remoteDisplay: d.remote?.displayName,
          ),
      ],
    );
  }

  /// A stable token per call for `<dialog id>`.
  static String _id(String callId) =>
      base64Url.encode(utf8.encode(callId)).replaceAll('=', '');

  Future<void> _refresh() async {
    for (final MapEntry(key: id, value: w) in _watches.entries.toList()) {
      final now = _infoFor(w.resource, w.version);
      if (_sameDialogs(now, w.last)) continue;
      await _notify(id, w);
    }
  }

  static bool _sameDialogs(DialogInfo a, DialogInfo? b) {
    if (b == null || a.dialogs.length != b.dialogs.length) return false;
    for (var i = 0; i < a.dialogs.length; i++) {
      if (a.dialogs[i] != b.dialogs[i]) return false;
    }
    return true;
  }

  Future<void> _notify(
    SubscriptionId id,
    _Watch w, {
    bool terminated = false,
    TerminationReason reason = TerminationReason.timeout,
  }) async {
    final sub = await _subscriptions.getById(id);
    if (sub == null) {
      _watches.remove(id);
      return;
    }
    final info = _infoFor(w.resource, w.version);
    w
      ..version += 1
      ..last = info;
    final left = sub.expiresAt.difference(_clock()).inSeconds;
    final end = terminated || left <= 0;
    final state = end
        ? SubscriptionStateHeader(
            kind: SubscriptionStateKind.terminated,
            reason: reason,
          )
        : SubscriptionStateHeader(
            kind: SubscriptionStateKind.active,
            expires: left,
          );
    final msg = await _composer.compose(
      subscriptionId: id,
      targetUri: w.target,
      via: _freshVia(),
      localAddress: w.local,
      remoteAddress: w.remote,
      contact: contact,
      event: _event,
      state: state,
      body: info.toBytes(),
      contentType: dialogInfoContentType,
    );
    if (msg == null) return;
    if (end) {
      _watches.remove(id);
      _forgetLater(id.callId);
    }
    final request = const SipParser().parse(msg.wire) as SipRequest;
    final tx = _manager.createNonInviteClient(
      request: request,
      requestBytes: msg.wire,
      destination: w.destination,
    );
    tx.events.listen((e) {
      switch (e) {
        case FinalResponseEvent(:final response):
          final code = response.statusCode;
          if (code == 481 || code >= 500 && code != 503) _drop(id);
        case TransactionTimeoutEvent() || TransportFailureEvent():
          _drop(id);
        default:
          break;
      }
    });
    tx.start();
  }

  void _drop(SubscriptionId id) {
    _watches.remove(id);
    _forgetLater(id.callId);
    unawaited(
      _subscriptions.getById(id).then((s) async {
        if (s == null) return;
        await _subscriptions.upsert(
          s.copyWith(state: SubscriptionStateKind.terminated),
        );
      }),
    );
  }

  Future<void> _expire() async {
    final now = _clock();
    for (final MapEntry(key: id, value: w) in _watches.entries.toList()) {
      final sub = await _subscriptions.getById(id);
      if (sub == null || !sub.expiresAt.isAfter(now)) {
        await _notify(id, w, terminated: true);
      }
    }
    await _subscriptions.sweep(now);
  }

  // ---------------- helpers ----------------

  ViaHeader _freshVia() {
    final ep = transport.localEndpoint;
    return ViaHeader(
      protocolName: 'SIP',
      protocolVersion: '2.0',
      transport: ep.protocol.token,
      host: ep.address.address,
      port: ep.port,
      params: SipParams.fromEntries([
        MapEntry('branch', 'z9hG4bK${_token()}'),
      ]),
    );
  }

  static final _rng = Random.secure();
  static String _token() => base64Url
      .encode(List<int>.generate(9, (_) => _rng.nextInt(256)))
      .replaceAll(RegExp('[^A-Za-z0-9]'), 'x');

  static String? _userOf(String requestUri) {
    try {
      return SipUri.parse(requestUri).user;
    } on Object {
      return null;
    }
  }

  static SipUri? _contactOf(SipRequest req) {
    final c = req.firstHeader('contact')?.value();
    if (c == null) return null;
    try {
      return NameAddr.parse(c).uri;
    } on Object {
      return null;
    }
  }

  static NameAddr _withTag(NameAddr to, String tag) => NameAddr.parse(
        '${to.toString().replaceAll(RegExp(r';\s*tag=[^;>]*'), '')};tag=$tag',
      );

  static Uint8List _status(SipRequest req, int code, String reason) {
    final sb = StringBuffer('SIP/2.0 $code $reason\r\n');
    for (final h in req.headersOf('via')) {
      sb.write('Via: ${h.value()}\r\n');
    }
    for (final (name, label) in const [
      ('from', 'From'),
      ('to', 'To'),
      ('call-id', 'Call-ID'),
      ('cseq', 'CSeq'),
    ]) {
      final h = req.firstHeader(name);
      if (h != null) sb.write('$label: ${h.value()}\r\n');
    }
    sb.write('Content-Length: 0\r\n\r\n');
    return Uint8List.fromList(utf8.encode(sb.toString()));
  }
}

final class _Resource {
  _Resource.extension(
    ExtensionNumber this.extension,
    String domain, [
    this.activity,
  ])  : slot = null,
        lamp = null,
        entity = 'sip:${extension.value}@$domain';
  _Resource.slot(String this.slot, String domain, [this.activity])
      : extension = null,
        lamp = null,
        entity = 'sip:$slot@$domain';
  _Resource.lamp(String this.lamp, String domain)
      : extension = null,
        slot = null,
        activity = null,
        entity = 'sip:$lamp@$domain';

  final ExtensionNumber? extension;
  final String? slot;
  final String? lamp;
  final String entity;

  /// A tenant's call state; `null`: the server's own (default tenant).
  final ActivityView? activity;
}

final class _Watch {
  _Watch({
    required this.resource,
    required this.target,
    required this.destination,
    required this.local,
    required this.remote,
  });

  final _Resource resource;
  final SipUri target;
  final Endpoint destination;
  final NameAddr local;
  final NameAddr remote;
  int version = 0;
  DialogInfo? last;
}
