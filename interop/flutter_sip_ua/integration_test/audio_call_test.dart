// Real-audio probe of flutter_sip_ua on Windows.
//
//   cd interop/flutter_sip_ua
//   flutter test integration_test/audio_call_test.dart -d windows
//
// Builds and runs a Windows app, so the `record` microphone plugin and
// the `flutter_pcm_sound` speaker plugin are live. Alice and Bob register
// with a real pabx_server (media: direct), Alice calls Bob, and both
// sides must decode RTP audio from the other's microphone. Bob's voice
// (your microphone, looped back) plays on the speakers for the duration.
//
// Each phone's SIP transport (udp, tcp, tls, ws, wss) is chosen with
// --dart-define=ALICE_TRANSPORT=tls --dart-define=BOB_TRANSPORT=wss, and
// SDES-SRTP for both with --dart-define=SRTP=required (or optional).
// --dart-define=ALICE_SRTP=off --dart-define=BOB_SRTP=required (with
// MEDIA=inprocess) sets each phone and its extension's srtp policy, so the
// PBX converts between RTP and SRTP (as toward Microsoft Teams).
// --dart-define=MEDIA=inprocess relays the audio through the PBX's own
// media engine instead of phone to phone. --dart-define=HOLD=true puts the
// call on hold and back, then checks audio flows again both ways.
// --dart-define=ALICE_TRANSPORT=quic (with MEDIA=inprocess) makes Alice's
// audio RTP over QUIC; --dart-define=NETWORK_CHANGE=true then moves her
// to a new socket mid-call (as a Wi-Fi to mobile data switch would) and
// checks audio flows again both ways.
// --dart-define=ALICE_CODECS=pcmu --dart-define=BOB_CODECS=pcma (with
// MEDIA=inprocess) makes the PBX translate between the two phones.
// --dart-define=TRANSFER=blind (or attended) has Bob then transfer Alice
// to Carol (102), and checks audio flows between Alice and Carol.
// TRANSFER=park: Bob parks Alice in 701 and Carol retrieves her;
// TRANSFER=pickup: Alice rings Bob and Carol picks the call up (*8).
import 'dart:io';

import 'package:flutter_sip_ua/sip/transport_quic_io.dart';
import 'package:flutter_sip_ua/sip/audio/pcm_audio_sink.dart';
import 'package:flutter_sip_ua/sip/audio/rtp_types.dart';
import 'package:flutter_sip_ua/sip/sip_user_agent.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:pabx_interop_flutter_sip_ua/audio_probe.dart';
import 'package:pabx_interop_flutter_sip_ua/pbx_process.dart';
import 'package:pabx_interop_flutter_sip_ua/softphone.dart';

const _domain = 'pbx.test';

/// Seconds to stay in the call: `--dart-define=TALK_SECONDS=20` gives you
/// time to speak and hear yourself.
const _talkTime = Duration(
  seconds: int.fromEnvironment('TALK_SECONDS', defaultValue: 4),
);

const _transports = {
  'alice': String.fromEnvironment('ALICE_TRANSPORT', defaultValue: 'udp'),
  'bob': String.fromEnvironment('BOB_TRANSPORT', defaultValue: 'udp'),
};

final _srtp = SrtpMode.values.byName(
  const String.fromEnvironment('SRTP', defaultValue: 'off'),
);

const _srtpOverride = {
  'alice': String.fromEnvironment('ALICE_SRTP'),
  'bob': String.fromEnvironment('BOB_SRTP'),
};

SrtpMode _srtpOf(String user) => switch (_srtpOverride[user]) {
  // roq is the extension's policy: the phone's media is RTP over QUIC.
  'roq' => SrtpMode.off,
  final String name when name.isNotEmpty => SrtpMode.values.byName(name),
  _ => _srtp,
};

String _srtpYaml(String user) => switch (_srtpOverride[user]) {
  final String name when name.isNotEmpty => ', srtp: $name',
  _ => '',
};

const _media = String.fromEnvironment('MEDIA', defaultValue: 'direct');
const _hold = bool.fromEnvironment('HOLD');
const _networkChange = bool.fromEnvironment('NETWORK_CHANGE');
const _transfer = String.fromEnvironment('TRANSFER');
const _codecs = {
  'alice': String.fromEnvironment('ALICE_CODECS'),
  'bob': String.fromEnvironment('BOB_CODECS'),
};

