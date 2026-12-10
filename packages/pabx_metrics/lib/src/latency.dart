/// Percentiles of a set of latencies, in microseconds.
final class LatencySnapshot {
  const LatencySnapshot({
    required this.count,
    required this.p50,
    required this.p90,
    required this.p99,
    required this.max,
  });

  static const empty =
      LatencySnapshot(count: 0, p50: 0, p90: 0, p99: 0, max: 0);

  final int count;
  final int p50;
  final int p90;
  final int p99;
  final int max;

  static String _ms(int micros) => (micros / 1000).toStringAsFixed(1);

  /// `p50 0.2 p90 0.6 p99 1.9 max 7.4 ms (n 6000)`.
  @override
  String toString() => 'p50 ${_ms(p50)} p90 ${_ms(p90)} p99 ${_ms(p99)} '
      'max ${_ms(max)} ms (n $count)';
}

/// Collects latency samples (µs) and reports percentiles.
///
/// Keeps at most [capacity] samples per window; beyond that every other
/// sample is dropped, so percentiles stay representative while memory
/// stays bounded. [max] is exact regardless.
final class LatencyRecorder {
  LatencyRecorder({this.capacity = 100000}) {
    if (capacity < 1) throw ArgumentError.value(capacity, 'capacity');
  }

  final int capacity;
  final List<int> _samples = [];
  var _max = 0;
  var _count = 0;
  var _stride = 1;

  int get count => _count;

  void record(int micros) {
    final v = micros < 0 ? 0 : micros;
    if (v > _max) _max = v;
    _count++;
    if (_count % _stride != 0) return;
    if (_samples.length >= capacity) {
      // Halve the sample set and the sampling rate.
      for (var i = 0; i < _samples.length ~/ 2; i++) {
        _samples[i] = _samples[2 * i];
      }
      _samples.length ~/= 2;
      _stride *= 2;
    }
    _samples.add(v);
  }

  /// Percentiles of the samples so far; [reset] starts a new window.
  LatencySnapshot snapshot({bool reset = false}) {
    final snap = _samples.isEmpty
        ? LatencySnapshot.empty
        : () {
            final sorted = [..._samples]..sort();
            int at(double p) => sorted[
                ((p * sorted.length).ceil() - 1).clamp(0, sorted.length - 1)];
            return LatencySnapshot(
              count: _count,
              p50: at(0.5),
              p90: at(0.9),
              p99: at(0.99),
              max: _max,
            );
          }();
    if (reset) {
      _samples.clear();
      _max = 0;
      _count = 0;
      _stride = 1;
    }
    return snap;
  }
}
