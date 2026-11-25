import 'dart:math';

import 'package:flutter_sip_ua/sip/audio/audio_sink.dart';

/// [AudioSink] that measures what the UA decodes before passing it on.
///
/// Wrap the real `PcmAudioSink` to hear the call and measure it at the
/// same time. [frames] grows by one per 20 ms G.711 packet played.
final class ProbeSink implements AudioSink {
  ProbeSink([this.inner = const NullAudioSink()]);

  final AudioSink inner;

  int frames = 0;
  int samples = 0;
  int peak = 0;
  double _sumSquares = 0;

  /// Root-mean-square level of everything played, in dBFS (−∞ for
  /// digital silence).
  double get rmsDbfs {
    if (samples == 0) return double.negativeInfinity;
    final rms = sqrt(_sumSquares / samples);
    return rms == 0 ? double.negativeInfinity : 20 * log(rms / 32768) / ln10;
  }

  @override
  void play(PcmFrame frame) {
    frames++;
    for (final s in frame.pcm) {
      samples++;
      _sumSquares += s * s;
      final a = s.abs();
      if (a > peak) peak = a;
    }
    inner.play(frame);
  }

  @override
  Future<void> close() => inner.close();

  @override
  String toString() =>
      '$frames frames (${(frames * 0.02).toStringAsFixed(1)} s), '
      'RMS ${rmsDbfs.toStringAsFixed(1)} dBFS, peak $peak';
}
