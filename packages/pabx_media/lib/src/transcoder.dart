import 'dart:typed_data';

import 'codec.dart';
import 'resample.dart';

/// Translates one RTP stream from [from] to [to] (RFC 3550 §7.1 RTP
/// translator).
///
/// SSRC, sequence number and marker are kept; only the payload type,
/// payload and (across clock rates, e.g. Opus at 48 kHz and G.711 at 8)
/// the timestamp change. Timestamps are scaled from an anchor, so they
/// stay exact through 32-bit wraparound. RFC 4733 telephone-event
/// packets are passed with their payload type mapped ([fromTelephoneEvent]
/// to [toTelephoneEvent]) and their duration scaled between
/// [fromTelephoneEventRate] and [toTelephoneEventRate]; other payload
/// types (comfort noise, ...) are dropped. Codec state (G.722 ADPCM, Opus)
/// persists across packets, so one translator serves exactly one stream
/// direction.
///
/// [fromPayloadType] and [toPayloadType] are the payload types the two
/// parties' SDP gave the codecs (Opus's is dynamic); they default to
/// [AudioCodec.payloadType].
///
/// The RTCP of the two parties still passes untouched: a sender report's
/// RTP timestamp stays in the sender's clock.
final class RtpTranscoder {
  RtpTranscoder({
    required this.from,
    required this.to,
    int? fromPayloadType,
    int? toPayloadType,
    this.fromTelephoneEvent,
    this.toTelephoneEvent,
    this.fromTelephoneEventRate = 8000,
    this.toTelephoneEventRate = 8000,
  })  : fromPayloadType = fromPayloadType ?? from.payloadType,
        toPayloadType = toPayloadType ?? to.payloadType,
        // Opus codes at the other side's rate: no resampling.
        _decode = from.newDecoder(rate: _pcmRate(from, to)),
        _encode = to.newEncoder(rate: _pcmRate(to, from)),
        _resample = Resampler(_pcmRate(from, to), _pcmRate(to, from));

  final AudioCodec from;
  final AudioCodec to;
  final int fromPayloadType;
  final int toPayloadType;
  final int? fromTelephoneEvent;
  final int? toTelephoneEvent;
  final int fromTelephoneEventRate;
  final int toTelephoneEventRate;

  final Int16List Function(Uint8List) _decode;
  final Uint8List Function(Int16List) _encode;
  final Resampler _resample;

  /// The PCM rate [codec] codes at when paired with [other]: Opus takes
  /// the other's (8 or 16 kHz).
  static int _pcmRate(AudioCodec codec, AudioCodec other) =>
      codec == AudioCodec.opus && other != AudioCodec.opus
          ? other.sampleRate
          : codec.sampleRate;

  /// Packets dropped as unparsable, of a payload type that can't be
  /// translated, or of a duration the target codec can't code.
  int dropped = 0;

  int? _inAnchor;
  int _outAnchor = 0;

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
      if (te == null || end - headerLength < 4) return _drop();
      final out = Uint8List.fromList(packet)..[1] = (packet[1] & 0x80) | te;
      _retime(out);
      if (fromTelephoneEventRate != toTelephoneEventRate) {
        final d = ByteData.sublistView(out, headerLength + 2);
        final scaled =
            d.getUint16(0) * toTelephoneEventRate ~/ fromTelephoneEventRate;
        d.setUint16(0, scaled > 0xFFFF ? 0xFFFF : scaled);
      }
      return out;
    }
    if (pt != fromPayloadType) return _drop();

    final pcm = _resample.convert(
      _decode(Uint8List.sublistView(packet, headerLength, end)),
    );
    final payload = _encode(pcm);
    if (payload.isEmpty) return _drop();
    final out = Uint8List(headerLength + payload.length)
      ..setRange(0, headerLength, packet)
      ..setRange(headerLength, headerLength + payload.length, payload);
    out[0] &= ~0x20; // padding was stripped
    out[1] = (packet[1] & 0x80) | toPayloadType;
    _retime(out);
    return out;
  }

  /// Rescales [packet]'s timestamp from [from]'s clock to [to]'s.
  void _retime(Uint8List packet) {
    if (from.clockRate == to.clockRate) return;
    final d = ByteData.sublistView(packet);
    final ts = d.getUint32(4);
    final anchor = _inAnchor;
    if (anchor == null) {
      _inAnchor = ts;
      _outAnchor = ts;
      return;
    }
    var delta = (ts - anchor) & 0xFFFFFFFF;
    if (delta >= 0x80000000) delta -= 0x100000000;
    final out = (_outAnchor + (delta * to.clockRate / from.clockRate).round()) &
        0xFFFFFFFF;
    d.setUint32(4, out);
    // Keep deltas small: re-anchor well before they could wrap.
    if (delta.abs() > 0x40000000) {
      _inAnchor = ts;
      _outAnchor = out;
    }
  }

  Uint8List? _drop() {
    dropped++;
    return null;
  }
}
