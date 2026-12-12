@Tags(['interop'])
library;

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_sip_ua/sip/sip_user_agent.dart';
import 'package:flutter_sip_ua/sip/transport_quic_io.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pabx_interop_flutter_sip_ua/pbx_process.dart';
import 'package:pabx_interop_flutter_sip_ua/softphone.dart';

const _domain = 'pbx.test';

/// RTP over QUIC video: two flutter_sip_ua phones over SIP over QUIC make a
/// video call through the PBX's media engine (both `srtp: roq`). Each
/// phone's audio and video share one QUIC connection (flows 0 and 1).
/// No microphone here: video frames are pushed by the test.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(
        const MethodChannel('com.llfbandit.record/messages'),
        (call) async => call.method == 'hasPermission' ? false : null,
      );
  SipQuicTransport.verifyByDefault = false;

  late PbxProcess pbx;
  final phones = <Softphone>[];

  setUpAll(() async {
    pbx = await PbxProcess.start(
      workspace: Directory('../..').absolute.path,
      domain: _domain,
      transports: const {'udp', 'quic'},
      media: 'inprocess',
      configBody: '''
extensions:
  - {number: '100', sipUser: alice, password: pw-alice, srtp: roq}
  - {number: '101', sipUser: bob, password: pw-bob, srtp: roq}
''',
    );
  });

  tearDownAll(() async {
    for (final p in phones) {
      await p.stop();
    }
    await pbx.stop();
  });

  Future<Softphone> registered(String user) async {
    final p = Softphone(user, password: 'pw-$user');
    phones.add(p);
    p.ua.logStream.listen((l) => printOnFailure('[$user] $l'));
    await p.start(domain: _domain, serverUri: pbx.serverUri('quic'));
    expect(await p.registered(), RegistrationState.registered);
    return p;
  }

  Uint8List frame(int seed, int size) =>
      Uint8List.fromList(List.generate(size, (i) => (i * 7 + seed) & 0xff));

  test('video both ways on the RoQ connection, next to audio', () async {
    final alice = await registered('alice');
    final bob = await registered('bob');

    final out = (await alice.ua.makeCall('101', withVideo: true))!;
    final inc = await bob.incoming();
    await bob.ua.answer(inc.id);
    await alice.expectState(out, CallState.active);

    final aliceVideo = alice.ua.videoSessionOf(out.id)!;
    final bobVideo = bob.ua.videoSessionOf(inc.id)!;
    final atBob = <Uint8List>[];
    final atAlice = <Uint8List>[];
    bobVideo.incomingEncoded.listen(atBob.add);
    aliceVideo.incomingEncoded.listen(atAlice.add);

    // Give both RoQ connections time to come up, then send frames large
    // enough to span several RTP packets.
    final sent = [frame(1, 3000), frame(2, 4500), frame(3, 800)];
    final deadline = DateTime.now().add(const Duration(seconds: 15));
    while (atBob.length < sent.length || atAlice.isEmpty) {
      if (DateTime.now().isAfter(deadline)) {
        fail('video: bob got ${atBob.length}, alice ${atAlice.length}');
      }
      if (atBob.length < sent.length) {
        atBob.clear();
        for (final f in sent) {
          aliceVideo.pushEncoded(f);
        }
      }
      if (atAlice.isEmpty) bobVideo.pushEncoded(frame(9, 2000));
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
    expect(atBob.take(sent.length).toList(), sent);
    expect(atAlice.first, frame(9, 2000));

    alice.ua.hangup(out.id);
    await bob.expectState(inc, CallState.ended);
    await Future<void>.delayed(const Duration(milliseconds: 500));
    // RoQ on both sides: one connection each, its media in the log.
    expect(pbx.output.where((l) => l.contains(' media call ')), isNotEmpty);
  });
}
