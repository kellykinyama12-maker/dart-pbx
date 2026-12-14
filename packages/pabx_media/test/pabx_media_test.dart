import 'dart:math';
import 'dart:typed_data';

import 'package:media_codecs/media_codecs.dart';
import 'package:pabx_media/pabx_media.dart';
import 'package:test/test.dart';

/// [n] samples of a [hz] sine at [rate], amplitude 8000, starting at
/// sample [offset].
Int16List _sine(int hz, int rate, int n, {int offset = 0}) =>
    Int16List.fromList([
      for (var i = 0; i < n; i++)
        (8000 * sin(2 * pi * hz * (i + offset) / rate)).round(),
    ]);

Uint8List _rtp(int pt, List<int> payload,
    {int seq = 1000, int ts = 160000, bool marker = false}) {
  final p = Uint8List(12 + payload.length)
    ..[0] = 0x80
    ..[1] = (marker ? 0x80 : 0) | pt;
  ByteData.sublistView(p)
    ..setUint16(2, seq)
    ..setUint32(4, ts)
    ..setUint32(8, 0xCAFEBABE);
  p.setRange(12, p.length, payload);
  return p;
}

/// Best normalised cross-correlation of [a] and [b] over lags 0..[maxLag].
double _correlation(List<int> a, List<int> b, {int maxLag = 40}) {
  var best = -1.0;
  for (var lag = 0; lag <= maxLag; lag++) {
    var ab = 0.0, aa = 0.0, bb = 0.0;
    for (var i = 0; i + lag < b.length && i < a.length; i++) {
      ab += a[i] * b[i + lag];
      aa += a[i] * a[i];
      bb += b[i + lag] * b[i + lag];
    }
    if (aa > 0 && bb > 0) best = max(best, ab / sqrt(aa * bb));
  }
  return best;
}

