@Tags(['interop'])
library;

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_sip_ua/sip/sip_user_agent.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pabx_interop_flutter_sip_ua/pbx_process.dart';
import 'package:pabx_interop_flutter_sip_ua/softphone.dart';

const _domain = 'pbx.test';

/// P5.5 with real flutter_sip_ua phones: bob (101) takes alice's (100)
/// call and transfers her to carol (102), blind (REFER) and attended
/// (REFER with Replaces).
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(
        const MethodChannel('com.llfbandit.record/messages'),
        (call) async => call.method == 'hasPermission' ? false : null,
      );

  final direct = (Platform.environment['PBX_MEDIA'] ?? 'direct') == 'direct';
  late PbxProcess pbx;
  final phones = <Softphone>[];
  late int since;

  setUpAll(() async {
    pbx = await PbxProcess.start(
      workspace: Directory('../..').absolute.path,
      domain: _domain,
      configBody: '''
extensions:
  - {number: '100', sipUser: alice, password: pw-alice}
  - {number: '101', sipUser: bob, password: pw-bob}
  - {number: '102', sipUser: carol, password: pw-carol}
  - {number: '103', sipUser: dave, password: pw-dave}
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

  Future<Softphone> registered(String user) async {
    final p = Softphone(user, password: 'pw-$user');
    phones.add(p);
    p.ua.logStream.listen((l) => printOnFailure('[$user] $l'));
    await p.start(domain: _domain, pbxPort: pbx.port);
    expect(await p.registered(), RegistrationState.registered);
    return p;
  }

  /// [from] calls [to] on [number]; returns both ends, active.
  Future<(SipCall, SipCall)> connect(
    Softphone from,
    Softphone to,
    String number,
  ) async {
    final out = await from.call(number);
    final inc = await to.incoming();
    await to.ua.answer(inc.id);
    await from.expectState(out, CallState.active);
    await to.expectState(inc, CallState.active);
    return (out, inc);
  }

  Future<void> transferStatus(Softphone p, SipCall call, int status) =>
      p.waitFor(
        () => (p.calls[call.id] ?? call).transferStatus == status,
        timeout: const Duration(seconds: 10),
        what: '${p.username} transfer status $status',
      );

  /// alice's call now reaches carol: hanging up ends carol's side.
  Future<void> aliceTalksToCarol(
    Softphone alice,
    SipCall aliceCall,
    Softphone carol,
    SipCall carolCall,
  ) async {
    await alice.expectState(aliceCall, CallState.active);
    if (direct) {
      expect(
        alice.log.join('\n'),
        contains('media: peer moved'),
        reason: "alice's RTP follows the re-INVITE to carol",
      );
    }
    alice.ua.hangup(aliceCall.id);
    await carol.expectState(carolCall, CallState.ended);
  }

  test('blind: bob sends alice to carol, who sees alice calling', () async {
    final alice = await registered('alice');
    final bob = await registered('bob');
    final carol = await registered('carol');
    final (aliceCall, bobCall) = await connect(alice, bob, '101');

    bob.ua.transfer(bobCall.id, '102');
    final atCarol = await carol.incoming();
    expect(atCarol.remoteParty, 'sip:100@$_domain');
    await carol.ua.answer(atCarol.id);

    await transferStatus(bob, bobCall, 200);
    await bob.expectState(bobCall, CallState.ended);
    await pbx.waitForEvent('transferred: callee now 102', since: since);
    await aliceTalksToCarol(alice, aliceCall, carol, atCarol);
    await pbx.waitForEvent('ended: answered', since: since);
  });

  test('blind: an unreachable target fails, the call goes on', () async {
    final alice = await registered('alice');
    final bob = await registered('bob');
    final (aliceCall, bobCall) = await connect(alice, bob, '101');

    bob.ua.transfer(bobCall.id, '103');

    await transferStatus(bob, bobCall, 480);
    expect(bob.calls[bobCall.id]!.state, CallState.active);
    alice.ua.hangup(aliceCall.id);
    await bob.expectState(bobCall, CallState.ended);
  });

  test('attended: bob consults carol, then joins alice to her', () async {
    final alice = await registered('alice');
    final bob = await registered('bob');
    final carol = await registered('carol');
    final (aliceCall, bobCall) = await connect(alice, bob, '101');
    bob.ua.setHold(bobCall.id, true);
    final (consult, atCarol) = await connect(bob, carol, '102');

    bob.ua.attendedTransfer(bobCall.id, consult.id);

    await bob.expectState(bobCall, CallState.ended);
    await bob.expectState(consult, CallState.ended);
    expect(bob.calls[bobCall.id]!.transferStatus, 200);
    await pbx.waitForEvent('transferred: callee now 102 (joined', since: since);
    expect(carol.calls[atCarol.id]!.state, CallState.active);
    await aliceTalksToCarol(alice, aliceCall, carol, atCarol);
  }, skip: needsSharedCallState);
}
