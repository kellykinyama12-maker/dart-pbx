// Park through the ARI on a deployed PBX, with two real flutter_sip_ua
// phones and real audio: A calls B, the ARI parks B (A is released), A
// dials the slot and talks to B again.
//
//   flutter test integration_test/remote_park_test.dart -d windows \
//     --dart-define=DOMAIN=pbx.example.com --dart-define=ARI_KEY=... \
//     --dart-define=A_USER=ext100 --dart-define=A_PASS=... \
//     --dart-define=B_USER=ext101 --dart-define=B_PASS=... \
//     --dart-define=B_NUMBER=101
//
// ARI_URL defaults to https://DOMAIN:8088/ari; A_TRANSPORT, B_TRANSPORT
// and SRTP as in remote_call_test.dart. The PBX needs park slots.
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

  testWidgets('the ARI parks a call and its caller retrieves it', (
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
      );
    }

    final out = await alice.call(const String.fromEnvironment('B_NUMBER'));
    final atBob = await bob.incoming(timeout: const Duration(seconds: 20));
    await bob.ua.answer(atBob.id);
    await alice.expectState(out, CallState.active);
    late List<AriChannel> channels;
    for (var i = 0; i < 50; i++) {
      channels = await ari.channels();
      if (channels.length == 2 && channels.every((c) => c.state == 'Up')) {
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    final callee = channels.firstWhere((c) => c.role == 'callee');

    final slot = await ari.park(callee.id);
    await alice.expectState(out, CallState.ended);
    expect((await ari.deviceState('park:$slot')).state, 'INUSE');

    final back = await alice.call(slot);
    await alice.expectState(back, CallState.active);
    final before = (aliceHears.frames, bobHears.frames);
    await Future<void>.delayed(_talk);
    alice.ua.hangup(back.id);
    await bob.expectState(atBob, CallState.ended);

    // ignore: avoid_print
    print(
      '--- park ${transports[alice]} -> ${transports[bob]}, SRTP '
      '${_srtp.name}, slot $slot: after retrieving, alice heard '
      '${aliceHears.frames - before.$1} frames, bob '
      '${bobHears.frames - before.$2}',
    );
    final min = _talk.inSeconds * 50 * 3 ~/ 4;
    expect(aliceHears.frames - before.$1, greaterThan(min));
    expect(bobHears.frames - before.$2, greaterThan(min));
  });
}
