import 'dart:math';
import 'dart:typed_data';

import 'package:media_codecs/media_codecs.dart';
import 'package:pure_dart_webrtc/rtp.dart' show Packet;
import 'package:pure_dart_webrtc/rtp_codecs.dart';

/// A moving test picture whose frames carry their own number, so a
/// receiver can tell which frame it got, in what order, and how true to
/// the original it is after VP8 ([VideoSender], [VideoReceiver]).
///
/// The top row of 16×16 blocks holds the frame number in binary (white
/// 1, black 0, most significant bit first); below it a gradient with a
/// white square that moves 4 pixels a frame.
final class TestPattern {
  TestPattern({this.width = 176, this.height = 144}) {
    if (width % 16 != 0 || height % 16 != 0 || height < 48) {
      throw ArgumentError('width and height: multiples of 16, height >= 48');
    }
  }

  final int width;
  final int height;

  /// Frame numbers wrap at this (one bit per block of the top row).
  int get period => 1 << bits;
  int get bits => min(width ~/ 16, 20);

  /// Frame [n] as tightly packed I420.
  Uint8List frame(int n) {
    final out = Uint8List(I420Frame.sizeFor(width, height));
    final number = n % period;
    final travel = width - 32;
    final sx = (n * 4) % (2 * travel);
    final squareX = sx < travel ? sx : 2 * travel - sx;
    final squareY = 16 + (height - 48) * ((n ~/ 8) % 4) ~/ 3;
    for (var y = 0; y < height; y++) {
      for (var x = 0; x < width; x++) {
        int v;
        if (y < 16) {
          final bit = x ~/ 16;
          v = bit < bits && (number >> (bits - 1 - bit)) & 1 == 1 ? 235 : 16;
        } else if (x >= squareX &&
            x < squareX + 32 &&
            y >= squareY &&
            y < squareY + 32) {
          v = 235;
        } else {
          v = 40 + (x * 120 ~/ width) + (y * 40 ~/ height);
        }
        out[y * width + x] = v;
      }
    }
    final ySize = width * height;
    final cSize = (width ~/ 2) * (height ~/ 2);
    for (var i = 0; i < cSize; i++) {
      out[ySize + i] = 128 + (i % (width ~/ 2)) * 32 ~/ (width ~/ 2);
      out[ySize + cSize + i] = 112;
    }
    return out;
  }

  /// The frame number drawn into decoded [frame] (`null`: not this
  /// pattern, or another size).
  int? numberIn(I420Frame frame) {
    if (frame.width != width || frame.height != height) return null;
    var n = 0;
    for (var bit = 0; bit < bits; bit++) {
      var sum = 0;
      for (var y = 4; y < 12; y++) {
        for (var x = bit * 16 + 4; x < bit * 16 + 12; x++) {
          sum += frame.data[y * width + x];
        }
      }
      final mean = sum / 64;
      if (mean > 90 && mean < 160) return null; // neither white nor black
      n = n << 1 | (mean >= 160 ? 1 : 0);
    }
    return n;
  }

  /// Luma PSNR (dB) of decoded [frame] against pattern frame [n].
  double psnr(I420Frame frame, int n) {
    final want = this.frame(n);
    var se = 0.0;
    final ySize = width * height;
    for (var i = 0; i < ySize; i++) {
      final d = frame.data[i] - want[i];
      se += d * d;
    }
    if (se == 0) return double.infinity;
    return 10 * log(255 * 255 / (se / ySize)) / ln10;
  }
}

/// Sends a [TestPattern] as VP8 over RTP (RFC 7741), encoded with the
/// pure-Dart encoder: [packets] gives frame after frame's packets.
final class VideoSender {
  VideoSender({
    TestPattern? pattern,
    this.payloadType = 96,
    this.fps = 15,
    int bitrate = 300000,
    int keyframeInterval = 30,
    int? ssrc,
  })  : pattern = pattern ?? TestPattern(),
        ssrc = ssrc ?? Random().nextInt(1 << 32) {
    _encoder = Vp8EncoderDart(
      width: this.pattern.width,
      height: this.pattern.height,
      fps: fps,
      bitrate: bitrate,
      keyframeInterval: keyframeInterval,
      speed: 2,
    );
  }

