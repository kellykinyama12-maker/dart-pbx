import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:pabx_core/pabx_core.dart';
import 'package:pabx_store/pabx_store.dart';
import 'package:sip_core/sip_core.dart';
import 'package:sip_transaction/sip_transaction.dart';
import 'package:sip_transport/sip_transport.dart';
import 'package:sip_uac/sip_uac.dart';

import 'call_router.dart' show HostResolver;

/// A trunk host went up or down.
final class TrunkHostChange {
  const TrunkHostChange(this.trunk, this.host, {required this.up, this.reason});

  final TrunkId trunk;
  final String host;
  final bool up;

  /// Why it is down: the status code, `timeout` or the transport error.
  final String? reason;

  @override
  String toString() =>
      'trunk ${trunk.value} host $host ${up ? 'up' : 'down ($reason)'}';
}

/// Pings every host of each trunk with an [Trunk.optionsInterval] with
/// OPTIONS (RFC 3261 §11), as Microsoft Teams Direct Routing requires of
/// an SBC, and keeps which hosts answer. [isUp] feeds
/// `CallRouter.hostUp`: hosts that stopped answering are tried last.
///
/// Any response but 408 and 503 counts as up; a timeout, a transport
/// failure, 408 or 503 as down. Hosts not pinged yet count as up.
/// Runs on its own socket lane (`PabxLane.keepalive`); [ownsCallId]
/// tells the lane router which responses are its.
final class TrunkMonitor {
  TrunkMonitor({
    required SipTransport transport,
    required this.store,
    required this.domain,
    required this.contactFor,
    HostResolver? resolveHost,
    Scheduler scheduler = const SystemScheduler(),
    SipTimers timers = const SipTimers(),
    this.onResolved,
    this.onError,
    DateTime Function()? clock,
    Random? random,
  })  : _scheduler = scheduler,
        _clock = clock ?? DateTime.now,
        _resolve = resolveHost ?? _lookup,
        _rng = random ?? Random.secure(),
        _runner = TransactionalUacRunner(
          transport: transport,
          localContact: NameAddr.parse('<sip:pbx@$domain>'),
          scheduler: scheduler,
          timers: timers,
          onError: onError,
          random: random,
        );

  final PabxStore store;

  /// The PBX domain, for `From` when a trunk has no [Trunk.contactHost].
  final String domain;

  /// The Contact the PBX gives a peer (as on calls).
  final NameAddr Function(Endpoint peer) contactFor;

  /// A trunk host resolved to an address (`CallRouter.trunkResolved`).
  final void Function(Trunk trunk, InternetAddress address)? onResolved;
  final void Function(Object error, StackTrace stack)? onError;

  final Scheduler _scheduler;
  final DateTime Function() _clock;
  final HostResolver _resolve;
  final Random _rng;
  final TransactionalUacRunner _runner;

  final Map<(TrunkId, String), bool> _up = {};
  final Map<TrunkId, DateTime> _lastPing = {};
  final Set<String> _callIds = {};
  final StreamController<TrunkHostChange> _changes =
      StreamController.broadcast();
  ScheduledTask? _timer;
  bool _running = false;

  /// Hosts going up or down.
  Stream<TrunkHostChange> get changes => _changes.stream;

  /// How often trunks are checked for a due ping.
  static const tick = Duration(seconds: 5);

  bool isUp(Trunk trunk, String host) => _up[(trunk.id, host)] ?? true;

  /// What the last ping of [trunk]'s [host] found, with why it is down;
  /// `null` before the first answer (or timeout).
  ({bool up, String? reason})? hostState(Trunk trunk, String host) {
    final key = (trunk.id, host);
    final up = _up[key];
    return up == null ? null : (up: up, reason: up ? null : _reasons[key]);
  }

  final Map<(TrunkId, String), String?> _reasons = {};

  bool ownsCallId(String callId) => _callIds.contains(callId);

  Future<void> start() async {
    _runner.start();
    _running = true;
    _schedule(Duration.zero);
  }

