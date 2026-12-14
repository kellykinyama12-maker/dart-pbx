import 'dart:math';
import 'dart:typed_data';

/// A DTMF digit heard in audio, once it ended.
typedef DetectedDtmf = ({String digit, Duration duration});

/// Hears DTMF tones in audio (in-band, ITU-T Q.23/Q.24): for phones that
/// can't send them as RFC 4733 events or SIP INFO.
///
/// Goertzel filters on the eight DTMF frequencies over ~25.6 ms blocks
/// (205 samples at 8 kHz). A block holds a digit when one low and one
/// high tone carry most of its energy ([minToneShare]), each stands well
/// above the rest of its group, their levels are within the twist limits
/// (high up to 8 dB below the low, or 4 dB above), and it isn't quiet. A
/// digit needs two such blocks in a row (≥ 40 ms) and ends after two
/// blocks without it; it is reported then, once. Speech and music rarely
/// put that much energy in exactly two DTMF frequencies for that long.
final class DtmfDetector {
  DtmfDetector({
    this.sampleRate = 8000,
    this.minToneShare = 0.75,
    this.minRms = 300,
  })  : _n = (205 * sampleRate / 8000).round(),
        _coefficients = [
          for (final f in _frequencies) 2 * cos(2 * pi * f / sampleRate),
        ];

  final int sampleRate;

  /// Share of a block's energy the two tones must carry.
  final double minToneShare;

  /// Quietest RMS (16-bit) a tone may have.
  final double minRms;

  static const _frequencies = [697, 770, 852, 941, 1209, 1336, 1477, 1633];
  static const _digits = [
    ['1', '2', '3', 'A'],
    ['4', '5', '6', 'B'],
    ['7', '8', '9', 'C'],
    ['*', '0', '#', 'D'],
  ];

  final int _n;
  final List<double> _coefficients;
  final List<int> _block = [];

  /// The digit seen in the last block, and how many blocks in a row.
  String? _seen;
  int _seenRun = 0;

  /// The digit being held (confirmed), its length in blocks, and the
  /// blocks since it was last seen.
  String? _held;
  int _heldBlocks = 0;
  int _gap = 0;

  /// Feeds [pcm] (at [sampleRate]); returns digits that ended.
  List<DetectedDtmf> process(Int16List pcm) {
    final out = <DetectedDtmf>[];
    for (final s in pcm) {
      _block.add(s);
      if (_block.length == _n) {
        final d = _step(_classify(_block));
        if (d != null) out.add(d);
        _block.clear();
      }
    }
    return out;
  }

  /// Ends a digit still held (e.g. at the end of the call).
  DetectedDtmf? flush() {
    final held = _held;
    _held = null;
    _seen = null;
    _seenRun = 0;
    return held == null ? null : _done(held, _heldBlocks);
  }

  DetectedDtmf? _step(String? digit) {
    if (digit == _seen) {
      _seenRun++;
    } else {
      _seen = digit;
      _seenRun = 1;
    }
    final held = _held;
    if (held != null) {
      if (digit == held) {
        _heldBlocks += 1 + _gap;
        _gap = 0;
        return null;
      }
      if (++_gap < 2) return null;
      _held = null;
      final done = _done(held, _heldBlocks);
      _gap = 0;
      if (digit != null && _seenRun >= 2) _hold(digit);
      return done;
    }
    if (digit != null && _seenRun >= 2) _hold(digit);
    return null;
  }

  void _hold(String digit) {
    _held = digit;
    _heldBlocks = _seenRun;
    _gap = 0;
  }

  DetectedDtmf _done(String digit, int blocks) => (
        digit: digit,
        duration: Duration(microseconds: blocks * _n * 1000000 ~/ sampleRate),
      );

  String? _classify(List<int> x) {
    var energy = 0.0;
    for (final s in x) {
      energy += s * s;
    }
    if (energy == 0 || sqrt(energy / x.length) < minRms) return null;
    final power = [
      for (final c in _coefficients) _goertzel(x, c),
    ];
    // Share of the block's energy at each frequency (1 for a pure tone).
    final share = [for (final p in power) 2 * p / (x.length * energy)];
    final row = _peak(share, 0);
    final col = _peak(share, 4);
    if (row < 0 || col < 0) return null;
    final rowShare = share[row];
    final colShare = share[col + 4];
    if (rowShare + colShare < minToneShare) return null;
    final twist = colShare / rowShare;
    if (twist < 0.158 || twist > 2.51) return null; // -8 dB .. +4 dB
    return _digits[row][col];
  }

  /// The strongest of the four bins from [from], when it stands 6 dB
  /// above the others; -1 otherwise.
  static int _peak(List<double> share, int from) {
    var best = from;
    for (var i = from + 1; i < from + 4; i++) {
      if (share[i] > share[best]) best = i;
    }
    for (var i = from; i < from + 4; i++) {
      if (i != best && share[i] * 4 > share[best]) return -1;
    }
    return best - from;
  }

  static double _goertzel(List<int> x, double coefficient) {
    var s1 = 0.0, s2 = 0.0;
    for (final v in x) {
      final s = v + coefficient * s1 - s2;
      s2 = s1;
      s1 = s;
    }
    return s1 * s1 + s2 * s2 - coefficient * s1 * s2;
  }
}
