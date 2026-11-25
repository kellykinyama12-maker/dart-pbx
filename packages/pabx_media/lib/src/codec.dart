import 'dart:typed_data';

import 'package:media_codecs/media_codecs.dart';

/// Audio codecs the PBX can translate between. All use an 8 kHz RTP
/// clock and static payload types (RFC 3551; G.722's RTP clock is 8000
/// even though it samples at 16 kHz).
enum AudioCodec {
  pcmu(0, 'PCMU', 8000),
  pcma(8, 'PCMA', 8000),
  g722(9, 'G722', 16000);

  const AudioCodec(this.payloadType, this.encodingName, this.sampleRate);

  /// Static RTP payload type.
  final int payloadType;

  /// `a=rtpmap` encoding name.
  final String encodingName;

  /// PCM sample rate the codec works at.
  final int sampleRate;

  /// RTP clock rate in SDP and timestamps.
  int get clockRate => 8000;

  /// `a=rtpmap:` value, e.g. `PCMU/8000`.
  String get rtpmap => '$encodingName/$clockRate';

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
      if (c.payloadType == payloadType) return c;
    }
    return null;
  }

  static AudioCodec? byName(String name) {
    for (final c in values) {
      if (c.name == name) return c;
    }
    return null;
  }

  /// A fresh, stateful decoder: payload bytes to PCM at [sampleRate].
  Int16List Function(Uint8List) newDecoder() => switch (this) {
        pcmu => G711Decoder(law: G711Law.uLaw).decode,
        pcma => G711Decoder(law: G711Law.aLaw).decode,
        g722 => G722DecoderDart().decode,
      };

  /// A fresh, stateful encoder: PCM at [sampleRate] to payload bytes.
  Uint8List Function(Int16List) newEncoder() => switch (this) {
        pcmu => G711Encoder(law: G711Law.uLaw).encode,
        pcma => G711Encoder(law: G711Law.aLaw).encode,
        g722 => G722EncoderDart().encode,
      };
}
