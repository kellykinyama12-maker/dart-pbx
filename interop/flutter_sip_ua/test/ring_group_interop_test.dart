@Tags(['interop'])
library;

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_sip_ua/sip/sip_user_agent.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pabx_interop_flutter_sip_ua/pbx_process.dart';
import 'package:pabx_interop_flutter_sip_ua/softphone.dart';

const _domain = 'pbx.test';

/// P5.2 with real flutter_sip_ua phones: ring-all, sequential with
/// overflow, and round-robin ring groups.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(
        const MethodChannel('com.llfbandit.record/messages'),
        (call) async => call.method == 'hasPermission' ? false : null,
      );

  late PbxProcess pbx;
  final phones = <String, Softphone>{};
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
dialplan:
  ringGroups:
    - {number: '300', members: ['101', '102']}
    - {number: '301', members: ['101', '102'], strategy: sequential,
       memberRingSeconds: 3, overflow: '103'}
    - {number: '302', members: ['101', '102'], strategy: roundRobin}
''',
    );
  });

  tearDownAll(() => pbx.stop());

  setUp(() async {
    since = pbx.mark();
    for (final user in ['alice', 'bob', 'carol', 'dave']) {
      final p = Softphone(user, password: 'pw-$user');
      phones[user] = p;
      p.ua.logStream.listen((l) => printOnFailure('[$user] $l'));
      await p.start(domain: _domain, pbxPort: pbx.port);
      expect(await p.registered(), RegistrationState.registered);
    }
  });

  tearDown(() async {
    printOnFailure('--- pabx_server ---\n${pbx.output.skip(since).join('\n')}');
    try {
      // A call left ringing would leak into the next test.
      await pbx.expectNoOpenCalls(since: since);
    } finally {
      for (final p in phones.values) {
        await p.stop();
      }
      phones.clear();
      await Future<void>.delayed(const Duration(milliseconds: 300));
    }
  });

  bool ringing(String user) => phones[user]!.calls.values.any(
    (c) => c.state == CallState.incomingRinging,
  );

  test('ring-all: bob and carol ring, carol answers, bob stops', () async {
    final alice = phones['alice']!;
    final out = await alice.call('300');
    final atBob = await phones['bob']!.incoming();
    final atCarol = await phones['carol']!.incoming();

    await phones['carol']!.ua.answer(atCarol.id);

    await alice.expectState(out, CallState.active);
    await phones['bob']!.expectState(atBob, CallState.ended);
    await pbx.waitForEvent('answered by 102', since: since);
    alice.ua.hangup(out.id);
  });

  test('sequential: bob for 3 s, then carol for 3 s, then dave', () async {
    final alice = phones['alice']!;
    final out = await alice.call('301');
    final atBob = await phones['bob']!.incoming();
    expect(ringing('carol'), isFalse);

    final atCarol = await phones['carol']!.incoming(
      timeout: const Duration(seconds: 6),
    );
    await phones['bob']!.expectState(atBob, CallState.ended);
    final atDave = await phones['dave']!.incoming(
      timeout: const Duration(seconds: 6),
    );
    await phones['carol']!.expectState(atCarol, CallState.ended);

    await phones['dave']!.ua.answer(atDave.id);
    await alice.expectState(out, CallState.active);
    await pbx.waitForEvent('answered by 103', since: since);
    alice.ua.hangup(out.id);
  });

  test('round-robin: each call starts with the next member', () async {
    final alice = phones['alice']!;
    final firstRung = <String>[];
    for (var i = 0; i < 2; i++) {
      final out = await alice.call('302');
      await alice.waitFor(
        () => ringing('bob') || ringing('carol'),
        timeout: const Duration(seconds: 5),
        what: 'a member to ring',
      );
      firstRung.add(ringing('bob') ? 'bob' : 'carol');
      expect(ringing('bob') && ringing('carol'), isFalse);
      alice.ua.hangup(out.id);
      await alice.expectState(out, CallState.ended);
      await Future<void>.delayed(const Duration(milliseconds: 300));
    }

    expect(firstRung.toSet(), {'bob', 'carol'});
  }, skip: needsSharedCallState);
}
