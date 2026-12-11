// Click-to-dial on a deployed PBX through its ARI, with two real
// flutter_sip_ua phones and real audio (microphone and speaker): the
// ARI rings A; when A answers (an INVITE without SDP: A offers in its
// 200, the answer comes in the ACK) the PBX calls B as A. Then the ARI
// hangs the call up.
//
//   flutter test integration_test/remote_click_to_dial_test.dart -d windows \
//     --dart-define=DOMAIN=pbx.example.com \
//     --dart-define=ARI_KEY=... (role calls and read) \
//     --dart-define=A_USER=ext100 --dart-define=A_PASS=... \
//     --dart-define=A_NUMBER=100 \
//     --dart-define=B_USER=ext101 --dart-define=B_PASS=... \
//     --dart-define=B_NUMBER=101 \
//     --dart-define=A_TRANSPORT=udp --dart-define=B_TRANSPORT=wss
//
// ARI_URL defaults to https://DOMAIN:8088/ari. A_TRANSPORT / B_TRANSPORT
// and SRTP as in remote_call_test.dart. CALLER_ID (e.g. '"Sales" <5000>')
// is shown to A instead of B's number. Credentials are passed on the
// command line only, never committed.
import 'dart:io';

import 'package:flutter_sip_ua/sip/sip_user_agent.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:pabx_ari_client/pabx_ari_client.dart';
import 'package:pabx_interop_flutter_sip_ua/audio_probe.dart';
import 'package:pabx_interop_flutter_sip_ua/softphone.dart';

const _domain = String.fromEnvironment('DOMAIN');
const _talk = Duration(
  seconds: int.fromEnvironment('TALK_SECONDS', defaultValue: 4),
);
final _srtp = SrtpMode.values.byName(
  const String.fromEnvironment('SRTP', defaultValue: 'off'),
);

Uri _serverUri(String transport) => switch (transport) {
  'udp' => Uri.parse('sip:$_domain:5060'),
  'tcp' => Uri.parse('sip:$_domain:5060;transport=tcp'),
  'tls' => Uri.parse('sip:$_domain:5061;transport=tls'),
  'wss' => Uri.parse('wss://$_domain:443'),
  _ => throw ArgumentError.value(transport, 'transport'),
};

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  testWidgets('the ARI connects two phones through the deployed PBX', (
    tester,
  ) async {
    expect(_domain, isNotEmpty, reason: '--dart-define=DOMAIN=... missing');
    final ari = AriClient(
      Uri.parse(
        const String.fromEnvironment('ARI_URL').isEmpty
            ? 'https://$_domain:8088/ari'
            : const String.fromEnvironment('ARI_URL'),
      ),
      apiKey: const String.fromEnvironment('ARI_KEY'),
    );
    addTearDown(ari.close);
    final aliceHears = ProbeSink();
    final bobHears = ProbeSink();
    final alice = Softphone(
      const String.fromEnvironment('A_USER'),
      password: const String.fromEnvironment('A_PASS'),
      audioSinkFactory: () => aliceHears,
    );
    final bob = Softphone(
      const String.fromEnvironment('B_USER'),
      password: const String.fromEnvironment('B_PASS'),
      audioSinkFactory: () => bobHears,
    );
    final transports = {
      alice: const String.fromEnvironment('A_TRANSPORT', defaultValue: 'udp'),
      bob: const String.fromEnvironment('B_TRANSPORT', defaultValue: 'udp'),
    };
    for (final p in [alice, bob]) {
      p.ua.logStream.listen((l) => printOnFailure('[${p.username}] $l'));
      await p.start(
        domain: _domain,
        serverUri: _serverUri(transports[p]!),
        srtp: _srtp,
      );
      addTearDown(p.stop);
      expect(
        await p.registered(timeout: const Duration(seconds: 20)),
        RegistrationState.registered,
        reason: '${p.username} over ${transports[p]}',
      );
    }

    const callerId = String.fromEnvironment('CALLER_ID');
    final callId = await ari.originate(
      from: const String.fromEnvironment('A_NUMBER'),
      dial: const String.fromEnvironment('B_NUMBER'),
      callerId: callerId.isEmpty ? null : callerId,
    );
    final atAlice = await alice.incoming(timeout: const Duration(seconds: 20));
    final shown = RegExp(r'[0-9*#+]+(?=>?$)').firstMatch(callerId)?[0];
    expect(
      atAlice.remoteParty,
      contains(shown ?? const String.fromEnvironment('B_NUMBER')),
    );
    await alice.ua.answer(atAlice.id);
    final atBob = await bob.incoming(timeout: const Duration(seconds: 20));
    await bob.ua.answer(atBob.id);
    await bob.expectState(atBob, CallState.active);
    await Future<void>.delayed(_talk);

    final channels = await ari.channels(callId: callId);
    expect(channels.map((c) => c.state), everyElement('Up'));
    await ari.hangup(channels.first.id);
    await alice.expectState(atAlice, CallState.ended);
    await bob.expectState(atBob, CallState.ended);

    // ignore: avoid_print
    print(
      '--- click-to-dial ${transports[alice]} -> ${transports[bob]}, '
      'SRTP ${_srtp.name}, call $callId: alice heard $aliceHears; '
      'bob heard $bobHears',
    );
    final min = _talk.inSeconds * 50 * 3 ~/ 4;
    expect(alice.calls[atAlice.id]!.secure, _srtp != SrtpMode.off);
    expect(alice.log, contains(startsWith('media: the ACK answered')));
    expect(aliceHears.frames, greaterThan(min), reason: 'bob -> alice');
    expect(bobHears.frames, greaterThan(min), reason: 'alice -> bob');
  });
}
