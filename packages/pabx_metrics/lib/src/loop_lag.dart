import 'dart:async';

import 'latency.dart';
import 'sched.dart';

/// One event-loop tick that fired much later than due.
final class Stall {
  const Stall({
    required this.at,
    required this.lagMicros,
    required this.windowMicros,
    this.sched,
  });

  /// When the late tick finally ran.
  final DateTime at;

  /// How late the tick fired.
  final int lagMicros;

  /// Wall time [sched] covers: from the last scheduler sample before the
  /// stall to the late tick (so at least [lagMicros]).
  final int windowMicros;

  /// What the process's threads did during [windowMicros], where known.
  final SchedSample? sched;

  /// Why the loop stalled, from [sched]: `waiting` when the process was
  /// ready to run but other processes had the CPU for at least half the
  /// stall, else `cpu` when it was busy for half the stall (its own code
  /// or garbage collection), else `blocked`: the process was neither
  /// running nor runnable, because it was blocked (e.g. on disk) or the
  /// whole virtual machine was paused by its host (common on shared-CPU
  /// cloud servers; see docs/phases/C.md); `unknown` without scheduler
  /// data.
  String get cause {
    final s = sched;
    if (s == null) return 'unknown';
    final half = lagMicros * 1000 ~/ 2;
    if (s.waitNs >= half) return 'waiting';
    if (s.onCpuNs >= half) return 'cpu';
    return 'blocked';
  }

  static String _ms(num micros) => (micros / 1000).toStringAsFixed(1);

  /// `stall 179.1 ms (waiting): on CPU 2.3 ms, waiting for CPU 171.0 ms`.
  @override
  String toString() {
    final s = sched;
    return 'stall ${_ms(lagMicros)} ms ($cause)'
        '${s == null ? '' : ': on CPU ${_ms(s.onCpuNs / 1000)} ms, '
            'waiting for CPU ${_ms(s.waitNs / 1000)} ms'}';
  }
}

/// Measures how late this isolate's event loop runs timers: the delay
/// any packet or SIP message waiting behind other work would see.
///
/// Every [interval] a one-shot timer is due; how much later than due it
/// fires is recorded. Near zero on an idle loop; a burst of synchronous
/// work (parsing a flood of SIP, a long garbage collection) shows up as
/// lag. One-shot timers (rather than `Timer.periodic`) keep a late tick
/// from being followed by catch-up ticks.
///
/// Ticks later than [stallThreshold] are reported to [onStall], with the
/// process's scheduler statistics since shortly before the stall when
/// [sched] is given ([SchedSampler.sample]), so a stall can be told
/// apart: busy, waiting for the CPU, or blocked. [sched] is called every
/// [schedEvery] ticks (and at each stall), since reading it costs far
/// more than a tick.
final class LoopLagMonitor {
  LoopLagMonitor({
    this.interval = const Duration(milliseconds: 10),
    LatencyRecorder? recorder,
    this.stallThreshold = const Duration(milliseconds: 20),
    this.onStall,
    this.sched,
    this.schedEvery = 10,
  }) : recorder = recorder ?? LatencyRecorder();

  final Duration interval;
  final LatencyRecorder recorder;
  final Duration stallThreshold;
  final void Function(Stall stall)? onStall;
  final SchedSample? Function()? sched;
  final int schedEvery;

  final Stopwatch _clock = Stopwatch();
  Timer? _timer;
  var _due = 0;
  var _ticks = 0;
  var _lastSchedAt = 0;
  SchedSample? _lastSched;

  bool get running => _timer != null;

  void start() {
    if (running) return;
    _clock
      ..reset()
      ..start();
    _ticks = 0;
    _lastSchedAt = 0;
    _lastSched = sched?.call();
    _schedule();
  }

  void _schedule() {
    _due = _clock.elapsedMicroseconds + interval.inMicroseconds;
    _timer = Timer(interval, _tick);
  }

  void _tick() {
    final now = _clock.elapsedMicroseconds;
    final lag = now - _due;
    recorder.record(lag);
    final stalled = lag > stallThreshold.inMicroseconds;
    final read = sched;
    if (read != null && (stalled || ++_ticks >= schedEvery)) {
      _ticks = 0;
      final s = read();
      final handler = onStall;
      if (stalled && handler != null) {
        final last = _lastSched;
        handler(
          Stall(
            at: DateTime.now(),
            lagMicros: lag,
            windowMicros: now - _lastSchedAt,
            sched: s == null || last == null ? null : s - last,
          ),
        );
      }
      _lastSched = s;
      _lastSchedAt = _clock.elapsedMicroseconds;
    } else if (stalled) {
      onStall?.call(
        Stall(at: DateTime.now(), lagMicros: lag, windowMicros: lag),
      );
    }
    if (_timer != null) _schedule();
  }

  /// Lag percentiles since the last reset; [reset] starts a new window.
  LatencySnapshot snapshot({bool reset = false}) =>
      recorder.snapshot(reset: reset);

  void stop() {
    _timer?.cancel();
    _timer = null;
    _clock.stop();
  }
}
