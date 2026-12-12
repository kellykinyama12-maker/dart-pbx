// Smoke test of a deployed PBX with two real flutter_sip_ua phones and
// real audio (microphone and speaker):
//
//   flutter test integration_test/remote_call_test.dart -d windows \
//     --dart-define=DOMAIN=pbx.example.com \
//     --dart-define=A_USER=ext100 --dart-define=A_PASS=... \
//     --dart-define=B_USER=ext101 --dart-define=B_PASS=... \
//     --dart-define=B_NUMBER=101 \
//     --dart-define=A_TRANSPORT=udp --dart-define=B_TRANSPORT=wss
//
// A_TRANSPORT / B_TRANSPORT: udp (5060), tls (5061), wss (443), quic (UDP 443,
// the server's chain validated against the OS roots).
// SRTP=required|optional makes both phones use SDES-SRTP. Credentials
// are passed on the command line only, never committed.
import 'package:flutter_sip_ua/sip/sip_user_agent.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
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
  'quic' => Uri.parse('sip:$_domain:443;transport=quic'),
  _ => throw ArgumentError.value(transport, 'transport'),
};

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('two phones call each other through the deployed PBX', (
    tester,
  ) async {
    expect(_domain, isNotEmpty, reason: '--dart-define=DOMAIN=... missing');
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

    final out = await alice.call(const String.fromEnvironment('B_NUMBER'));
    final inc = await bob.incoming(timeout: const Duration(seconds: 20));
    await bob.ua.answer(inc.id);
    await alice.expectState(out, CallState.active);
    await Future<void>.delayed(_talk);
    alice.ua.hangup(out.id);
    await bob.expectState(inc, CallState.ended);

    // ignore: avoid_print
    print(
      '--- remote call ${transports[alice]} -> ${transports[bob]}, '
      'SRTP ${_srtp.name}: alice heard $aliceHears; bob heard $bobHears',
    );
    final min = _talk.inSeconds * 50 * 3 ~/ 4;
    expect(alice.calls[out.id]!.secure, _srtp != SrtpMode.off);
    expect(aliceHears.frames, greaterThan(min), reason: 'bob -> alice');
    expect(bobHears.frames, greaterThan(min), reason: 'alice -> bob');
  });
}
