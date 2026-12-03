@Tags(['loopback'])
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:pabx_rtp/pabx_rtp.dart';
import 'package:test/test.dart';

final _lo = InternetAddress.loopbackIPv4;

/// A UDP "phone" socket that records what it receives.
final class _Phone {
  _Phone._(this.socket) : _out = UdpSendQueue(socket, maxQueued: 1000) {
    socket.listen((e) {
      if (e == RawSocketEvent.write) _out.flush();
      if (e != RawSocketEvent.read) return;
      Datagram? dg;
      while ((dg = socket.receive()) != null) {
        received.add(dg!);
        _received.add(dg);
      }
    });
  }

  static Future<_Phone> bind() async =>
      _Phone._(await RawDatagramSocket.bind(_lo, 0));

  final RawDatagramSocket socket;
  final UdpSendQueue _out;
  final List<Datagram> received = [];
  final _received = StreamController<Datagram>.broadcast();

  int get port => socket.port;

  void send(List<int> data, int port) => _out.send(data, _lo, port);

  Future<Datagram> next() =>
      _received.stream.first.timeout(const Duration(seconds: 2));

  void close() => socket.close();
}

Uint8List _bytes(List<int> b) => Uint8List.fromList(b);

void main() {
  group('RtpPortPool', () {
    test('gives RTP on an even port and RTCP on the next', () async {
      final pool =
          RtpPortPool(bindAddress: _lo, minPort: 41001, maxPort: 41100);
      final pair = await pool.allocate();
      addTearDown(pair.close);

      expect(pair.rtpPort.isEven, isTrue);
      expect(pair.rtcpPort, pair.rtpPort + 1);
      expect(pair.rtpPort, greaterThanOrEqualTo(41002));
      expect(pool.inUse, 1);
    });

    test('hands ports out round-robin and takes them back', () async {
      final pool =
          RtpPortPool(bindAddress: _lo, minPort: 41200, maxPort: 41205);
      final a = await pool.allocate();
      a.close();
      final b = await pool.allocate();
      final c = await pool.allocate();
      final d = await pool.allocate();

      expect(b.rtpPort, isNot(a.rtpPort), reason: 'not reused at once');
      expect({b.rtpPort, c.rtpPort, d.rtpPort}, {41200, 41202, 41204});
      await expectLater(pool.allocate(), throwsStateError);
      for (final p in [b, c, d]) {
        p.close();
      }
      expect(pool.inUse, 0);
    });

    test('skips ports another socket holds', () async {
      final squatter = await RawDatagramSocket.bind(
        _lo,
        41300,
        reuseAddress: false,
      );
      addTearDown(squatter.close);
      final pool =
          RtpPortPool(bindAddress: _lo, minPort: 41300, maxPort: 41303);

      final pair = await pool.allocate();
      addTearDown(pair.close);

      expect(pair.rtpPort, 41302);
    });
  });

  group('RelayLeg', () {
    late RtpPortPool pool;
    late _Phone alice;
    late _Phone bob;
    late RelayLeg toAlice;
    late RelayLeg toBob;

    setUp(() async {
      pool = RtpPortPool(bindAddress: _lo, minPort: 42000, maxPort: 42999);
      alice = await _Phone.bind();
      bob = await _Phone.bind();
      toAlice = await RelayLeg.open(pool);
      toBob = await RelayLeg.open(pool);
      bridgeLegs(toAlice, toBob);
    });

    tearDown(() async {
      await toAlice.close();
      await toBob.close();
      alice.close();
      bob.close();
    });

    test('relays RTP both ways, sending from the facing leg', () async {
      toAlice.setTarget(MediaTarget(_lo, alice.port, alice.port + 1));
      toBob.setTarget(MediaTarget(_lo, bob.port, bob.port + 1));

      final atBob = bob.next();
      alice.send([1, 2, 3], toAlice.rtpPort);
      final dg = await atBob;
      expect(dg.data, [1, 2, 3]);
      expect(dg.port, toBob.rtpPort, reason: 'bob sees the PBX port');

      final atAlice = alice.next();
      bob.send([4, 5], toBob.rtpPort);
      expect((await atAlice).data, [4, 5]);

      expect(toAlice.counters.packetsIn, 1);
      expect(toBob.counters.packetsOut, 1);
      expect(toAlice.counters.lastPacketAt, isNotNull);
    });

    test('a new party is not latched back onto the old one', () async {
      final carol = await _Phone.bind();
      addTearDown(carol.close);
      toAlice.setTarget(MediaTarget(_lo, alice.port, alice.port + 1));
      toBob.setTarget(MediaTarget(_lo, bob.port, bob.port + 1));
      bob.send([1], toBob.rtpPort);
      await alice.next();

      // A transfer: carol takes bob's place; bob still has a packet in
      // flight.
      toBob.setTarget(MediaTarget(_lo, carol.port, carol.port + 1));
      bob.send([2], toBob.rtpPort);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(toBob.counters.packetsDropped, 1, reason: "bob's straggler");
      carol.send([3], toBob.rtpPort);
      expect((await alice.next()).data, [3]);

      final atCarol = carol.next();
      alice.send([4], toAlice.rtpPort);
      expect((await atCarol).data, [4]);
    });

    test('converts SRTP from one party to RTP for the other and back',
        () async {
      // alice speaks SRTP with the PBX, bob plain RTP.
      final aliceKey = SrtpKeyMaterial.random();
      final pbxKey = SrtpKeyMaterial.random();
      const suite = SrtpSuite.aesCm128HmacSha1_80;
      final aliceSends = SrtpContext(suite, aliceKey);
      final aliceReceives = SrtpContext(suite, pbxKey);
      toAlice
        ..setTarget(MediaTarget(_lo, alice.port, alice.port + 1))
        ..srtpIn = SrtpContext(suite, aliceKey)
        ..srtpOut = SrtpContext(suite, pbxKey);
      toBob.setTarget(MediaTarget(_lo, bob.port, bob.port + 1));
      Uint8List rtp(int seq, List<int> payload) => _bytes([
            0x80, 0x00, 0, seq, 0, 0, 0, seq, 0xca, 0xfe, 0xba, 0xbe, //
            ...payload,
          ]);

      final atBob = bob.next();
      alice.send(aliceSends.protectRtp(rtp(1, [1, 2, 3])), toAlice.rtpPort);
      expect((await atBob).data, rtp(1, [1, 2, 3]), reason: 'decrypted');

      final atAlice = alice.next();
      bob.send(rtp(7, [9, 9]), toBob.rtpPort);
      final secured = (await atAlice).data;
      expect(secured.length, 12 + 2 + 10, reason: '80-bit auth tag');
      expect(aliceReceives.unprotectRtp(secured), rtp(7, [9, 9]));

      // A forged packet is dropped, and does not move the leg.
      final mallory = await _Phone.bind();
      addTearDown(mallory.close);
      mallory.send(rtp(2, [6, 6, 6]), toAlice.rtpPort);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(toAlice.srtpRejected, 1);
      expect(toAlice.target!.rtpPort, alice.port);
    });

    test('latches onto the real source behind NAT', () async {
      // Alice's SDP names a port she doesn't use.
      toAlice.setTarget(MediaTarget(_lo, 9, 10));
      toBob.setTarget(MediaTarget(_lo, bob.port, bob.port + 1));

      alice.send([1], toAlice.rtpPort);
      await bob.next();
      expect(toAlice.target!.rtpPort, alice.port);

      final atAlice = alice.next();
      bob.send([2], toBob.rtpPort);
      expect((await atAlice).data, [2]);
    });

    test('relays RTCP between the RTCP ports', () async {
      final bobRtcp = await _Phone.bind();
      addTearDown(bobRtcp.close);
      toAlice.setTarget(MediaTarget(_lo, alice.port, alice.port + 1));
      toBob.setTarget(MediaTarget(_lo, bob.port, bobRtcp.port));

      final atBob = bobRtcp.next();
      alice.send([0x80, 0xc8], toAlice.rtcpPort);
      final dg = await atBob;

      expect(dg.data, [0x80, 0xc8]);
      expect(dg.port, toBob.rtcpPort);
    });

    test('drops media while the peer has no target, or when blocked', () async {
      toAlice.setTarget(MediaTarget(_lo, alice.port, alice.port + 1));
      alice.send([1], toAlice.rtpPort);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(toAlice.counters.packetsDropped, 1);

      toBob.setTarget(MediaTarget(_lo, bob.port, bob.port + 1));
      toAlice.blocked = true;
      alice.send([2], toAlice.rtpPort);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(toAlice.counters.packetsDropped, 2);
      expect(toBob.counters.packetsOut, 0);
    });

    test('transforms RTP but not RTCP on the way through', () async {
      final bobRtcp = await _Phone.bind();
      addTearDown(bobRtcp.close);
      toAlice
        ..setTarget(MediaTarget(_lo, alice.port, alice.port + 1))
        ..rtpTransform = (p) => p[0] == 0 ? null : _bytes([...p, 0xFF]);
      toBob.setTarget(MediaTarget(_lo, bob.port, bobRtcp.port));

      final atBob = bob.next();
      alice.send([0], toAlice.rtpPort); // dropped by the transform
      alice.send([7], toAlice.rtpPort);
      expect((await atBob).data, [7, 0xFF]);
      final rtcp = bobRtcp.next();
      alice.send([0x80, 0xc8], toAlice.rtcpPort);
      expect((await rtcp).data, [0x80, 0xc8]);
      expect(toAlice.counters.packetsDropped, 1);
    });

    test('a burst of 200 packets arrives complete and in order', () async {
      toAlice.setTarget(MediaTarget(_lo, alice.port, alice.port + 1));
      toBob.setTarget(MediaTarget(_lo, bob.port, bob.port + 1));

      for (var i = 0; i < 200; i++) {
        alice.send(_bytes([i & 0xff]), toAlice.rtpPort);
      }
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      while (bob.received.length < 200 && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }

      expect(bob.received.map((d) => d.data[0]), [
        for (var i = 0; i < 200; i++) i & 0xff,
      ]);
    });
  });
}
