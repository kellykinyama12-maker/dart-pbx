@Tags(['interop'])
library;

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_sip_ua/sip/sip_user_agent.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pabx_interop_flutter_sip_ua/pbx_process.dart';
import 'package:pabx_interop_flutter_sip_ua/softphone.dart';

const _domain = 'pbx.test';

/// P5.1 with real flutter_sip_ua phones: call forwarding (always, no
/// answer, unreachable), DND to a busy target, and call waiting off.
/// Carol (102) is every forward target.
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
extensions:
  - {number: '100', sipUser: alice, password: pw-alice}
  - {number: '101', sipUser: bob, password: pw-bob}
  - {number: '102', sipUser: carol, password: pw-carol}
  - {number: '201', sipUser: dave, password: pw-dave, forward: {always: '102'}}
  - {number: '202', sipUser: erin, password: pw-erin, forward: {noAnswer: '102', noAnswerSeconds: 3}}
  - {number: '203', sipUser: frank, password: pw-frank, dnd: true, forward: {busy: '102'}}
  - {number: '204', sipUser: gina, password: pw-gina, callWaiting: false}
  - {number: '205', sipUser: hank, password: pw-hank, forward: {unreachable: '102'}}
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

  /// [caller] dials [number]; carol must ring and answer it.
  Future<void> reachesCarol(Softphone caller, String number) async {
    final carol = phones.firstWhere((p) => p.username == 'carol');
    final out = await caller.call(number);
    final inc = await carol.incoming(timeout: const Duration(seconds: 15));
    expect(inc.remoteParty, 'sip:100@$_domain', reason: 'original caller');
    await carol.ua.answer(inc.id);
    await caller.expectState(out, CallState.active);
    await pbx.waitForEvent('answered by 102', since: since);
    caller.ua.hangup(out.id);
    await carol.expectState(inc, CallState.ended);
  }

  test('always: 201 forwards to carol without ringing dave', () async {
    final alice = await registered('alice');
    await registered('carol');
    final dave = await registered('dave');

    await reachesCarol(alice, '201');
    expect(dave.calls, isEmpty);
  });

  test('no answer: 202 rings erin for 3 s, then carol', () async {
    final alice = await registered('alice');
    await registered('carol');
    final erin = await registered('erin');
    final out = await alice.call('202');
    final atErin = await erin.incoming();
    final rangAt = DateTime.now();

    final carol = phones.firstWhere((p) => p.username == 'carol');
    final inc = await carol.incoming(timeout: const Duration(seconds: 10));
    expect(DateTime.now().difference(rangAt).inMilliseconds, greaterThan(2500));
    await erin.expectState(
      atErin,
      CallState.ended,
      timeout: const Duration(seconds: 5),
    );
    await carol.ua.answer(inc.id);
    await alice.expectState(out, CallState.active);
    await pbx.waitForEvent('answered by 102', since: since);
    alice.ua.hangup(out.id);
  });

  test('DND: 203 is busy and goes to its busy target', () async {
    final alice = await registered('alice');
    await registered('carol');
    final frank = await registered('frank');

    await reachesCarol(alice, '203');
    expect(frank.calls, isEmpty);
  });

  test('call waiting off: a second call to 204 gets busy', () async {
    final alice = await registered('alice');
    final bob = await registered('bob');
    final gina = await registered('gina');
    final first = await bob.call('204');
    final atGina = await gina.incoming();
    await gina.ua.answer(atGina.id);
    await bob.expectState(first, CallState.active);
    final mark = pbx.mark();

    final second = await alice.call('204');

    await alice.expectState(second, CallState.ended);
    await pbx.waitForEvent('ended: busy (486)', since: mark);
    expect(gina.calls.length, 1, reason: 'gina never rang again');
    bob.ua.hangup(first.id);
  }, skip: needsSharedCallState);

  test('unreachable: 205 has no device, carol takes the call', () async {
    final alice = await registered('alice');
    await registered('carol');

    await reachesCarol(alice, '205');
  });
}
