@Tags(['interop'])
library;

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_sip_ua/sip/sip_user_agent.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pabx_interop_flutter_sip_ua/pbx_process.dart';
import 'package:pabx_interop_flutter_sip_ua/softphone.dart';

const _domain = 'pbx.test';

/// SDES-SRTP negotiation between flutter_sip_ua phones through the PBX
/// (media: direct, so the PBX passes `a=crypto` through untouched). Both
/// phones use TLS, as SDES keys must not cross the network in clear.
/// Media is not started here (no microphone); the Windows audio probe
/// covers encrypted audio.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(
        const MethodChannel('com.llfbandit.record/messages'),
        (call) async => call.method == 'hasPermission' ? false : null,
      );

  late PbxProcess pbx;
  final phones = <Softphone>[];
  late int since;

  setUpAll(() async {
    pbx = await PbxProcess.start(
      workspace: Directory('../..').absolute.path,
      domain: _domain,
      transports: const {'udp', 'tls'},
      configBody: '''
extensions:
  - {number: '100', sipUser: alice, password: pw-alice}
  - {number: '101', sipUser: bob, password: pw-bob}
  - {number: '102', sipUser: carol, password: pw-carol, srtp: required}
''',
    );
  });

  tearDownAll(() => pbx.stop());

  setUp(() => since = pbx.mark());

  tearDown(() async {
    printOnFailure('--- pabx_server ---\n${pbx.output.skip(since).join('\n')}');
    try {
      // A call left ringing would leak into the next test.
      await pbx.expectNoOpenCalls(since: since);
    } finally {
      for (final p in phones) {
        await p.stop();
      }
      phones.clear();
      await Future<void>.delayed(const Duration(milliseconds: 300));
    }
  });

  Future<Softphone> registered(String user, SrtpMode srtp) async {
    final p = Softphone(user, password: 'pw-$user');
    phones.add(p);
    p.ua.logStream.listen((l) => printOnFailure('[$user/${srtp.name}] $l'));
    await p.start(domain: _domain, serverUri: pbx.serverUri('tls'), srtp: srtp);
    expect(await p.registered(), RegistrationState.registered);
    return p;
  }

  Future<(Softphone, SipCall, Softphone, SipCall)> answered(
    SrtpMode aliceMode,
    SrtpMode bobMode,
  ) async {
    final alice = await registered('alice', aliceMode);
    final bob = await registered('bob', bobMode);
    final out = await alice.call('101');
    final inc = await bob.incoming();
    await bob.ua.answer(inc.id);
    await alice.expectState(out, CallState.active);
    await bob.expectState(inc, CallState.active);
    return (alice, out, bob, inc);
  }

  for (final (aliceMode, bobMode) in [
    (SrtpMode.optional, SrtpMode.optional),
    (SrtpMode.required, SrtpMode.required),
    (SrtpMode.required, SrtpMode.optional),
    (SrtpMode.optional, SrtpMode.required),
  ]) {
    test('${aliceMode.name} calls ${bobMode.name}: SRTP both ways', () async {
      final (alice, out, bob, inc) = await answered(aliceMode, bobMode);

      expect(alice.calls[out.id]!.secure, isTrue);
      expect(bob.calls[inc.id]!.secure, isTrue);
      expect(alice.log, contains('srtp: AES_CM_128_HMAC_SHA1_80'));
      expect(bob.log, contains('srtp: AES_CM_128_HMAC_SHA1_80'));

      alice.ua.hangup(out.id);
      await bob.expectState(inc, CallState.ended);
      await pbx.waitForEvent('ended: answered', since: since);
    });
  }

  test('optional calls off: plain RTP', () async {
    final (alice, out, bob, inc) = await answered(
      SrtpMode.optional,
      SrtpMode.off,
    );

    expect(alice.calls[out.id]!.secure, isFalse);
    expect(bob.calls[inc.id]!.secure, isFalse);
    alice.ua.hangup(out.id);
    await bob.expectState(inc, CallState.ended);
  });

  for (final (aliceMode, bobMode) in [
    (SrtpMode.required, SrtpMode.off),
    (SrtpMode.off, SrtpMode.required),
  ]) {
    test('${aliceMode.name} calls ${bobMode.name}: 488', () async {
      final alice = await registered('alice', aliceMode);
      final bob = await registered('bob', bobMode);

      final out = await alice.call('101');

      await alice.expectState(out, CallState.ended);
      await pbx.waitForEvent('(488)', since: since);
      expect(bob.calls, isEmpty, reason: 'bob never rang');
      expect(bob.log.where((l) => l.startsWith('srtp: 488')), hasLength(1));
    });
  }

  test('the PBX enforces an extension SRTP policy', () async {
    // carol's phone would take a plain call; her extension says no.
    final alice = await registered('alice', SrtpMode.off);
    final carol = await registered('carol', SrtpMode.off);

    final out = await alice.call('102');

    await alice.expectState(out, CallState.ended);
    await pbx.waitForEvent('ended: rejected (488)', since: since);
    expect(carol.calls, isEmpty, reason: 'carol never rang');
  });

  test('hold and resume keep SRTP', () async {
    final (alice, out, bob, inc) = await answered(
      SrtpMode.required,
      SrtpMode.required,
    );

    for (final hold in [true, false]) {
      final mark = bob.log.length;
      expect(alice.ua.setHold(out.id, hold), hold);
      await bob.waitFor(
        () => bob.calls[inc.id]!.held == hold,
        timeout: const Duration(seconds: 5),
        what: 'bob to see hold=$hold',
      );
      expect(
        bob.log.skip(mark).where((l) => l.startsWith('srtp:')),
        isEmpty,
        reason: 'same keys, no re-key or fallback',
      );
    }
    expect(alice.calls[out.id]!.secure, isTrue);
    expect(bob.calls[inc.id]!.secure, isTrue);

    bob.ua.hangup(inc.id);
    await alice.expectState(out, CallState.ended);
  });
}
