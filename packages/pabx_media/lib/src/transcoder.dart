import 'dart:typed_data';

import 'codec.dart';
import 'resample.dart';

/// Translates one RTP stream from [from] to [to] (RFC 3550 §7.1 RTP
/// translator).
///
/// SSRC, sequence number, timestamp and marker are kept: every supported
/// codec has an 8 kHz RTP clock and the same frame duration, so the
/// sender's RTCP stays valid for the translated stream. Only the payload
/// type and payload change. RFC 4733 telephone-event packets are passed
/// with their payload type mapped ([fromTelephoneEvent] to
/// [toTelephoneEvent]); other payload types (comfort noise, ...) are
/// dropped. Codec state (G.722 ADPCM) persists across packets, so one
/// translator serves exactly one stream direction.
final class RtpTranscoder {
  RtpTranscoder({
    required this.from,
    required this.to,
    this.fromTelephoneEvent,
    this.toTelephoneEvent,
  })  : _decode = from.newDecoder(),
        _encode = to.newEncoder(),
        _resample = Resampler(from.sampleRate, to.sampleRate);

  final AudioCodec from;
  final AudioCodec to;
  final int? fromTelephoneEvent;
  final int? toTelephoneEvent;

  final Int16List Function(Uint8List) _decode;
  final Uint8List Function(Int16List) _encode;
  final Resampler _resample;

  /// Packets dropped as unparsable or of a payload type that can't be
  /// translated.
  int dropped = 0;

  /// The translated packet, or `null` to drop [packet].
  Uint8List? translate(Uint8List packet) {
    if (packet.length < 12 || packet[0] >> 6 != 2) return _drop();
    var headerLength = 12 + 4 * (packet[0] & 0x0F);
    if (packet[0] & 0x10 != 0) {
      if (packet.length < headerLength + 4) return _drop();
      headerLength +=
          4 + 4 * (packet[headerLength + 2] << 8 | packet[headerLength + 3]);
    }
    var end = packet.length;
    if (packet[0] & 0x20 != 0) end -= packet[end - 1];
    if (end < headerLength) return _drop();

    final pt = packet[1] & 0x7F;
    if (pt == fromTelephoneEvent) {
      final te = toTelephoneEvent;
      if (te == null) return _drop();
      return Uint8List.fromList(packet)..[1] = (packet[1] & 0x80) | te;
    }
    if (pt != from.payloadType) return _drop();

    final pcm = _resample.convert(
      _decode(Uint8List.sublistView(packet, headerLength, end)),
    );
    final payload = _encode(pcm);
    final out = Uint8List(headerLength + payload.length)
      ..setRange(0, headerLength, packet)
      ..setRange(headerLength, headerLength + payload.length, payload);
    out[0] &= ~0x20; // padding was stripped
    out[1] = (packet[1] & 0x80) | to.payloadType;
    return out;
  }

  Uint8List? _drop() {
    dropped++;
    return null;
  }
}
