import 'dart:typed_data';

import 'package:media_codecs/media_codecs.dart';

/// Audio codecs the PBX can translate between.
///
/// G.711 and G.722 have static RTP payload types and an 8 kHz RTP clock
/// (G.722's clock is 8000 though it samples at 16 kHz, RFC 3551). Opus
/// (RFC 7587) has a dynamic payload type ([payloadType] is only the
/// default the PBX offers; each party's SDP decides) and a 48 kHz clock;
/// it codes at whatever rate it's paired with (8, 16 or 48 kHz), so a
/// translation to or from Opus needs no resampling.
enum AudioCodec {
  pcmu(0, 'PCMU', 8000),
  pcma(8, 'PCMA', 8000),
  g722(9, 'G722', 16000),
  opus(111, 'OPUS', 48000);

  const AudioCodec(this.payloadType, this.encodingName, this.sampleRate);

  /// Static RTP payload type; for Opus, the dynamic one offered by
  /// default.
  final int payloadType;

  /// `a=rtpmap` encoding name.
  final String encodingName;

  /// PCM sample rate the codec works at (Opus: its full band).
  final int sampleRate;

  /// RTP clock rate in SDP and timestamps.
  int get clockRate => this == opus ? 48000 : 8000;

  /// The payload type is assigned in SDP, not fixed.
  bool get isDynamic => payloadType >= 96;

  /// `a=rtpmap:` value, e.g. `PCMU/8000`, `opus/48000/2`.
  String get rtpmap =>
      this == opus ? 'opus/48000/2' : '$encodingName/$clockRate';

  /// `a=fmtp:` parameters the PBX offers with it, if any.
  String? get fmtp => this == opus ? 'minptime=10;useinbandfec=1' : null;

  /// The codec an SDP format describes: by `a=rtpmap` name when present,
  /// else by static payload type.
  static AudioCodec? fromFormat(int payloadType, String? rtpmap) {
    if (rtpmap != null) {
      final name = rtpmap.split('/').first.toUpperCase();
      for (final c in values) {
        if (c.encodingName == name) return c;
      }
      return null;
    }
    for (final c in values) {
      if (!c.isDynamic && c.payloadType == payloadType) return c;
    }
    return null;
  }

  static AudioCodec? byName(String name) {
    for (final c in values) {
      if (c.name == name) return c;
    }
    return null;
  }

  /// A fresh, stateful decoder: payload bytes to PCM at [sampleRate], or
  /// for Opus at [rate] (8000, 16000 or 48000).
  Int16List Function(Uint8List) newDecoder({int? rate}) => switch (this) {
        pcmu => G711Decoder(law: G711Law.uLaw).decode,
        pcma => G711Decoder(law: G711Law.aLaw).decode,
        g722 => G722DecoderDart().decode,
        opus => OpusDecoder(sampleRate: rate ?? sampleRate).decode,
      };

  /// A fresh, stateful encoder: PCM at [sampleRate] (Opus: at [rate]) to
  /// payload bytes. Opus takes 2.5, 5, 10, 20, 40 or 60 ms of PCM; other
  /// lengths give an empty payload (the packet is dropped).
  Uint8List Function(Int16List) newEncoder({int? rate}) {
    switch (this) {
      case pcmu:
        return G711Encoder(law: G711Law.uLaw).encode;
      case pcma:
        return G711Encoder(law: G711Law.aLaw).encode;
      case g722:
        return G722EncoderDart().encode;
      case opus:
        final r = rate ?? sampleRate;
        // A telephony source: modest bit rates, in-band FEC for the
        // browser's side of a lossy path, moderate complexity for CPU.
        final enc = OpusEncoder(
          sampleRate: r,
          bitrate: r == 8000 ? 24000 : 32000,
        )
          ..complexity = 5
          ..inbandFec = true
          ..packetLossPercent = 5;
        return (pcm) => _opusFrame(pcm.length, r)
            ? enc.encode(pcm, pcm.length)
            : Uint8List(0);
    }
  }

  /// [samples] at [rate] is a duration Opus codes in one frame.
  static bool _opusFrame(int samples, int rate) {
    // In units of 2.5 ms: 1, 2, 4, 8, 16 or 24.
    final units = samples * 400;
    if (units % rate != 0) return false;
    return const {1, 2, 4, 8, 16, 24}.contains(units ~/ rate);
  }
}
