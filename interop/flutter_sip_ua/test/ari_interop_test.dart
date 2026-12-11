@Tags(['interop'])
library;

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_sip_ua/sip/sip_user_agent.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pabx_ari_client/pabx_ari_client.dart';
import 'package:pabx_interop_flutter_sip_ua/pbx_process.dart';
import 'package:pabx_interop_flutter_sip_ua/softphone.dart';

const _domain = 'pbx.test';
const _key = 'interop-ari-key-0123';

/// The ARI with real phones: the read model (docs/plans/ARI.md, A1)
/// watching registrations, a call's channels and bridge, busy lamps, the
/// event stream and the call record; and call control (A2): click-to-dial
/// (the phone answers an INVITE without SDP and gets the answer in the
/// ACK), with SRTP over TLS too, and hanging up or cancelling through
/// the ARI. Runs in every CI interop configuration, so also with call
/// workers (state merged from the workers, originate forwarded to one).
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // The binding fakes HttpClient (every request gets 400); ARI needs the
  // real one.
  HttpOverrides.global = null;
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(
        const MethodChannel('com.llfbandit.record/messages'),
        (call) async => call.method == 'hasPermission' ? false : null,
      );

  late PbxProcess pbx;
  late AriClient ari;
  final phones = <Softphone>[];

  setUpAll(() async {
    final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final ariPort = probe.port;
    await probe.close();
    pbx = await PbxProcess.start(
      workspace: Directory('../..').absolute.path,
      domain: _domain,
      transports: const {'udp', 'tls'},
      configBody:
          '''
ari:
  port: $ariPort
  tls: false
  keys:
    - {name: interop, token: $_key, roles: [read, events, calls]}
extensions:
  - {number: '100', sipUser: alice, password: pw-alice, displayName: Alice}
  - {number: '101', sipUser: bob, password: pw-bob, displayName: Bob}
  - {number: '102', sipUser: carol, password: pw-carol}
dialplan:
  features: {parkSlots: '701-702'}
''',
    );
    ari = AriClient(Uri.parse('http://127.0.0.1:$ariPort/ari'), apiKey: _key);
  });

  tearDownAll(() async {
    ari.close();
    await pbx.stop();
  });

  late int since;
  setUp(() => since = pbx.mark());

  tearDown(() async {
    printOnFailure('--- pabx_server ---\n${pbx.output.skip(since).join('\n')}');
    try {
      await pbx.expectNoOpenCalls(since: since);
    } finally {
      for (final p in phones) {
        await p.stop();
      }
      phones.clear();
      await Future<void>.delayed(const Duration(milliseconds: 300));
    }
  });

  Future<Softphone> registered(
    String user, {
    SrtpMode srtp = SrtpMode.off,
  }) async {
    final p = Softphone(user, password: 'pw-$user');
    phones.add(p);
    p.ua.logStream.listen((line) => printOnFailure('[$user] $line'));
    await p.start(
      domain: _domain,
      pbxPort: pbx.port,
      serverUri: srtp == SrtpMode.off ? null : pbx.serverUri('tls'),
      srtp: srtp,
    );
    expect(await p.registered(), RegistrationState.registered);
    return p;
  }

  /// Polls [read] until [done] holds for its value.
  Future<T> until<T>(Future<T> Function() read, bool Function(T) done) async {
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (true) {
      final v = await read();
      if (done(v)) return v;
      if (DateTime.now().isAfter(deadline)) {
        fail('ARI never showed the expected state; last: $v');
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }

  Future<String> lamp(String ext) async =>
      (await ari.deviceState('extension:$ext')).state;

  test('a call between real phones, as ARI sees it', () async {
    final events = <AriEventMessage>[];
    final sub = ari.events(subscribe: {'calls', 'cdr'}).listen(events.add);
    await Future<void>.delayed(const Duration(milliseconds: 300));

    expect(await lamp('100'), 'UNAVAILABLE');
    final alice = await registered('alice');
    final bob = await registered('bob');
    final eps = await until(
      () => ari.endpoints(technology: 'extension'),
      (List<AriEndpoint> e) => e.where((x) => x.state == 'online').length == 2,
    );
    expect(eps.first.devices.single['transport'], 'udp');
    expect(await lamp('100'), 'NOT_INUSE');

    final out = await alice.call('101');
    final inc = await bob.incoming();
    await until(() => lamp('101'), (String s) => s == 'RINGING');
    final ringing = (await ari.channels()).single;
    expect(ringing.state, 'Ring');
    expect(ringing.endpoint, 'extension/100');

    await bob.ua.answer(inc.id);
    await alice.expectState(out, CallState.active);
    final channels = await until(
      () => ari.channels(),
      (List<AriChannel> c) => c.length == 2,
    );
    expect(channels.map((c) => (c.role, c.state, c.endpoint)), [
      ('caller', 'Up', 'extension/100'),
      ('callee', 'Up', 'extension/101'),
    ]);
    final bridge = (await ari.bridges()).single;
    expect(bridge.bridgeType, 'mixing');
    expect(bridge.channelIds, channels.map((c) => c.id));
    expect(bridge.callId, channels.first.callId);
    expect(await lamp('100'), 'INUSE');
    await until(() => lamp('101'), (String s) => s == 'INUSE');
    expect((await ari.endpoint('extension', '101')).channelIds, [
      channels.last.id,
    ]);

    alice.ua.hangup(out.id);
    await bob.expectState(inc, CallState.ended);
    await until(() => ari.channels(), (List<AriChannel> c) => c.isEmpty);
    await until(() => lamp('101'), (String s) => s == 'NOT_INUSE');
    final record = (await ari.cdrs(number: '100')).first;
    expect(record['callId'], bridge.callId);
    expect(record['answeredBy'], '101');

    await until(() async => events.length, (int n) => n >= 4);
    expect(events.map((e) => e.type), [
      'CallStarted',
      'CallAnswered',
      'CallEnded',
      'CallRecord',
    ]);
    expect(
      events.map((e) => e['call_id'] ?? (e['cdr']! as Map)['callId']),
      everyElement(bridge.callId),
    );
    await sub.cancel();
  });

  Future<void> online(int count) => until<List<AriEndpoint>>(
    () => ari.endpoints(technology: 'extension'),
    (List<AriEndpoint> e) =>
        e.where((x) => x.state == 'online').length == count,
  );

  for (final srtp in [SrtpMode.off, SrtpMode.required]) {
    test('click-to-dial (SRTP ${srtp.name}): alice answers, bob is called '
        'as her; ARI hangs up', () async {
      final alice = await registered('alice', srtp: srtp);
      final bob = await registered('bob', srtp: srtp);
      await online(2);

      final callId = await ari.originate(from: '100', dial: '101');
      final atAlice = await alice.incoming();
      expect(atAlice.remoteParty, contains('101'), reason: 'shows the number');
      expect((await ari.channels(callId: callId)).single.state, 'Ring');
      await alice.ua.answer(atAlice.id);

      final atBob = await bob.incoming();
      expect(atBob.remoteParty, contains('100'), reason: 'called as alice');
      await bob.ua.answer(atBob.id);
      await bob.expectState(atBob, CallState.active);
      await alice.waitFor(
        () => alice.log.any((l) => l.startsWith('media: the ACK answered')),
        timeout: const Duration(seconds: 5),
        what: 'the answer in the ACK',
      );
      if (srtp == SrtpMode.required) {
        expect(alice.calls[atAlice.id]!.secure, isTrue);
        expect(bob.calls[atBob.id]!.secure, isTrue);
      }
      final channels = await until(
        () => ari.channels(callId: callId),
        (List<AriChannel> c) => c.length == 2,
      );
      expect(channels.map((c) => (c.role, c.state, c.endpoint)), [
        ('caller', 'Up', 'extension/100'),
        ('callee', 'Up', 'extension/101'),
      ]);
      await until(() => lamp('101'), (String s) => s == 'INUSE');

      await ari.hangup(channels.last.id);
      await alice.expectState(atAlice, CallState.ended);
      await bob.expectState(atBob, CallState.ended);
      await until(() => ari.channels(), (List<AriChannel> c) => c.isEmpty);
      final record = await until(
        () => ari.cdrs(number: '100'),
        (List<Map<String, Object?>> r) => r.any((x) => x['callId'] == callId),
      );
      expect(
        record.firstWhere((x) => x['callId'] == callId)['answeredBy'],
        '101',
      );
    });
  }

  test('click-to-dial cancelled while alice rings; refusals', () async {
    final alice = await registered('alice');
    await registered('bob');
    await online(2);

    final callId = await ari.originate(from: '100', dial: '101');
    final atAlice = await alice.incoming();
    final ch = (await ari.channels(callId: callId)).single;
    await ari.hangup(ch.id);
    await alice.expectState(atAlice, CallState.ended);
    await until(() => ari.channels(), (List<AriChannel> c) => c.isEmpty);

    // carol has no phone; 999 isn't an extension.
    await expectLater(
      ari.originate(from: '102', dial: '101'),
      throwsA(isA<AriException>().having((e) => e.status, 'status', 409)),
    );
    await expectLater(
      ari.originate(from: '999', dial: '101'),
      throwsA(isA<AriException>().having((e) => e.status, 'status', 404)),
    );
  });

  test(
    'DND and busy forwarding set through the ARI reach real calls',
    () async {
      final alice = await registered('alice');
      final bob = await registered('bob');
      final carol = await registered('carol');
      await online(3);

      final events = <AriEventMessage>[];
      final sub = ari.events(subscribe: {'endpoints'}).listen(events.add);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      addTearDown(() async {
        await sub.cancel();
        await ari.setExtensionFeatures('101', dnd: false, clearForward: true);
      });

      // bob on DND: alice's call is refused busy.
      expect((await ari.setExtensionFeatures('101', dnd: true)).dnd, isTrue);
      final refused = await alice.call('101');
      await alice.expectState(refused, CallState.ended);
      expect(bob.calls.values.where((c) => !c.outgoing), isEmpty);

      // ... and with forward-on-busy, it goes to carol instead.
      await ari.setExtensionFeatures('101', forward: {'busy': '102'});
      final out = await alice.call('101');
      final atCarol = await carol.incoming();
      expect(bob.calls.values.where((c) => !c.outgoing), isEmpty);
      alice.ua.hangup(out.id);
      await carol.expectState(atCarol, CallState.ended);

      // DND off: bob rings again.
      await ari.setExtensionFeatures('101', dnd: false, clearForward: true);
      final again = await alice.call('101');
      final atBob = await bob.incoming();
      alice.ua.hangup(again.id);
      await bob.expectState(atBob, CallState.ended);

      await until(() async => events.length, (int n) => n >= 3);
      expect(events.map((e) => (e.type, e['endpoint'], e['dnd'])), [
        ('EndpointChanged', 'extension/101', true),
        ('EndpointChanged', 'extension/101', true),
        ('EndpointChanged', 'extension/101', false),
      ]);
    },
  );

  test('redirect and park through the ARI, then retrieve', () async {
    final alice = await registered('alice');
    final bob = await registered('bob');
    final carol = await registered('carol');
    await online(3);

    final out = await alice.call('101');
    final atBob = await bob.incoming();
    await bob.ua.answer(atBob.id);
    await alice.expectState(out, CallState.active);
    final talking = await until(
      () => ari.channels(),
      (List<AriChannel> c) => c.length == 2,
    );
    final callId = talking.first.callId;

    // Redirect alice's channel: she stays and gets carol; bob is released.
    expect(await ari.redirect(talking.first.id, dial: '102'), callId);
    final atCarol = await carol.incoming();
    expect(atCarol.remoteParty, contains('100'), reason: 'carol sees alice');
    await carol.ua.answer(atCarol.id);
    await bob.expectState(atBob, CallState.ended);
    final moved = await until(
      () => ari.channels(callId: callId),
      (List<AriChannel> c) =>
          c.length == 2 && c.last.endpoint == 'extension/102',
    );
    expect(alice.calls[out.id]!.state, CallState.active);

    // Park carol: alice is released, carol waits in 701.
    expect(await ari.park(moved.last.id), '701');
    await alice.expectState(out, CallState.ended);
    expect(carol.calls[atCarol.id]!.state, CallState.active);
    await until(
      () => ari.deviceState('park:701'),
      (AriDeviceState d) => d.state == 'INUSE',
    );
    expect((await ari.bridges()).single.bridgeType, 'holding');

    // alice dials the slot and talks to carol again.
    final back = await alice.call('701');
    await alice.expectState(back, CallState.active);
    await until(
      () => ari.deviceState('park:701'),
      (AriDeviceState d) => d.state == 'NOT_INUSE',
    );
    alice.ua.hangup(back.id);
    await carol.expectState(atCarol, CallState.ended);
    await until(() => ari.channels(), (List<AriChannel> c) => c.isEmpty);
  });

  test(
    'a phone\'s busy lamp key follows a custom lamp set through the ARI',
    () async {
      final alice = await registered('alice');
      Future<void> lamp(BlfState state) => alice.waitFor(
        () => alice.ua.blfStatus('night')?.state == state,
        timeout: const Duration(seconds: 5),
        what: 'the night lamp to be ${state.name}',
      );
      alice.ua.watch('night');
      await lamp(BlfState.idle);
      await ari.setLamp('night', 'INUSE');
      await lamp(BlfState.busy);
      await ari.setLamp('night', 'RINGING');
      await lamp(BlfState.ringing);
      expect((await ari.deviceState('custom:night')).state, 'RINGING');
      await ari.removeLamp('night');
      await lamp(BlfState.idle);
      alice.ua.unwatch('night');
    },
  );

  test('click-to-dial options: caller ID shown, ring time bounded', () async {
    final alice = await registered('alice');
    await online(1);
    final started = DateTime.now();
    final callId = await ari.originate(
      from: '100',
      dial: '101',
      timeout: const Duration(seconds: 5),
      callerId: '"Sales" <5000>',
    );
    final atAlice = await alice.incoming();
    expect(atAlice.remoteParty, contains('5000'));
    // Nobody answers: alice stops ringing after 5 s.
    await alice.expectState(
      atAlice,
      CallState.ended,
      timeout: const Duration(seconds: 10),
    );
    expect(
      DateTime.now().difference(started),
      greaterThan(const Duration(seconds: 4)),
    );
    await until(
      () => ari.channels(callId: callId),
      (List<AriChannel> c) => c.isEmpty,
    );
  });
}
