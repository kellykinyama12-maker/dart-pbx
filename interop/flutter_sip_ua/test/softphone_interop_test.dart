@Tags(['interop'])
library;

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_sip_ua/sip/sip_user_agent.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pabx_interop_flutter_sip_ua/pbx_process.dart';
import 'package:pabx_interop_flutter_sip_ua/softphone.dart';

const _domain = 'pbx.test';

/// Automates the softphone part of docs/interop/p1-softphones.md with the
/// real flutter_sip_ua user agent against the real pabx_server binary
/// over loopback UDP. Media is not checked: there is no microphone under
/// `flutter test`, so the UA logs "media: failed to start" and carries on.
void main() {
  // The UA's MediaSession creates a `record` AudioRecorder, which talks to
  // a platform channel. There is no microphone under `flutter test`: say
  // "no permission" so the UA takes its "media: failed to start" path.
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
      ringTimeoutSeconds: 4,
      configBody: '''
extensions:
  - {number: '100', sipUser: alice, password: pw-alice, displayName: Alice}
  - {number: '101', sipUser: bob, password: pw-bob, displayName: Bob, maxDevices: 2}
''',
    );
  });

  tearDownAll(() => pbx.stop());

  setUp(() => since = pbx.mark());

  tearDown(() async {
    try {
      // A call left ringing would leak into the next test.
      await pbx.expectNoOpenCalls(since: since);
    } finally {
      for (final p in phones) {
        await p.stop();
      }
      phones.clear();
      // Let unregistrations land before the next test registers again.
      await Future<void>.delayed(const Duration(milliseconds: 300));
    }
  });

  Future<Softphone> phone(String user, {String? password}) async {
    final p = Softphone(user, password: password ?? 'pw-$user');
    phones.add(p);
    p.ua.logStream.listen((line) => printOnFailure('[$user] $line'));
    await p.start(domain: _domain, pbxPort: pbx.port);
    return p;
  }

  Future<Softphone> registered(String user) async {
    final p = await phone(user);
    expect(await p.registered(), RegistrationState.registered);
    return p;
  }

  /// alice calls bob and the call rings at bob.
  Future<(Softphone, SipCall, Softphone, SipCall)> ringing() async {
    final alice = await registered('alice');
    final bob = await registered('bob');
    final out = await alice.call('101');
    final inc = await bob.incoming();
    return (alice, out, bob, inc);
  }

  test('1. both phones register', () async {
    await registered('alice');
    await registered('bob');

    await pbx.waitForEvent('registered 100', since: since);
    await pbx.waitForEvent('registered 101', since: since);
  });

  test('2. a wrong password fails registration', () async {
    final p = await phone('bob', password: 'wrong');

    expect(await p.registered(), RegistrationState.failed);
  });

  test('3+4. call answered, then the caller hangs up', () async {
    final (alice, out, bob, inc) = await ringing();
    expect(inc.remoteParty, 'sip:100@$_domain');

    await bob.ua.answer(inc.id);
    await alice.expectState(out, CallState.active);
    await pbx.waitForEvent('answered', since: since);

    alice.ua.hangup(out.id);
    await bob.expectState(inc, CallState.ended);
    await pbx.waitForEvent('ended: answered', since: since);
  });

  test('5. call answered, then the callee hangs up', () async {
    final (alice, out, bob, inc) = await ringing();
    await bob.ua.answer(inc.id);
    await alice.expectState(out, CallState.active);

    bob.ua.hangup(inc.id);

    await alice.expectState(out, CallState.ended);
    await pbx.waitForEvent('ended: answered', since: since);
  });

  test('6. the callee declines', () async {
    final (alice, out, bob, inc) = await ringing();

    bob.ua.hangup(inc.id); // 603 Decline while ringing

    await alice.expectState(out, CallState.ended);
    await pbx.waitForEvent('ended: rejected (603)', since: since);
  });

  test('7. nobody answers: the ring timeout ends the call', () async {
    final (alice, out, bob, inc) = await ringing();

    await alice.expectState(
      out,
      CallState.ended,
      timeout: const Duration(seconds: 10),
    );
    await bob.expectState(inc, CallState.ended);
    await pbx.waitForEvent('ended: noAnswer (480)', since: since);
  });

  test('8. the caller cancels while ringing', () async {
    final (alice, out, bob, inc) = await ringing();

    alice.ua.hangup(out.id); // CANCEL while ringing

    await bob.expectState(inc, CallState.ended);
    await pbx.waitForEvent('ended: cancelled (487)', since: since);
  });

  test(
    '9. both devices of an extension ring; answering one stops the other',
    () async {
      final alice = await registered('alice');
      final desk = await registered('bob');
      final mobile = await registered('bob');

      final out = await alice.call('101');
      final onDesk = await desk.incoming();
      final onMobile = await mobile.incoming();
      await mobile.ua.answer(onMobile.id);

      await alice.expectState(out, CallState.active);
      await desk.expectState(onDesk, CallState.ended);

      alice.ua.hangup(out.id);
      await pbx.waitForEvent('ended: answered', since: since);
    },
  );

  test('10. an unknown number is rejected', () async {
    final alice = await registered('alice');

    final out = await alice.call('102');

    await alice.expectState(out, CallState.ended);
    await pbx.waitForEvent('ended: rejected (404)', since: since);
  });

  test('11. hold is relayed to the other party', () async {
    final (alice, out, bob, inc) = await ringing();
    await bob.ua.answer(inc.id);
    await alice.expectState(out, CallState.active);

    alice.ua.setHold(out.id, true);
    await bob.waitFor(
      () => bob.calls[inc.id]!.held,
      timeout: const Duration(seconds: 10),
      what: 'bob to see the hold',
    );

    alice.ua.setHold(out.id, false);
    await bob.waitFor(
      () => !bob.calls[inc.id]!.held,
      timeout: const Duration(seconds: 10),
      what: 'bob to see the resume',
    );

    alice.ua.hangup(out.id);
    await pbx.waitForEvent('ended: answered', since: since);
  });
}
