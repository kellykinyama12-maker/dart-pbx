import 'package:pabx_metrics/pabx_metrics.dart';
import 'package:test/test.dart';

void main() {
  group('LatencyRecorder', () {
    test('nearest-rank percentiles and exact max', () {
      final r = LatencyRecorder();
      for (var i = 100; i >= 1; i--) {
        r.record(i);
      }
      final s = r.snapshot();
      expect(
        (s.count, s.p50, s.p90, s.p99, s.max),
        (100, 50, 90, 99, 100),
      );
    });

    test('an empty window reports zeros; reset starts a new window', () {
      final r = LatencyRecorder();
      expect(r.snapshot().count, 0);
      r
        ..record(5000)
        ..record(-3);
      final first = r.snapshot(reset: true);
      expect((first.count, first.p50, first.max), (2, 0, 5000));
      expect(r.snapshot(),
          isA<LatencySnapshot>().having((s) => s.count, 'count', 0));
    });

    test('stays bounded and representative beyond capacity', () {
      final r = LatencyRecorder(capacity: 1000);
      for (var i = 0; i < 100000; i++) {
        r.record(i % 1000);
      }
      final s = r.snapshot();
      expect(s.count, 100000);
      expect(s.max, 999);
      expect(s.p50, inInclusiveRange(450, 550));
      expect(s.p99, inInclusiveRange(970, 999));
    });

    test('formats milliseconds', () {
      const s =
          LatencySnapshot(count: 3, p50: 200, p90: 650, p99: 1900, max: 7400);
      expect('$s', 'p50 0.2 p90 0.7 p99 1.9 max 7.4 ms (n 3)');
    });
  });

  group('LoopLagMonitor', () {
    test('sees synchronous work blocking the event loop', () async {
      final m = LoopLagMonitor(interval: const Duration(milliseconds: 5))
        ..start();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      final busy = Stopwatch()..start();
      while (busy.elapsedMilliseconds < 80) {}
      await Future<void>.delayed(const Duration(milliseconds: 30));
      m.stop();
      final s = m.snapshot();
      expect(s.count, greaterThan(3));
      expect(s.max, greaterThanOrEqualTo(60000), reason: '80 ms blocked');
    });

    test('stops cleanly and can be restarted', () async {
      final m = LoopLagMonitor(interval: const Duration(milliseconds: 5))
        ..start();
      await Future<void>.delayed(const Duration(milliseconds: 40));
      m.stop();
      final n = m.snapshot().count;
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(m.snapshot().count, n, reason: 'no ticks after stop');
      expect(m.running, isFalse);
      m.start();
      await Future<void>.delayed(const Duration(milliseconds: 40));
      m.stop();
      expect(m.snapshot().count, greaterThan(n));
    });
  });
}
