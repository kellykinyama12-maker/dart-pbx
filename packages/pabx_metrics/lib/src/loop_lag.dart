import 'dart:async';

import 'latency.dart';

/// Measures how late this isolate's event loop runs timers: the delay
/// any packet or SIP message waiting behind other work would see.
///
/// Every [interval] a one-shot timer is due; how much later than due it
/// fires is recorded. Near zero on an idle loop; a burst of synchronous
/// work (parsing a flood of SIP, a long garbage collection) shows up as
/// lag. One-shot timers (rather than `Timer.periodic`) keep a late tick
/// from being followed by catch-up ticks.
final class LoopLagMonitor {
  LoopLagMonitor({
    this.interval = const Duration(milliseconds: 10),
    LatencyRecorder? recorder,
  }) : recorder = recorder ?? LatencyRecorder();

  final Duration interval;
  final LatencyRecorder recorder;

  final Stopwatch _clock = Stopwatch();
  Timer? _timer;
  var _due = 0;

  bool get running => _timer != null;

  void start() {
    if (running) return;
    _clock
      ..reset()
      ..start();
    _schedule();
  }

  void _schedule() {
    _due = _clock.elapsedMicroseconds + interval.inMicroseconds;
    _timer = Timer(interval, () {
      recorder.record(_clock.elapsedMicroseconds - _due);
      if (_timer != null) _schedule();
    });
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
