@Tags(['interop'])
library;

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_sip_ua/sip/sip_user_agent.dart';
import 'package:flutter_sip_ua/sip/transport_quic_io.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pabx_interop_flutter_sip_ua/pbx_process.dart';
import 'package:pabx_interop_flutter_sip_ua/softphone.dart';

const _domain = 'pbx.test';
const _transports = ['udp', 'tcp', 'tls', 'ws', 'wss', 'quic'];

/// flutter_sip_ua phones on every SIP transport, calling each other
/// through one pabx_server that listens on all of them. Each transport is
/// the caller once and the callee once, always paired with a different
/// transport, so every call is bridged between two transports.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // The UA's WSS client is dart:io's shared WebSocket HttpClient, which
  // lutter test creates before main (so HttpOverrides can't reach it)
  // and which verifies against the default context: trust the PBX's
  // self-signed test certificate (SAN 127.0.0.1) there. TLS phones accept
  // any certificate; QUIC phones are told not to check it.
  SipQuicTransport.verifyByDefault = false;
  SecurityContext.defaultContext.setTrustedCertificates(
    '../../packages/pabx_server/test/fixtures/server_cert.pem',
  );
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
      transports: _transports.toSet(),
      configBody: '''
extensions:
  - {number: '100', sipUser: alice, password: pw-alice}
  - {number: '101', sipUser: bob, password: pw-bob}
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

  Future<Softphone> registered(String user, String transport) async {
    final p = Softphone(user, password: 'pw-$user');
    phones.add(p);
    p.ua.logStream.listen((l) => printOnFailure('[$user/$transport] $l'));
    await p.start(domain: _domain, serverUri: pbx.serverUri(transport));
    expect(
      await p.registered(),
      RegistrationState.registered,
      reason: '$user over $transport',
    );
    return p;
  }

  for (var i = 0; i < _transports.length; i++) {
    final from = _transports[i];
    final to = _transports[(i + 1) % _transports.length];

    test('$from phone calls $to phone, both hang-up directions', () async {
      final alice = await registered('alice', from);
      final bob = await registered('bob', to);
      await pbx.waitForEvent('registered 100', since: since);
      await pbx.waitForEvent('registered 101', since: since);

      // alice hangs up the first call, bob the second.
      for (final aliceHangsUp in [true, false]) {
        final mark = pbx.mark();
        final out = await alice.call('101');
        final inc = await bob.incoming();
        expect(inc.remoteParty, 'sip:100@$_domain');

        await bob.ua.answer(inc.id);
        await alice.expectState(out, CallState.active);
        await bob.expectState(inc, CallState.active);
        await pbx.waitForEvent('answered', since: mark);

        if (aliceHangsUp) {
          alice.ua.hangup(out.id);
          await bob.expectState(inc, CallState.ended);
        } else {
          bob.ua.hangup(inc.id);
          await alice.expectState(out, CallState.ended);
        }
        await pbx.waitForEvent('ended: answered', since: mark);
        bob.calls.clear();
        alice.calls.clear();
      }
    });
  }

  test('a QUIC phone keeps its call through a network change', () async {
    final alice = await registered('alice', 'quic');
    final bob = await registered('bob', 'udp');
    await pbx.waitForEvent('registered 100', since: since);
    await pbx.waitForEvent('registered 101', since: since);

    final mark = pbx.mark();
    final out = await alice.call('101');
    final inc = await bob.incoming();
    await bob.ua.answer(inc.id);
    await alice.expectState(out, CallState.active);

    // A new socket, so a new address: as on a move to another network.
    await alice.ua.networkChanged();
    await Future<void>.delayed(const Duration(seconds: 1));

    // The PBX's BYE goes where alice registered from; her QUIC
    // connection, now elsewhere, still carries it.
    bob.ua.hangup(inc.id);
    await alice.expectState(out, CallState.ended);
    await pbx.waitForEvent('ended: answered', since: mark);
    bob.calls.clear();
    alice.calls.clear();

    // And she still calls out.
    final again = await alice.call('101');
    final inc2 = await bob.incoming();
    await bob.ua.answer(inc2.id);
    await alice.expectState(again, CallState.active);
    alice.ua.hangup(again.id);
    await bob.expectState(inc2, CallState.ended);
  });
}
