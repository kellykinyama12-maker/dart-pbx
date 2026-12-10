@Tags(['interop'])
library;

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_sip_ua/sip/sip_user_agent.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pabx_interop_flutter_sip_ua/pbx_process.dart';
import 'package:pabx_interop_flutter_sip_ua/softphone.dart';

const _domain = 'pbx.test';

/// P5.4 and P5.6 with real flutter_sip_ua phones: withheld caller ID,
/// group and directed pickup, park, retrieve and park ring-back.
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
      configBody: '''
dialplan:
  features: {parkSlots: '701-702', parkTimeoutSeconds: 5}
extensions:
  - {number: '100', sipUser: alice, password: pw-alice}
  - {number: '101', sipUser: bob, password: pw-bob, pickupGroup: sales}
  - {number: '102', sipUser: carol, password: pw-carol, pickupGroup: sales}
  - {number: '103', sipUser: dave, password: pw-dave, privacy: true}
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

  group('caller ID', () {
    test('*67 and an extension\'s privacy hide the caller', () async {
      final alice = await registered('alice');
      final bob = await registered('bob');
      final dave = await registered('dave');

      final withheld = await alice.call('*67101');
      final first = await bob.incoming();
      expect(first.remoteParty, 'sip:anonymous@anonymous.invalid');
      bob.ua.hangup(first.id);
      await alice.expectState(withheld, CallState.ended);

      final private = await dave.call('101');
      final second = await bob.incoming();
      expect(second.remoteParty, 'sip:anonymous@anonymous.invalid');
      bob.ua.hangup(second.id);
      await dave.expectState(private, CallState.ended);

      final open = await alice.call('101');
      final third = await bob.incoming();
      expect(third.remoteParty, 'sip:100@$_domain');
      alice.ua.hangup(open.id);
      await alice.expectState(open, CallState.ended);
    });
  });

  group('pickup', () {
    test('carol picks up the call ringing at bob (*8)', () async {
      final alice = await registered('alice');
      final bob = await registered('bob');
      final carol = await registered('carol');
      final out = await alice.call('101');
      final atBob = await bob.incoming();

      final pickup = await carol.call('*8');
      await carol.expectState(pickup, CallState.active);
      await alice.expectState(out, CallState.active);
      await bob.expectState(atBob, CallState.ended);
      await pbx.waitForEvent('picked up by 102', since: since);

      alice.ua.hangup(out.id);
      await carol.expectState(pickup, CallState.ended);
      await pbx.waitForEvent('ended: answered', since: since);
    }, skip: needsSharedCallState);

    test('directed pickup (**101), and nothing to pick up', () async {
      final alice = await registered('alice');
      final bob = await registered('bob');
      final dave = await registered('dave');

      final nothing = await dave.call('**101');
      await dave.expectState(nothing, CallState.ended);

      final out = await alice.call('101');
      final atBob = await bob.incoming();
      final pickup = await dave.call('**101');
      await dave.expectState(pickup, CallState.active);
      await alice.expectState(out, CallState.active);
      await bob.expectState(atBob, CallState.ended);
      dave.ua.hangup(pickup.id);
      await alice.expectState(out, CallState.ended);
    }, skip: needsSharedCallState);
  });

  group('park', () {
    test('bob parks alice in 701, carol retrieves her', () async {
      final alice = await registered('alice');
      final bob = await registered('bob');
      final carol = await registered('carol');
      final (out, atBob) = await connect(alice, bob, '101');

      bob.ua.transfer(atBob.id, '701');
      await bob.expectState(atBob, CallState.ended);
      await pbx.waitForEvent('parked in 701 by 101', since: since);
      expect(alice.calls[out.id]!.state, CallState.active);

      final retrieve = await carol.call('701');
      await carol.expectState(retrieve, CallState.active);
      await pbx.waitForEvent('transferred: callee now 102', since: since);
      alice.ua.hangup(out.id);
      await carol.expectState(retrieve, CallState.ended);
      await pbx.waitForEvent('ended: answered', since: since);
    }, skip: needsSharedCallState);

    test('an unretrieved call rings back whoever parked it', () async {
      final alice = await registered('alice');
      final bob = await registered('bob');
      final (out, atBob) = await connect(alice, bob, '101');

      bob.ua.transfer(atBob.id, '702');
      await bob.expectState(atBob, CallState.ended);
      await pbx.waitForEvent('parked in 702', since: since);

      final back = await bob.incoming(timeout: const Duration(seconds: 15));
      expect(back.remoteParty, 'sip:100@$_domain', reason: 'alice waits');
      await bob.ua.answer(back.id);
      await pbx.waitForEvent('transferred: callee now 101', since: since);
      bob.ua.hangup(back.id);
      await alice.expectState(out, CallState.ended);
    });
  });
}
