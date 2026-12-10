@Tags(['interop'])
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_sip_ua/sip/sip_user_agent.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pabx_ari_client/pabx_ari_client.dart';
import 'package:pabx_interop_flutter_sip_ua/pbx_process.dart';
import 'package:pabx_interop_flutter_sip_ua/softphone.dart';

const _domain = 'pbx.test';
const _key = 'interop-ari-key-0123';

/// The ARI read model (docs/plans/ARI.md, A1) watching real phones:
/// registrations, a call's channels and bridge, busy lamps, the event
/// stream and the call record. Runs in every CI interop configuration,
/// so also with call workers (state merged from the workers).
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
      configBody:
          '''
ari:
  port: $ariPort
  tls: false
  keys:
    - {name: interop, token: $_key, roles: [read, events]}
extensions:
  - {number: '100', sipUser: alice, password: pw-alice, displayName: Alice}
  - {number: '101', sipUser: bob, password: pw-bob, displayName: Bob}
''',
    );
    ari = AriClient(Uri.parse('http://127.0.0.1:$ariPort/ari'), apiKey: _key);
  });

  tearDownAll(() async {
    ari.close();
    await pbx.stop();
  });

  tearDown(() async {
    for (final p in phones) {
      await p.stop();
    }
    phones.clear();
  });

  Future<Softphone> registered(String user) async {
    final p = Softphone(user, password: 'pw-$user');
    phones.add(p);
    p.ua.logStream.listen((line) => printOnFailure('[$user] $line'));
    await p.start(domain: _domain, pbxPort: pbx.port);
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
      (List<AriEndpoint> e) => e.every((x) => x.state == 'online'),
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
}
