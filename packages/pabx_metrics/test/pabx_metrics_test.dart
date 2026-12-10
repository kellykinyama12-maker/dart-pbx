import 'dart:io';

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

    test('reports stalls with the scheduler delta over the stalled tick',
        () async {
      var cpu = 0;
      final stalls = <Stall>[];
      final m = LoopLagMonitor(
        interval: const Duration(milliseconds: 5),
        stallThreshold: const Duration(milliseconds: 40),
        onStall: stalls.add,
        // Each sample adds 1 ms on CPU, 2 ms waiting.
        sched: () => SchedSample(
          onCpuNs: (cpu += 1) * 1000000,
          waitNs: cpu * 2000000,
        ),
      )..start();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(stalls, isEmpty, reason: 'no stall on an idle loop');
      final busy = Stopwatch()..start();
      while (busy.elapsedMilliseconds < 80) {}
      await Future<void>.delayed(const Duration(milliseconds: 30));
      m.stop();
      final s = stalls.single;
      expect(s.lagMicros, greaterThanOrEqualTo(60000));
      expect(s.windowMicros, greaterThan(s.lagMicros));
      expect((s.sched!.onCpuNs, s.sched!.waitNs), (1000000, 2000000));
      expect(s.cause, 'blocked', reason: '3 ms of 80 accounted for');
      expect(cpu, lessThan(10), reason: 'sampled every 10 ticks, not each');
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

  group('Stall.cause', () {
    Stall stall({int? cpuMs, int? waitMs}) => Stall(
          at: DateTime(2026),
          lagMicros: 90000,
          windowMicros: 150000,
          sched: cpuMs == null
              ? null
              : SchedSample(
                  onCpuNs: cpuMs * 1000000, waitNs: waitMs! * 1000000),
        );

    test('busy, preempted, blocked, unknown', () {
      expect(stall(cpuMs: 95, waitMs: 1).cause, 'cpu');
      expect(stall(cpuMs: 2, waitMs: 90).cause, 'waiting');
      expect(stall(cpuMs: 60, waitMs: 50).cause, 'waiting',
          reason: 'waiting wins when both reach half the stall');
      expect(stall(cpuMs: 10, waitMs: 10).cause, 'blocked');
      expect(stall().cause, 'unknown');
      expect(
        '${stall(cpuMs: 2, waitMs: 90)}',
        'stall 90.0 ms (waiting): on CPU 2.0 ms, waiting for CPU 90.0 ms',
      );
      expect('${stall()}', 'stall 90.0 ms (unknown)');
    });
  });

  group('SchedSampler', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('sched'));
    tearDown(() => dir.deleteSync(recursive: true));

    void task(String tid, String line) {
      Directory('${dir.path}/$tid').createSync();
      File('${dir.path}/$tid/schedstat').writeAsStringSync(line);
    }

    test('sums every thread, skipping unreadable ones', () {
      task('100', '5000000 200000 31\n');
      task('101', '1000000 800000 7\n');
      task('102', 'garbage');
      Directory('${dir.path}/103').createSync(); // exited: no schedstat
      final s = SchedSampler(taskDir: dir.path).sample()!;
      expect((s.onCpuNs, s.waitNs), (6000000, 1000000));
    });

    test('no data is null', () {
      expect(SchedSampler(taskDir: dir.path).sample(), isNull);
      expect(SchedSampler(taskDir: '${dir.path}/missing').sample(), isNull);
    });

    test('reads this process on Linux', () {
      final s = SchedSampler.forThisProcess()!.sample()!;
      expect(s.onCpuNs, greaterThan(0));
    }, testOn: 'linux');
  });
}
