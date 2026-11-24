import 'dart:async';
import 'dart:io';

import 'package:sip_testnet/sip_testnet.dart';
import 'package:sip_transport/sip_transport.dart';

/// Deterministic environment for PBX scenarios: one [FakeScheduler], one
/// [VirtualNetwork], and an endpoint allocator.
///
/// Packets only move when virtual time advances, so tests drive futures
/// to completion with [run] instead of awaiting them directly.
final class Testbed {
  Testbed({NetworkPolicy policy = NetworkPolicy.ideal, int seed = 0xC0FFEE})
      : scheduler = FakeScheduler() {
    network = VirtualNetwork(scheduler: scheduler, policy: policy, seed: seed);
  }

  final FakeScheduler scheduler;
  late final VirtualNetwork network;

  var _nextHost = 1;
  final List<VirtualSipTransport> _transports = <VirtualSipTransport>[];

  /// A fresh UDP endpoint on its own 10.0.0.x address.
  Endpoint allocateEndpoint({int port = 5060}) => Endpoint(
        address: InternetAddress('10.0.0.${_nextHost++}'),
        port: port,
        protocol: TransportProtocol.udp,
      );

  /// A started transport bound to [endpoint] (or a freshly allocated
  /// one). Closed automatically by [close].
  Future<VirtualSipTransport> transport({Endpoint? endpoint}) async {
    final t = VirtualSipTransport(
      network: network,
      endpoint: endpoint ?? allocateEndpoint(),
    );
    await t.start();
    _transports.add(t);
    return t;
  }

  /// Drive [future] to completion by alternating microtask turns with
  /// [tick]s of virtual time. Throws [TimeoutException] if it has not
  /// completed after [maxVirtualTime].
  Future<T> run<T>(
    Future<T> future, {
    Duration tick = const Duration(milliseconds: 10),
    Duration maxVirtualTime = const Duration(seconds: 64),
  }) async {
    var done = false;
    late T value;
    Object? error;
    StackTrace? stack;
    unawaited(
      future.then(
        (v) {
          value = v;
          done = true;
        },
        onError: (Object e, StackTrace s) {
          error = e;
          stack = s;
          done = true;
        },
      ),
    );
    final deadline = scheduler.now + maxVirtualTime;
    while (!done) {
      await Future<void>.delayed(Duration.zero);
      if (done) break;
      if (scheduler.now >= deadline) {
        throw TimeoutException(
          'future did not complete within $maxVirtualTime of virtual time',
        );
      }
      scheduler.advance(tick);
    }
    if (error != null) Error.throwWithStackTrace(error!, stack!);
    return value;
  }

  /// Let in-flight packets and handlers settle for [duration] of
  /// virtual time.
  Future<void> settle({
    Duration duration = const Duration(milliseconds: 500),
    Duration tick = const Duration(milliseconds: 10),
  }) async {
    final end = scheduler.now + duration;
    while (scheduler.now < end) {
      await Future<void>.delayed(Duration.zero);
      scheduler.advance(tick);
    }
    await Future<void>.delayed(Duration.zero);
  }

  Future<void> close() async {
    for (final t in _transports) {
      await t.close();
    }
    _transports.clear();
  }
}
