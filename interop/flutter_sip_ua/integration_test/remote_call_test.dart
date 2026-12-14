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
// the server's chain validated against the OS roots; its audio is RTP over
// QUIC when the PBX's media is inprocess). NETWORK_CHANGE=true moves A to a
// new socket mid-call and checks audio again both ways.
// SRTP=required|optional makes both phones use SDES-SRTP. Credentials
// are passed on the command line only, never committed.
import 'package:flutter_sip_ua/sip/audio/rtp_types.dart';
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

/// Move Alice to a new socket mid-call (NETWORK_CHANGE=true): with
/// A_TRANSPORT=quic her signalling and RTP over QUIC follow.
const _networkChange = bool.fromEnvironment('NETWORK_CHANGE');

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('two phones call each other through the deployed PBX', (
    tester,
  ) async {
    expect(_domain, isNotEmpty, reason: '--dart-define=DOMAIN=... missing');
    final aliceHears = ProbeSink();
    final bobHears = ProbeSink();
    // RTP over QUIC events from each phone's media ('roq CONNECTED ...').
    final roq = <String, List<String>>{'alice': [], 'bob': []};
    void Function(RtpFlow, String) tap(String who) => (_, summary) {
      if (summary.startsWith('roq ')) roq[who]!.add(summary);
    };
    final alice = Softphone(
      const String.fromEnvironment('A_USER'),
      password: const String.fromEnvironment('A_PASS'),
      audioSinkFactory: () => aliceHears,
      rtpPacketTap: tap('alice'),
    );
    final bob = Softphone(
      const String.fromEnvironment('B_USER'),
      password: const String.fromEnvironment('B_PASS'),
      audioSinkFactory: () => bobHears,
      rtpPacketTap: tap('bob'),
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
    // A key each way (RFC 4733); the PBX logs them (`caller pressed 5`).
    await alice.ua.sendDtmf(out.id, '5');
    await bob.ua.sendDtmf(inc.id, '#');
    // The end packets reach the PBX before the hang-up does.
    await Future<void>.delayed(const Duration(milliseconds: 300));
    if (_networkChange) {
      // Alice moves to a new socket, as on a Wi-Fi to mobile data switch.
      await alice.ua.networkChanged();
      await Future<void>.delayed(const Duration(seconds: 1));
      final (a0, b0) = (aliceHears.frames, bobHears.frames);
      await Future<void>.delayed(_talk);
      final (a1, b1) = (aliceHears.frames - a0, bobHears.frames - b0);
      // ignore: avoid_print
      print('--- after the network change: alice heard $a1, bob heard $b1');
      final min = _talk.inSeconds * 50 * 3 ~/ 4;
      expect(a1, greaterThan(min), reason: 'bob -> alice after the change');
      expect(b1, greaterThan(min), reason: 'alice -> bob after the change');
    }
    alice.ua.hangup(out.id);
    await bob.expectState(inc, CallState.ended);

    // ignore: avoid_print
    print(
      '--- remote call ${transports[alice]} -> ${transports[bob]}, '
      'SRTP ${_srtp.name}: alice heard $aliceHears; bob heard $bobHears\n'
      '    RoQ: alice ${roq['alice']}, bob ${roq['bob']}',
    );
    final min = _talk.inSeconds * 50 * 3 ~/ 4;
    expect(alice.calls[out.id]!.secure, _srtp != SrtpMode.off);
    expect(aliceHears.frames, greaterThan(min), reason: 'bob -> alice');
    expect(bobHears.frames, greaterThan(min), reason: 'alice -> bob');
  });
}
