// flutter_sip_ua's web build in real browsers: headless Chrome or Edge
// pages run its SipUserAgent (compiled to JavaScript from
// tool/web_harness.dart), signalling over WebSocket to a real
// pabx_server, media in the browser's own WebRTC stack (ICE, DTLS-SRTP)
// terminated by the PBX's media engine. Skipped without Chrome or Edge
// (CHROME_PATH picks one).
@Tags(['interop'])
@Timeout(Duration(minutes: 4))
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_sip_ua/sip/sip_user_agent.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pabx_interop_flutter_sip_ua/headless_browser.dart';
import 'package:pabx_interop_flutter_sip_ua/pbx_process.dart';
import 'package:pabx_interop_flutter_sip_ua/softphone.dart';
import 'package:pabx_ari_client/pabx_ari_client.dart';

const _domain = 'pbx.test';
const _ariKey = 'web-interop-ari-key-0123456789';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // The native phone has no microphone here.
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(
        const MethodChannel('com.llfbandit.record/messages'),
        (call) async => call.method == 'hasPermission' ? false : null,
      );
  // The test binding answers every HTTP request with 400; the DevTools
  // protocol and the page server need the real network.
  HttpOverrides.global = null;

  final executable = HeadlessBrowser.find();
  final skip = executable == null
      ? 'no Chrome or Edge (set CHROME_PATH)'
      : null;

  late PbxProcess pbx;
  late AriClient ari;
  late HttpServer site;
  late HeadlessBrowser browser;
  late Directory build;
  late int since;
  final phones = <Softphone>[];

  setUpAll(() async {
    if (executable == null) return;
    build = await Directory.systemTemp.createTemp('sip_ua_web');
    final compile = await Process.run('dart', [
      'compile',
      'js',
      '-O1',
      '-o',
      '${build.path}/harness.js',
      'tool/web_harness.dart',
    ], runInShell: true);
    if (compile.exitCode != 0) {
      throw StateError('dart compile js:\n${compile.stdout}${compile.stderr}');
    }
    site = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    site.listen((req) async {
      final res = req.response;
      if (req.uri.path == '/harness.js') {
        res.headers.contentType = ContentType('text', 'javascript');
        await res.addStream(File('${build.path}/harness.js').openRead());
      } else {
        res.headers.contentType = ContentType.html;
        res.write('<!doctype html><script src="harness.js"></script>');
      }
      await res.close();
    });
    final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final ariPort = probe.port;
    await probe.close();
    pbx = await PbxProcess.start(
      workspace: Directory('../..').absolute.path,
      domain: _domain,
      transports: const {'udp', 'ws'},
      // Browsers need the PBX's media engine: it terminates their
      // DTLS-SRTP.
      media: 'inprocess',
      configBody:
          '''
ari:
  port: $ariPort
  tls: false
  keys:
    - {name: web, token: $_ariKey, roles: [read, events]}
extensions:
  - {number: '100', sipUser: alice, password: pw-alice, srtp: dtls}
  - {number: '101', sipUser: bob, password: pw-bob, srtp: dtls}
  - {number: '102', sipUser: carol, password: pw-carol}
''',
    );
    ari = AriClient(
      Uri.parse('http://127.0.0.1:$ariPort/ari'),
      apiKey: _ariKey,
    );
    browser = await HeadlessBrowser.launch(executable);
  });

  tearDownAll(() async {
    if (executable == null) return;
    await browser.close();
    ari.close();
    await pbx.stop();
    await site.close(force: true);
    await build.delete(recursive: true);
  });

  setUp(() {
    if (executable != null) since = pbx.mark();
  });

  final pages = <String, BrowserPage>{};

  tearDown(() async {
    if (executable == null) return;
    for (final MapEntry(key: user, value: page) in pages.entries) {
      printOnFailure(
        '--- $user (browser) ---\n${await page.run('return sipLog();')}',
      );
    }
    printOnFailure('--- pabx_server ---\n${pbx.output.skip(since).join('\n')}');
    try {
      await pbx.expectNoOpenCalls(since: since);
    } finally {
      for (final p in phones) {
        await p.stop();
      }
      phones.clear();
      for (final p in pages.values) {
        try {
          await p.run(
            'await sipStop(); setTimeout(() => location.reload()); '
            'return true;',
          );
        } on Object {
          // The page is going anyway.
        }
      }
      pages.clear();
    }
  });

  /// A browser tab running flutter_sip_ua, registered as [user] over WS.
  Future<BrowserPage> webPhone(String user) async {
    final page = pages[user] ??= await browser.open(
      Uri.parse('http://127.0.0.1:${site.port}/'),
    );
    await page.until('window.sipReady');
    final state = await page.run(
      "return await sipStart('$user', 'pw-$user', '$_domain', "
      "'${pbx.serverUri('ws')}');",
    );
    expect(state, 'registered');
    return page;
  }

  Future<Map<String, Object?>> stats(BrowserPage page, String id) async =>
      jsonDecode(await page.run("return await sipStats('$id');") as String)
          as Map<String, Object?>;

  Future<Map<String, Object?>> callState(BrowserPage page, String id) async =>
      jsonDecode(await page.run("return sipCallState('$id');") as String)
          as Map<String, Object?>;

  Future<void> expectCall(BrowserPage page, String id, String state) =>
      page.until("JSON.parse(sipCallState('$id')).state === '$state'");

  Future<void> expectConnected(BrowserPage page, String id) async {
    try {
      await page.until(
        "JSON.parse(await sipStats('$id')).connectionState === 'connected'",
      );
    } on Object {
      printOnFailure('stats: ${await stats(page, id)}');
      rethrow;
    }
  }

  test('a browser calls a browser: audio both ways, hold and resume, keys '
      'pressed reach the ARI', () async {
    final events = <AriEventMessage>[];
    final sub = ari.events(subscribe: {'calls'}).listen(events.add);
    addTearDown(sub.cancel);
    final alice = await webPhone('alice');
    final bob = await webPhone('bob');
    final out = await alice.run("return await sipCall('101');") as String;
    expect(out, isNotEmpty);
    final inc = await bob.run('return await sipIncoming();') as String;
    expect(await bob.run("return await sipAnswer('$inc');"), 'active');
    await expectCall(alice, out, 'active');
    // Each browser's ICE and DTLS-SRTP with the PBX.
    await expectConnected(alice, out);
    await expectConnected(bob, inc);

    await Future<void>.delayed(const Duration(seconds: 3));
    for (final (name, page, id) in [('alice', alice, out), ('bob', bob, inc)]) {
      final s = await stats(page, id);
      printOnFailure('$name: $s');
      expect(s['packetsSent'] as int, greaterThan(100), reason: name);
      expect(s['packetsReceived'] as int, greaterThan(100), reason: name);
      expect(s['totalAudioEnergy'] as num, greaterThan(0), reason: name);
    }

    // Hold from alice: bob's browser takes the PBX's re-offer.
    expect(await alice.run("return sipHold('$out', true);"), isTrue);
    await bob.until("JSON.parse(sipCallState('$inc')).held === true");
    expect(await alice.run("return sipHold('$out', false);"), isFalse);
    await bob.until("JSON.parse(sipCallState('$inc')).held === false");
    final before = (await stats(bob, inc))['packetsReceived'] as int;
    await Future<void>.delayed(const Duration(seconds: 1));
    expect(
      (await stats(bob, inc))['packetsReceived'] as int,
      greaterThan(before + 25),
      reason: 'audio flows again after the resume',
    );
    expect((await callState(alice, out))['state'], 'active');

    // Keys pressed in each browser (RTCDTMFSender, RFC 4733) through the
    // PBX's media engine.
    await alice.run("return await sipDtmf('$out', '5');");
    await Future<void>.delayed(const Duration(milliseconds: 400));
    await bob.run("return await sipDtmf('$inc', '#');");
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    List<Map<String, Object?>> dtmf() => [
      for (final e in events)
        if (e.type == 'ChannelDtmfReceived') e.json,
    ];
    while (dtmf().length < 2 && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    printOnFailure('ARI events: ${events.map((e) => e.json).join('\n')}');
    expect(
      [for (final d in dtmf()) (d['digit'], d['role'])],
      [('5', 'caller'), ('#', 'callee')],
    );
    expect(dtmf().first['channel'], isA<String>());
    expect(dtmf().first['duration_ms'] as int, greaterThan(50));

    await alice.run("sipHangup('$out'); return true;");
    await expectCall(bob, inc, 'ended');
    await pbx.waitForEvent('ended: answered', since: since);
  }, skip: skip);

  test('a native phone calls a browser, which hangs up', () async {
    final alice = await webPhone('alice');
    final carol = Softphone('carol', password: 'pw-carol');
    phones.add(carol);
    carol.ua.logStream.listen((l) => printOnFailure('[carol] $l'));
    await carol.start(domain: _domain, pbxPort: pbx.port);
    expect(await carol.registered(), RegistrationState.registered);

    final out = await carol.call('100');
    final inc = await alice.run('return await sipIncoming();') as String;
    expect(await alice.run("return await sipAnswer('$inc');"), 'active');
    await carol.expectState(out, CallState.active);
    await expectConnected(alice, inc);
    await Future<void>.delayed(const Duration(seconds: 1));
    final s = await stats(alice, inc);
    printOnFailure('alice: $s');
    expect(s['packetsSent'] as int, greaterThan(25));

    await alice.run("sipHangup('$inc'); return true;");
    await carol.expectState(out, CallState.ended);
  }, skip: skip);

  test('a browser calls a native phone, which hangs up', () async {
    final alice = await webPhone('alice');
    final carol = Softphone('carol', password: 'pw-carol');
    phones.add(carol);
    await carol.start(domain: _domain, pbxPort: pbx.port);
    expect(await carol.registered(), RegistrationState.registered);

    final out = await alice.run("return await sipCall('102');") as String;
    final inc = await carol.incoming();
    await carol.ua.answer(inc.id);
    await expectCall(alice, out, 'active');
    await expectConnected(alice, out);

    carol.ua.hangup(inc.id);
    await expectCall(alice, out, 'ended');
  }, skip: skip);
}
