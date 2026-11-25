@Tags(['perf'])
library;

import 'dart:io';

import 'package:test/test.dart';

import '../benchmark/relay_bench.dart';

/// P2 gate on benchmark/relay_bench.dart: 200 concurrent G.711 calls
/// through one engine isolate. JIT under `dart test`; for production
/// numbers run the AOT build on Linux (see the benchmark's header).
///
///   dart test -t perf test/relay_perf_test.dart
///   PERF_CALLS=50 PERF_SECONDS=5 PERF_MODE=bare dart test -t perf ...
void main() {
  final calls = int.parse(Platform.environment['PERF_CALLS'] ?? '200');
  final seconds = int.parse(Platform.environment['PERF_SECONDS'] ?? '10');
  final mode =
      BenchMode.values.byName(Platform.environment['PERF_MODE'] ?? 'engine');

  test('relays $calls G.711 calls on one isolate (${mode.name})', () async {
    final r = await runRelayBench(calls: calls, seconds: seconds, mode: mode);
    // ignore: avoid_print
    print(r);

    expect(r.packetsPerSecond, greaterThan(calls * 2 * 40),
        reason: 'offered load');
    expect(r.loss, lessThan(0.005));
    // Voice tolerates far more; the roadmap's < 1 ms is measured on the
    // Linux AOT build (docs/phases/P2.md).
    expect(r.percentile(0.5), lessThan(5000), reason: 'median < 5 ms');
  }, timeout: const Timeout(Duration(minutes: 2)));
}
