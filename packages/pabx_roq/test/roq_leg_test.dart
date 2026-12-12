// RoqLeg against a RoqSession client as the RoQ party.
@Tags(['loopback'])
@Timeout(Duration(seconds: 60))
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dart_quiche/dart_quiche.dart'
    show EcdsaCert, generateSelfSignedP256Cert;
import 'package:dart_quiche/roq.dart';
import 'package:pabx_roq/pabx_roq.dart';
import 'package:pabx_rtp/pabx_rtp.dart';
import 'package:test/test.dart';

final _lo = InternetAddress.loopbackIPv4;

Uint8List _rtp(int seq) {
  final p = ByteData(172)
    ..setUint8(0, 0x80)
    ..setUint16(2, seq)
    ..setUint32(4, seq * 160)
    ..setUint32(8, 0x1234);
  return p.buffer.asUint8List()..fillRange(12, 172, 0x55);
}

Uint8List _rr(int ssrc) => (ByteData(8)
      ..setUint8(0, 0x80)
      ..setUint8(1, 201)
      ..setUint16(2, 1)
      ..setUint32(4, ssrc))
    .buffer
    .asUint8List();

/// Paced: Windows refuses back-to-back sends.
Future<void> _send(RawDatagramSocket s, Uint8List d, int port) async {
  while (s.send(d, _lo, port) == 0) {
    await Future<void>.delayed(const Duration(milliseconds: 2));
  }
  await Future<void>.delayed(const Duration(milliseconds: 5));
}