  Future<void> stop() async {
    _running = false;
    _timer?.cancel();
    _timer = null;
    await _runner.stop();
    await _changes.close();
  }

  void _schedule(Duration after) {
    if (!_running) return;
    _timer = _scheduler.schedule(after, () async {
      try {
        await pingDue(_clock());
      } catch (e, st) {
        onError?.call(e, st);
      }
      _schedule(tick);
    });
  }

  /// Pings the trunks whose interval has passed since their last ping
  /// at [now]. Public for tests.
  Future<void> pingDue(DateTime now) async {
    final trunks = await store.trunks.all();
    bool gone((TrunkId, String) k) =>
        !trunks.any((t) => t.id == k.$1 && t.hosts.contains(k.$2));
    _up.removeWhere((k, _) => gone(k));
    _reasons.removeWhere((k, _) => gone(k));
    final pings = <Future<void>>[];
    for (final trunk in trunks) {
      final interval = trunk.optionsInterval;
      if (!trunk.enabled || interval == null) continue;
      final last = _lastPing[trunk.id];
      if (last != null && now.difference(last) < interval) continue;
      _lastPing[trunk.id] = now;
      for (final host in trunk.hosts) {
        pings.add(_ping(trunk, host));
      }
    }
    await Future.wait(pings);
  }

  Future<void> _ping(Trunk trunk, String host) async {
    final protocol = switch (trunk.transport) {
      TrunkTransport.udp => TransportProtocol.udp,
      TrunkTransport.tcp => TransportProtocol.tcp,
      TrunkTransport.tls => TransportProtocol.tls,
    };
    final address = await _resolve(host);
    if (address == null) {
      _set(trunk, host, up: false, reason: 'unresolved');
      return;
    }
    onResolved?.call(trunk, address);
    final destination = Endpoint(
      address: address,
      port: trunk.port,
      protocol: protocol,
    );
    final fromHost = trunk.fqdnContact ? trunk.contactHost ?? domain : domain;
    final callId = 'ka-${_rng.nextInt(1 << 32).toRadixString(16)}'
        '${_rng.nextInt(1 << 32).toRadixString(16)}@$fromHost';
    _callIds.add(callId);
    try {
      final handle = await _runner.send(
        OutboundRequest(
          method: 'OPTIONS',
          requestUri: SipUri.parse(
            'sip:$host:${trunk.port}'
            '${protocol == TransportProtocol.udp ? '' : ';transport=${protocol.token.toLowerCase()}'}',
          ),
          from: NameAddr.parse('<sip:pbx@$fromHost>'),
          to: NameAddr.parse('<sip:$host>'),
          callId: callId,
          contact: contactFor(destination),
        ),
        destination,
      );
      final rsp = await handle.finalResponse;
      final code = rsp.statusCode;
      _set(
        trunk,
        host,
        up: code != 408 && code != 503,
        reason: '$code ${rsp.reasonPhrase}',
      );
    } on UacTransactionTimeoutException {
      _set(trunk, host, up: false, reason: 'timeout');
    } on UacTransportFailureException catch (e) {
      _set(trunk, host, up: false, reason: '$e');
    } on Object catch (e) {
      _set(trunk, host, up: false, reason: '$e');
    } finally {
      _callIds.remove(callId);
    }
  }

  void _set(Trunk trunk, String host, {required bool up, String? reason}) {
    final key = (trunk.id, host);
    // Unknown hosts count as up, so the first answer is no change.
    final was = _up[key] ?? true;
    _up[key] = up;
    _reasons[key] = reason;
    if (was != up && !_changes.isClosed) {
      _changes.add(
        TrunkHostChange(trunk.id, host, up: up, reason: up ? null : reason),
      );
    }
  }

  static Future<InternetAddress?> _lookup(String host) async {
    final literal = InternetAddress.tryParse(host);
    if (literal != null) return literal;
    try {
      final found = await InternetAddress.lookup(host);
      return found.isEmpty ? null : found.first;
    } on SocketException {
      return null;
    }
  }
}