void main() {
  group('RtpTranscoder', () {
    test('PCMU to PCMA keeps the header and the audio', () {
      final t = RtpTranscoder(from: AudioCodec.pcmu, to: AudioCodec.pcma);
      final pcm = _sine(1000, 8000, 160);
      final ulaw = G711Encoder(law: G711Law.uLaw).encode(pcm);

      final out = t.translate(_rtp(0, ulaw, marker: true))!;

      expect(out[1], 0x80 | 8, reason: 'marker kept, PT 8');
      expect(out.sublist(2, 12), _rtp(0, ulaw).sublist(2, 12),
          reason: 'seq, timestamp, SSRC kept');
      final back = G711Decoder(law: G711Law.aLaw).decode(out.sublist(12));
      var err = 0.0, sig = 0.0;
      for (var i = 0; i < pcm.length; i++) {
        sig += pcm[i] * pcm[i];
        err += (pcm[i] - back[i]) * (pcm[i] - back[i]);
      }
      expect(10 * log(sig / err) / ln10, greaterThan(30), reason: 'SNR dB');
    });

    test('PCMU to G.722 and back carries the tone', () {
      final up = RtpTranscoder(from: AudioCodec.pcmu, to: AudioCodec.g722);
      final down = RtpTranscoder(from: AudioCodec.g722, to: AudioCodec.pcmu);
      final ulaw = G711Encoder(law: G711Law.uLaw);
      final decode = G711Decoder(law: G711Law.uLaw);
      final sent = <int>[];
      final received = <int>[];

      for (var f = 0; f < 25; f++) {
        final pcm = _sine(700, 8000, 160, offset: f * 160);
        final wide = up.translate(_rtp(0, ulaw.encode(pcm), seq: f))!;
        expect(wide[1] & 0x7F, 9);
        expect(wide.length, 12 + 160, reason: '20 ms of G.722 = 160 bytes');
        final narrow = down.translate(wide)!;
        if (f >= 5) {
          // Let the ADPCM predictors settle first.
          sent.addAll(pcm);
          received.addAll(decode.decode(narrow.sublist(12)));
        }
      }

      expect(_correlation(sent, received), greaterThan(0.95));
    });

    test('maps telephone-event and drops other payload types', () {
      final t = RtpTranscoder(
        from: AudioCodec.pcmu,
        to: AudioCodec.pcma,
        fromTelephoneEvent: 101,
        toTelephoneEvent: 96,
      );
      final dtmf = _rtp(101, [5, 0x8A, 0, 160], marker: true);

      final out = t.translate(dtmf)!;

      expect(out[1], 0x80 | 96);
      expect(out.sublist(12), [5, 0x8A, 0, 160]);
      expect(t.translate(_rtp(13, [0])), isNull, reason: 'comfort noise');
      expect(t.translate(Uint8List(4)), isNull);
      expect(t.dropped, 2);
    });

    test('handles CSRCs, a header extension and padding', () {
      final t = RtpTranscoder(from: AudioCodec.pcma, to: AudioCodec.pcmu);
      final payload = List<int>.filled(8, 0xD5); // A-law silence
      // V=2 P=1 X=1 CC=1, then CSRC, extension (1 word), payload, 4 padding.
      final p = Uint8List.fromList([
        0xB1, 8, 0, 1, 0, 0, 0, 1, 0xCA, 0xFE, 0xBA, 0xBE, //
        1, 2, 3, 4, 0xBE, 0xDE, 0, 1, 9, 9, 9, 9, ...payload, 0, 0, 0, 4,
      ]);

      final out = t.translate(p)!;

      expect(out.length, 24 + 8, reason: 'padding removed');
      expect(out[0], 0x91, reason: 'P cleared, X and CC kept');
      expect(out.sublist(12, 24), p.sublist(12, 24));
      expect(out[1], 0);
    });

    for (final (phone, rate) in [
      (AudioCodec.pcmu, 8000),
      (AudioCodec.g722, 16000)
    ]) {
      test(
          'Opus (dynamic PT 109) to ${phone.name} and back carries the tone; '
          'timestamps scale across a wraparound', () {
        final encode = phone.newEncoder();
        final decode = phone.newDecoder();
        final toOpus = RtpTranscoder(
          from: phone,
          to: AudioCodec.opus,
          toPayloadType: 109,
        );
        final fromOpus = RtpTranscoder(
          from: AudioCodec.opus,
          to: phone,
          fromPayloadType: 109,
        );
        final sent = <int>[];
        final received = <int>[];
        // Phone timestamps (8 kHz clock) start just below 2^32.
        const start = 0xFFFFFFFF - 5 * 160 + 1;
        int? firstOpusTs;
        for (var f = 0; f < 40; f++) {
          final pcm = _sine(700, rate, rate ~/ 50, offset: f * rate ~/ 50);
          final ts = (start + f * 160) & 0xFFFFFFFF;
          final opus = toOpus.translate(
            _rtp(phone.payloadType, encode(pcm), seq: f, ts: ts),
          )!;
          expect(opus[1] & 0x7F, 109);
          final opusTs = ByteData.sublistView(opus).getUint32(4);
          firstOpusTs ??= opusTs;
          expect((opusTs - firstOpusTs) & 0xFFFFFFFF, f * 960,
              reason: '20 ms is 960 ticks at 48 kHz, through the wrap');
          final back = fromOpus.translate(opus)!;
          expect(back[1] & 0x7F, phone.payloadType);
          expect(ByteData.sublistView(back).getUint32(4),
              (firstOpusTs + f * 160) & 0xFFFFFFFF,
              reason: 'back at 160 ticks per 20 ms');
          if (f >= 10) {
            sent.addAll(pcm);
            received.addAll(decode(back.sublist(12)));
          }
        }
        // Opus's look-ahead delays the tone by a few ms.
        expect(
            _correlation(sent, received, maxLag: rate ~/ 50), greaterThan(0.9));
      });
    }

    test('Opus: DTMF durations change clock; odd lengths are dropped', () {
      final t = RtpTranscoder(
        from: AudioCodec.opus,
        to: AudioCodec.pcmu,
        fromPayloadType: 111,
        fromTelephoneEvent: 110,
        toTelephoneEvent: 101,
        fromTelephoneEventRate: 48000,
      );
      // 100 ms of digit 5 at 48 kHz: duration 4800.
      final out = t.translate(_rtp(110, [5, 0x0A, 0x12, 0xC0]))!;
      expect(out[1] & 0x7F, 101);
      expect(ByteData.sublistView(out).getUint16(14), 800,
          reason: '100 ms at 8 kHz');

      final toOpus = RtpTranscoder(from: AudioCodec.pcmu, to: AudioCodec.opus);
      final ulaw = G711Encoder(law: G711Law.uLaw);
      expect(
          toOpus.translate(_rtp(0, ulaw.encode(_sine(500, 8000, 240)))), isNull,
          reason: '30 ms is not an Opus frame');
      expect(toOpus.translate(_rtp(0, ulaw.encode(_sine(500, 8000, 80)))),
          isNotNull,
          reason: '10 ms is');
      expect(toOpus.dropped, 1);
    });

    test('Opus without an rtpmap is not recognised by payload type', () {
      expect(AudioCodec.fromFormat(111, null), isNull);
      expect(AudioCodec.fromFormat(109, 'opus/48000/2'), AudioCodec.opus);
      expect(AudioCodec.fromFormat(0, null), AudioCodec.pcmu);
    });
  });

  test('Resampler: 8 -> 16 -> 8 kHz keeps a tone across frames', () {
    final up = Resampler(8000, 16000);
    final down = Resampler(16000, 8000);
    final sent = <int>[];
    final back = <int>[];
    for (var f = 0; f < 10; f++) {
      final pcm = _sine(1000, 8000, 160, offset: f * 160);
      final wide = up.convert(pcm);
      expect(wide.length, 320);
      sent.addAll(pcm);
      back.addAll(down.convert(wide));
    }

    expect(_correlation(sent, back, maxLag: 8), greaterThan(0.99));
    expect(() => Resampler(8000, 48000), throwsArgumentError);
  });
}