  final TestPattern pattern;
  final int payloadType;
  final int fps;
  final int ssrc;
  late final Vp8EncoderDart _encoder;
  int _frame = 0;
  int _seq = Random().nextInt(1 << 16);
  int _picture = 0;
  bool _keyframeNext = false;

  /// Frames encoded so far.
  int get frames => _frame;

  /// The next frame is a keyframe (as after a PLI or FIR).
  void requestKeyframe() => _keyframeNext = true;

  /// The RTP packets of the next frame (none when the encoder drops it).
  List<Uint8List> packets() {
    final n = _frame++;
    final encoded = _encoder.encode(
      pattern.frame(n),
      forceKeyframe: _keyframeNext,
    );
    _keyframeNext = false;
    final out = packetizeVp8Frame(
      frame: encoded.data,
      ssrc: ssrc,
      timestamp: n * 90000 ~/ fps,
      startSeq: _seq,
      payloadType: payloadType,
      pictureId: _picture,
    );
    _seq = (_seq + out.length) & 0xFFFF;
    _picture = (_picture + 1) & 0x7FFF;
    return [for (final p in out) p.rawData];
  }

  void close() => _encoder.close();
}

/// One frame a [VideoReceiver] decoded.
typedef ReceivedVideoFrame = ({int? number, double psnr, bool keyframe});

/// Receives VP8 over RTP: reassembles frames, decodes them with the
/// pure-Dart decoder and checks each against the [TestPattern]. After a
/// lost packet it waits for the next keyframe, as a phone would after
/// sending a PLI.
final class VideoReceiver {
  VideoReceiver({TestPattern? pattern, this.payloadType})
      : pattern = pattern ?? TestPattern();

  final TestPattern pattern;

  /// Only RTP of this payload type is taken (`null`: any).
  final int? payloadType;

  final Vp8Depacketizer _depacketizer = Vp8Depacketizer();
  final Vp8DecoderDart _decoder = Vp8DecoderDart();
  final List<ReceivedVideoFrame> frames = [];
  int? _lastSeq;
  bool _waitingForKeyframe = true;

  /// Packets taken, and frames skipped (broken, or before a keyframe).
  int packets = 0;
  int skipped = 0;

  /// Whether it needs a keyframe (none yet, or a loss since).
  bool get waitingForKeyframe => _waitingForKeyframe;

  void push(Uint8List rtp) {
    final Packet packet;
    try {
      packet = Packet.unmarshal(rtp);
    } on Object {
      return;
    }
    if (payloadType != null && packet.header.payloadType != payloadType) {
      return;
    }
    packets++;
    final seq = packet.header.sequenceNumber;
    if (_lastSeq case final last? when (seq - last) & 0xFFFF != 1) {
      _waitingForKeyframe = true;
    }
    _lastSeq = seq;
    final data = _depacketizer.push(packet);
    if (data == null) return;
    final key = data.isNotEmpty && data[0] & 1 == 0;
    if (_waitingForKeyframe && !key) {
      skipped++;
      return;
    }
    _waitingForKeyframe = false;
    final I420Frame? frame;
    try {
      frame = _decoder.decode(data);
    } on FormatException {
      skipped++;
      _waitingForKeyframe = true;
      return;
    }
    if (frame == null) return;
    final number = pattern.numberIn(frame);
    frames.add((
      number: number,
      psnr: number == null ? 0 : pattern.psnr(frame, number),
      keyframe: key,
    ));
  }

  /// Frame numbers decoded, in order.
  List<int?> get numbers => [for (final f in frames) f.number];

  /// The worst luma PSNR of the decoded frames (dB).
  double get minPsnr => frames.isEmpty
      ? 0
      : frames.map((f) => f.psnr).reduce((a, b) => a < b ? a : b);

  /// Decoded frames show the pattern, in order, moving: at least
  /// [minFrames] of them, each at least [minPsnr] dB.
  bool sawMovingPictures({int minFrames = 10, double minPsnr = 25}) {
    final n = numbers;
    if (n.length < minFrames || n.any((x) => x == null)) return false;
    for (var i = 1; i < n.length; i++) {
      if ((n[i]! - n[i - 1]!) % pattern.period <= 0) return false;
    }
    return this.minPsnr >= minPsnr;
  }

  void close() => _decoder.close();
}