String _codecsYaml(String user) =>
    _codecs[user]!.isEmpty ? '' : ', codecs: [${_codecs[user]}]';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('a call through the PBX carries audio in both directions', (
    tester,
  ) async {
    final workspace = PbxProcess.findWorkspace();
    // WSS phones verify the PBX's self-signed test certificate.
    SecurityContext.defaultContext.setTrustedCertificates(
      '$workspace/packages/pabx_server/test/fixtures/server_cert.pem',
    );
    // QUIC phones: the PBX's test certificate is self-signed.
    SipQuicTransport.verifyByDefault = false;
    final pbx = await PbxProcess.start(
      workspace: workspace,
      domain: _domain,
      transports: _transports.values.toSet(),
      media: _media,
      configBody:
          '''
extensions:
  - {number: '100', sipUser: alice, password: pw-alice${_codecsYaml('alice')}${_srtpYaml('alice')}}
  - {number: '101', sipUser: bob, password: pw-bob${_codecsYaml('bob')}${_srtpYaml('bob')}, pickupGroup: sales}
  - {number: '102', sipUser: carol, password: pw-carol, pickupGroup: sales}
dialplan:
  features: {parkSlots: ['701']}
''',
    );
    addTearDown(pbx.stop);

    final taps = <String, List<String>>{'alice': [], 'bob': [], 'carol': []};
    // flutter_pcm_sound is a process-wide singleton: only Alice plays
    // through the speakers, Bob's sink just measures.
    final aliceHears = ProbeSink(PcmAudioSink());
    final bobHears = ProbeSink();
    final carolHears = ProbeSink();
    Softphone phone(String user, ProbeSink sink) => Softphone(
      user,
      password: 'pw-$user',
      audioSinkFactory: () => sink,
      rtpPacketTap: (RtpFlow flow, String summary) =>
          taps[user]!.add('${flow.name} $summary'),
    );
    final alice = phone('alice', aliceHears);
    final bob = phone('bob', bobHears);
    final carol = phone('carol', carolHears);
    for (final p in [alice, bob, if (_transfer.isNotEmpty) carol]) {
      p.ua.logStream.listen((l) => printOnFailure('[${p.username}] $l'));
      await p.start(
        domain: _domain,
        serverUri: pbx.serverUri(_transports[p.username] ?? 'udp'),
        srtp: _srtpOf(p.username),
      );
      addTearDown(p.stop);
      expect(await p.registered(), RegistrationState.registered);
    }

    /// Audio must flow both ways between alice and carol, then alice
    /// hangs up.
    Future<void> aliceTalksToCarol(SipCall out, SipCall atCarol) async {
      await Future<void>.delayed(const Duration(seconds: 1));
      final (aliceBefore, carolBefore) = (aliceHears.frames, carolHears.frames);
      await Future<void>.delayed(_talkTime);
      final minAfter = _talkTime.inSeconds * 50 * 3 ~/ 4;
      // ignore: avoid_print
      print(
        'after the $_transfer transfer: alice heard '
        '${aliceHears.frames - aliceBefore} frames, carol heard '
        '${carolHears.frames - carolBefore} frames',
      );
      final (aliceGot, carolGot) = (
        aliceHears.frames - aliceBefore,
        carolHears.frames - carolBefore,
      );
      alice.ua.hangup(out.id);
      await carol.expectState(atCarol, CallState.ended);
      await pbx.waitForEvent('ended: answered');
      if (_media == 'inprocess') {
        await Future<void>.delayed(const Duration(milliseconds: 500));
        // ignore: avoid_print
        print(pbx.output.where((l) => l.contains(' media call ')).join('\n'));
      }
      for (final user in ['alice', 'carol']) {
        printOnFailure('$user RTP tap:\n  ${taps[user]!.join('\n  ')}');
      }
      expect(
        aliceGot,
        greaterThan(minAfter),
        reason: 'carol -> alice after the transfer',
      );
      expect(
        carolGot,
        greaterThan(minAfter),
        reason: 'alice -> carol after the transfer',
      );
      expect(pbx.output.where((l) => l.contains('no media')), isEmpty);
    }

    if (_transfer == 'pickup') {
      final out = await alice.call('101');
      await bob.incoming();
      final atCarol = await carol.call('*8');
      await carol.expectState(atCarol, CallState.active);
      await alice.expectState(out, CallState.active);
      await pbx.waitForEvent('picked up by 102');
      await aliceTalksToCarol(out, atCarol);
      return;
    }

    final out = await alice.call('101');
    final inc = await bob.incoming();
    await bob.ua.answer(inc.id);
    await alice.expectState(out, CallState.active);
    await pbx.waitForEvent('answered');
    expect(
      alice.calls[out.id]!.secure,
      _srtpOf('alice') != SrtpMode.off,
      reason: 'alice SRTP',
    );
    expect(
      bob.calls[inc.id]!.secure,
      _srtpOf('bob') != SrtpMode.off,
      reason: 'bob SRTP',
    );

    await Future<void>.delayed(_talkTime);

    if (_hold) {
      for (final held in [true, false]) {
        expect(alice.ua.setHold(out.id, held), held);
        await bob.waitFor(
          () => bob.calls[inc.id]!.held == held,
          timeout: const Duration(seconds: 5),
          what: 'bob to see hold=$held',
        );
        await Future<void>.delayed(const Duration(seconds: 1));
      }
      final (aliceBefore, bobBefore) = (aliceHears.frames, bobHears.frames);
      await Future<void>.delayed(_talkTime);
      final minAfter = _talkTime.inSeconds * 50 * 3 ~/ 4;
      expect(
        aliceHears.frames - aliceBefore,
        greaterThan(minAfter),
        reason: 'bob -> alice after resume',
      );
      expect(
        bobHears.frames - bobBefore,
        greaterThan(minAfter),
        reason: 'alice -> bob after resume',
      );
    }

    if (_networkChange) {
      await alice.ua.networkChanged();
      await Future<void>.delayed(const Duration(seconds: 1));
      final (aliceBefore, bobBefore) = (aliceHears.frames, bobHears.frames);
      await Future<void>.delayed(_talkTime);
      final minAfter = _talkTime.inSeconds * 50 * 3 ~/ 4;
      // ignore: avoid_print
      print(
        'after the network change: alice heard '
        '${aliceHears.frames - aliceBefore} frames, bob heard '
        '${bobHears.frames - bobBefore} frames',
      );
      expect(
        aliceHears.frames - aliceBefore,
        greaterThan(minAfter),
        reason: 'bob -> alice after the network change',
      );
      expect(
        bobHears.frames - bobBefore,
        greaterThan(minAfter),
        reason: 'alice -> bob after the network change',
      );
    }

    if (_transfer.isNotEmpty) {
      final SipCall atCarol;
      if (_transfer == 'attended') {
        expect(bob.ua.setHold(inc.id, true), isTrue);
        final consult = await bob.call('102');
        atCarol = await carol.incoming();
        await carol.ua.answer(atCarol.id);
        await bob.expectState(consult, CallState.active);
        await Future<void>.delayed(const Duration(seconds: 1));
        bob.ua.attendedTransfer(inc.id, consult.id);
        await bob.expectState(consult, CallState.ended);
      } else if (_transfer == 'park') {
        bob.ua.transfer(inc.id, '701');
        await pbx.waitForEvent('parked in 701');
        atCarol = await carol.call('701');
        await carol.expectState(atCarol, CallState.active);
      } else {
        bob.ua.transfer(inc.id, '102');
        atCarol = await carol.incoming();
        await carol.ua.answer(atCarol.id);
      }
      await bob.expectState(inc, CallState.ended);
      expect(bob.calls[inc.id]!.transferStatus, 200);
      await pbx.waitForEvent('transferred: callee now 102');
      await aliceTalksToCarol(out, atCarol);
      return;
    }

    // ignore: avoid_print
    print('''
--- flutter_sip_ua audio probe (${_talkTime.inSeconds} s call, ${_transports['alice']} -> ${_transports['bob']}, SRTP ${_srtpOf('alice').name}/${_srtpOf('bob').name}, media $_media) ---
alice heard: $aliceHears
bob heard:   $bobHears
alice RTP tap:
  ${taps['alice']!.join('\n  ')}
bob RTP tap:
  ${taps['bob']!.join('\n  ')}
''');

    alice.ua.hangup(out.id);
    await bob.expectState(inc, CallState.ended);
    await pbx.waitForEvent('ended: answered');

    if (_media == 'inprocess') {
      // The PBX relayed the audio: each side sent it most of the packets.
      final stats = await pbx.waitForLine((l) => l.contains(' media call '));
      // ignore: avoid_print
      print(stats);
      final minPackets = _talkTime.inSeconds * 50 * 3 ~/ 4;
      for (final tag in ['a-leg', 'b-leg']) {
        final m = RegExp(
          '$tag in (\\d+) out (\\d+) dropped (\\d+)',
        ).firstMatch(stats)!;
        expect(int.parse(m[1]!), greaterThan(minPackets), reason: '$tag in');
        expect(int.parse(m[2]!), greaterThan(minPackets), reason: '$tag out');
      }
      expect(pbx.output.where((l) => l.contains('no media')), isEmpty);
    }

    // Each phone sends the payload type of its own codec list's first codec.
    for (final user in ['alice', 'bob']) {
      final codec = _codecs[user]!.split(',').first.trim();
      if (codec.isEmpty) continue;
      final pt = {'pcmu': 0, 'pcma': 8}[codec]!;
      expect(
        taps[user]!.where((l) => l.startsWith('rtpOut n=')),
        everyElement(contains(' PT=$pt ')),
        reason: '$user sends $codec',
      );
    }

    final micErrors = [
      for (final t in taps.values) ...t.where((l) => l.contains('ERROR')),
    ];
    expect(micErrors, isEmpty, reason: 'microphone capture must start');
    // 50 packets/s at 20 ms ptime. Microphone start-up and jitter-buffer
    // fill cost a few hundred ms; losing more than a quarter means packets
    // are being dropped (as they were before flutter_sip_ua U-026).
    final minFrames = _talkTime.inSeconds * 50 * 3 ~/ 4;
    expect(bobHears.frames, greaterThan(minFrames), reason: 'alice → bob');
    expect(aliceHears.frames, greaterThan(minFrames), reason: 'bob → alice');
  });
}
