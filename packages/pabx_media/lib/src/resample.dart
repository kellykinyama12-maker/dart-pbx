import 'dart:typed_data';

/// Converts 16-bit PCM between 8 and 16 kHz, keeping filter state across
/// frames so 20 ms chunks join without clicks.
///
/// Up: linear interpolation. Down: a 7-tap half-band low-pass
/// `[-1, 0, 9, 16, 9, 0, -1] / 32`, then every second sample. Adequate
/// for telephony (G.711 <-> G.722). Opus needs none: it codes at the rate
/// of the codec it's translated to.
final class Resampler {
  Resampler(this.fromRate, this.toRate) {
    if (!{8000, 16000}.contains(fromRate) || !{8000, 16000}.contains(toRate)) {
      throw ArgumentError('unsupported resampling $fromRate -> $toRate Hz');
    }
  }

  final int fromRate;
  final int toRate;

  int _prev = 0;

  /// The last 7 input samples, oldest first.
  final List<int> _w = List<int>.filled(7, 0);

  Int16List convert(Int16List input) {
    if (fromRate == toRate) return input;
    return toRate > fromRate ? _up(input) : _down(input);
  }

  Int16List _up(Int16List x) {
    final out = Int16List(x.length * 2);
    var prev = _prev;
    for (var i = 0; i < x.length; i++) {
      out[2 * i] = (prev + x[i]) >> 1;
      out[2 * i + 1] = x[i];
      prev = x[i];
    }
    _prev = prev;
    return out;
  }

  Int16List _down(Int16List x) {
    final out = Int16List(x.length ~/ 2);
    final w = _w;
    for (var i = 0; i < x.length; i++) {
      for (var k = 0; k < 6; k++) {
        w[k] = w[k + 1];
      }
      w[6] = x[i];
      // The filter delays by 3 samples; on even i its centre is an
      // original (odd) input sample, not an interpolated one.
      if (i.isEven) {
        final v = (-w[0] + 9 * w[2] + 16 * w[3] + 9 * w[4] - w[6]) >> 5;
        out[i >> 1] = v.clamp(-32768, 32767);
      }
    }
    return out;
  }
}
