@Tags(['interop'])
library;

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_sip_ua/sip/sip_user_agent.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pabx_interop_flutter_sip_ua/pbx_process.dart';
import 'package:pabx_interop_flutter_sip_ua/softphone.dart';

const _domain = 'pbx.test';

/// P5.7 with real flutter_sip_ua phones: alice's busy lamps for bob
/// (101) and park slot 701 follow carol's call to bob, and its park.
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
  features: {parkSlots: ['701']}
extensions:
  - {number: '100', sipUser: alice, password: pw-alice}
  - {number: '101', sipUser: bob, password: pw-bob}
  - {number: '102', sipUser: carol, password: pw-carol}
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

  Future<void> lamp(Softphone p, String target, BlfState state) => p.waitFor(
    () => p.ua.blfStatus(target)?.state == state,
    timeout: const Duration(seconds: 10),
    what: '${p.username} to see $target ${state.name}',
  );

  test('bob\'s lamp: idle, ringing, busy, idle', () async {
    final alice = await registered('alice');
    final bob = await registered('bob');
    final carol = await registered('carol');
    alice.ua.watch('101');
    await lamp(alice, '101', BlfState.idle);

    final out = await carol.call('101');
    final atBob = await bob.incoming();
    await lamp(alice, '101', BlfState.ringing);
    expect(alice.ua.blfStatus('101')!.remote, 'sip:102@$_domain');

    await bob.ua.answer(atBob.id);
    await lamp(alice, '101', BlfState.busy);
    carol.ua.hangup(out.id);
    await lamp(alice, '101', BlfState.idle);
  }, skip: needsSharedCallState);

  test('a park slot lamp is busy while a call waits there', () async {
    final alice = await registered('alice');
    final bob = await registered('bob');
    final carol = await registered('carol');
    alice.ua.watch('701');
    await lamp(alice, '701', BlfState.idle);

    final out = await carol.call('101');
    final atBob = await bob.incoming();
    await bob.ua.answer(atBob.id);
    await carol.expectState(out, CallState.active);
    bob.ua.transfer(atBob.id, '701');
    await lamp(alice, '701', BlfState.busy);

    final retrieve = await alice.call('701');
    await alice.expectState(retrieve, CallState.active);
    await lamp(alice, '701', BlfState.idle);
    alice.ua.hangup(retrieve.id);
    await carol.expectState(out, CallState.ended);
  }, skip: needsSharedCallState);

  test('an unknown target ends unknown; unwatch stops updates', () async {
    final alice = await registered('alice');
    final carol = await registered('carol');
    alice.ua.watch('555');
    alice.ua.watch('102');
    await lamp(alice, '102', BlfState.idle);
    await alice.waitFor(
      () => alice.log.any(
        (l) => l.contains('blf: sip:555@$_domain') && l.contains('failed: 404'),
      ),
      timeout: const Duration(seconds: 5),
      what: 'the 404',
    );

    alice.ua.unwatch('102');
    final out = await carol.call('100');
    await alice.incoming();
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(alice.ua.blfStatus('102'), isNull);
    carol.ua.hangup(out.id);
  });
}
