import 'package:media_codecs/media_codecs.dart';
import 'package:pabx_testkit/pabx_testkit.dart';
import 'package:test/test.dart';

void main() {
  test('the pattern carries its frame number and moves', () {
    final p = TestPattern();
    for (final n in [0, 1, 37, p.period - 1]) {
      final f = I420Frame(width: p.width, height: p.height, data: p.frame(n));
      expect(p.numberIn(f), n);
      expect(p.psnr(f, n), double.infinity);
    }
    expect(p.frame(1), isNot(p.frame(2)));
  });

  test('VP8 frames sent are decoded in order, close to the original', () {
    final sender = VideoSender(keyframeInterval: 10);
    final receiver = VideoReceiver(payloadType: 96);
    addTearDown(sender.close);
    addTearDown(receiver.close);
    for (var i = 0; i < 30; i++) {
      sender.packets().forEach(receiver.push);
    }
    expect(receiver.numbers, [for (var i = 0; i < 30; i++) i]);
    expect(receiver.minPsnr, greaterThan(30));
    expect(receiver.sawMovingPictures(minFrames: 30), isTrue);
    expect(receiver.frames.where((f) => f.keyframe), hasLength(3));
  });

  test('after a lost packet it waits for the next keyframe', () {
    final sender = VideoSender(keyframeInterval: 10);
    final receiver = VideoReceiver();
    addTearDown(sender.close);
    addTearDown(receiver.close);
    for (var i = 0; i < 25; i++) {
      final packets = sender.packets();
      if (i == 4) packets.removeAt(0);
      packets.forEach(receiver.push);
    }
    expect(receiver.numbers, [0, 1, 2, 3, for (var i = 10; i < 25; i++) i]);
    expect(receiver.sawMovingPictures(), isTrue);

    expect(VideoReceiver().sawMovingPictures(minFrames: 1), isFalse);
  });
}