Future<void> _until(bool Function() ok, [String what = 'condition']) async {
  final end = DateTime.now().add(const Duration(seconds: 10));
  while (!ok()) {
    if (DateTime.now().isAfter(end)) throw TimeoutException(what);
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

/// The RoQ party: a client session on a socket of its own.
final class _RoqPhone {
  _RoqPhone(this.socket, RoqAddress server, Uint8List pin, this.cert) {
    session = RoqSession.client(
      server: server,
      send: (d, a, p) => socket.send(d, a, p),
      pinnedCertSha256: pin,
      clientCertificate: cert,
    )..onPacket = (flow, p) => got.add((flow, p));
    _listen();
  }

  RawDatagramSocket socket;
  final EcdsaCert cert;
  late final RoqSession session;
  final got = <(int, Uint8List)>[];

  void _listen() {
    final s = socket;
    s.listen((e) {
      if (e != RawSocketEvent.read) return;
      Datagram? d;
      while ((d = s.receive()) != null) {
        session.receive(d!.data, d.address, d.port);
      }
    });
  }

  Future<void> rebind() async {
    final old = socket;
    socket = await RawDatagramSocket.bind(_lo, 0);
    old.close();
    _listen();
    session.pathChanged();
  }
}

void main() {
  late RtpPortPool pool;
  late RelayLeg roqSide;
  late RelayLeg phoneSide;
  late RoqLeg roq;
  late RawDatagramSocket phone;
  final got = <Datagram>[];
  late _RoqPhone party;
  final identity = RoqIdentity();
  final phoneCert = generateSelfSignedP256Cert();
  var base = 44000;

  setUp(() async {
    base += 100;
    pool = RtpPortPool(bindAddress: _lo, minPort: base, maxPort: base + 99);
    roqSide = await RelayLeg.open(pool);
    phoneSide = await RelayLeg.open(pool);
    bridgeLegs(roqSide, phoneSide);
    roq = RoqLeg(roqSide, identity);
    phone = await RawDatagramSocket.bind(_lo, 0);
    got.clear();
    phone.listen((e) {
      if (e != RawSocketEvent.read) return;
      Datagram? d;
      while ((d = phone.receive()) != null) {
        got.add(d!);
      }
    });
    phoneSide.setTarget(MediaTarget(_lo, phone.port, phone.port));
    party = _RoqPhone(
      await RawDatagramSocket.bind(_lo, 0),
      (address: _lo, port: roqSide.rtpPort),
      roqFingerprintDigest(identity.fingerprint)!,
      phoneCert,
    );
    // The phone's SDP announced its certificate.
    expect(roq.remote(fingerprint: roqFingerprint(phoneCert)), isTrue);
  });

  tearDown(() async {
    party.session.close();
    party.socket.close();
    roq.close();
    phone.close();
    await roqSide.close();
    await phoneSide.close();
  });

  test('RTP and RTCP between a RoQ party and a UDP phone', () async {
    party.session.start();
    await _until(() => roq.connected, 'handshake');

    party.session.sendPacket(0, _rtp(1));
    party.session.sendPacket(0, _rr(0x1234));
    await _until(() => got.length == 2, 'to the phone');
    expect(got[0].data, _rtp(1));
    expect(got[1].data, _rr(0x1234));
    expect(got[1].port, phoneSide.rtcpPort, reason: 'RTCP from the RTCP port');

    await _send(phone, _rtp(2), phoneSide.rtpPort);
    await _send(phone, _rr(0x9999), phoneSide.rtcpPort);
    await _until(() => party.got.length == 2, 'to the RoQ party');
    expect(party.got.map((g) => g.$1).toSet(), {0});
    expect(party.got.map((g) => g.$2), containsAll([_rtp(2), _rr(0x9999)]));
    expect(roq.toJson()['roqConnected'], isTrue);
  });

  test('nothing flows before the handshake; other flows are dropped', () async {
    phone.send(_rtp(1), _lo, phoneSide.rtpPort);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(phoneSide.counters.packetsDropped, 1);

    party.session.start();
    await _until(() => roq.connected, 'handshake');
    party.session.sendPacket(7, _rtp(1));
    await _until(() => roq.unknownFlow == 1, 'unknown flow');
    expect(got, isEmpty);
  });

  test('the leg follows the party to a new address', () async {
    party.session.start();
    await _until(() => roq.connected, 'handshake');
    await party.rebind();
    await _until(() => roq.migrations == 1, 'migration');
    phone.send(_rtp(3), _lo, phoneSide.rtpPort);
    await _until(() => party.got.isNotEmpty, 'after the move');
    expect(party.got.single.$2, _rtp(3));
  });

  test('a client without the announced certificate is refused', () async {
    final impostor = _RoqPhone(
      await RawDatagramSocket.bind(_lo, 0),
      (address: _lo, port: roqSide.rtpPort),
      roqFingerprintDigest(identity.fingerprint)!,
      generateSelfSignedP256Cert(),
    );
    addTearDown(() {
      impostor.session.close();
      impostor.socket.close();
    });
    impostor.session.start();
    await _until(
        () => roq.session.failure != null || impostor.session.failure != null,
        'refusal');
    expect(roq.connected, isFalse);
    // The real phone still gets in afterwards.
    party.session.start();
    await _until(() => roq.connected, 'the real phone');
  });

  test('a second stream (video) rides the same connection', () async {
    final videoSide = await RelayLeg.open(pool);
    final videoPeer = await RelayLeg.open(pool);
    addTearDown(() async {
      await videoSide.close();
      await videoPeer.close();
    });
    bridgeLegs(videoSide, videoPeer);
    roq.addFlow(1, videoSide);
    final camera = await RawDatagramSocket.bind(_lo, 0);
    addTearDown(camera.close);
    final atCamera = <Datagram>[];
    camera.listen((e) {
      if (e != RawSocketEvent.read) return;
      Datagram? d;
      while ((d = camera.receive()) != null) {
        atCamera.add(d!);
      }
    });
    videoPeer.setTarget(MediaTarget(_lo, camera.port, camera.port));

    party.session.start();
    await _until(() => roq.connected, 'handshake');
    party.session.sendPacket(1, _rtp(5));
    party.session.sendPacket(0, _rtp(6));
    await _until(() => atCamera.isNotEmpty && got.isNotEmpty, 'both flows');
    expect(atCamera.single.data, _rtp(5));
    expect(got.single.data, _rtp(6));

    await _send(camera, _rtp(7), videoPeer.rtpPort);
    await _until(() => party.got.any((g) => g.$1 == 1), 'video back');
    expect(party.got.firstWhere((g) => g.$1 == 1).$2, _rtp(7));
    expect(roq.flows.keys, [0, 1]);
  });
}
