@Tags(['loopback'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:pabx_media_engine/pabx_media_engine.dart';
import 'package:pabx_rtp/pabx_rtp.dart';
import 'package:sip_media/sip_media.dart';
import 'package:test/test.dart';

final _lo = InternetAddress.loopbackIPv4;

String _sdp(
  String user,
  int port, {
  String host = '127.0.0.1',
  String direction = 'sendrecv',
  String extra = '',
}) =>
    'v=0\r\n'
    'o=$user 1 1 IN IP4 $host\r\n'
    's=-\r\n'
    'c=IN IP4 $host\r\n'
    't=0 0\r\n'
    'm=audio $port RTP/AVP 0 101\r\n'
    'a=rtpmap:0 PCMU/8000\r\n'
    'a=rtpmap:101 telephone-event/8000\r\n'
    'a=$direction\r\n'
    '$extra';

/// A phone's RTP socket.
final class _Phone {
  _Phone._(this.socket) : _out = UdpSendQueue(socket) {
    socket.listen((e) {
      if (e == RawSocketEvent.write) _out.flush();
      if (e != RawSocketEvent.read) return;
      Datagram? dg;
      while ((dg = socket.receive()) != null) {
        _rx.add(dg!);
      }
    });
  }

  static Future<_Phone> bind() async =>
      _Phone._(await RawDatagramSocket.bind(_lo, 0));

  final RawDatagramSocket socket;
  final UdpSendQueue _out;
  final _rx = StreamController<Datagram>.broadcast();

  int get port => socket.port;

  void send(List<int> data, int port) => _out.send(data, _lo, port);

  Future<Datagram> next() =>
      _rx.stream.first.timeout(const Duration(seconds: 2));

  void close() => socket.close();
}

int _audioPort(String sdp) => parseSdpMedia(sdp).first.port;

Uint8List _b(String s) => Uint8List.fromList(utf8.encode(s));

void main() {
  late RtpPortPool pool;
  late DateTime now;
  late InProcessMediaEngine engine;
  late RtpengineClient client;
  late _Phone alice;
  late _Phone bob;

  setUp(() async {
    pool = RtpPortPool(bindAddress: _lo, minPort: 43000, maxPort: 43999);
    now = DateTime.utc(2026, 11, 25, 12);
    engine = InProcessMediaEngine(
      pool: pool,
      advertisedAddress: InternetAddress('192.0.2.10'),
      mediaTimeout: const Duration(seconds: 30),
      clock: () => now,
    );
    client = RtpengineClient(transport: engine);
    alice = await _Phone.bind();
    bob = await _Phone.bind();
  });

  tearDown(() async {
    await engine.close();
    alice.close();
    bob.close();
  });

  /// alice offers, bob answers; returns (offer seen by bob, answer seen
  /// by alice).
  Future<(String, String)> connect({String callId = 'c1'}) async {
    final offer = await client.offer(
      OfferRequest(
        callId: callId,
        fromTag: 'a-leg',
        sdp: _sdp('alice', alice.port),
      ),
    );
    final answer = await client.answer(
      AnswerRequest(
        callId: callId,
        fromTag: 'a-leg',
        toTag: 'b-leg',
        sdp: _sdp('bob', bob.port),
      ),
    );
    return (offer.sdp, answer.sdp);
  }

  group('SDP rewriting', () {
    test('points origin, connection, port and RTCP at the engine', () async {
      final res = await client.offer(
        OfferRequest(
          callId: 'c1',
          fromTag: 'a-leg',
          sdp: _sdp(
            'alice',
            4000,
            host: '10.0.0.5',
            extra: 'a=rtcp:4009\r\na=rtcp-mux\r\n'
                'a=candidate:1 1 UDP 1 10.0.0.5 4000 typ host\r\n'
                'a=crypto:1 AES_CM_128_HMAC_SHA1_80 inline:abc\r\n',
          ),
        ),
      );
      final sdp = res.sdp;
      final port = _audioPort(sdp);

      expect(sdp, contains('o=alice 1 1 IN IP4 192.0.2.10'));
      expect(sdp, contains('c=IN IP4 192.0.2.10'));
      expect(sdp, isNot(contains('10.0.0.5')));
      expect(port, inInclusiveRange(43000, 43999));
      expect(sdp, contains('a=rtcp:${port + 1}'));
      expect(sdp, isNot(contains('a=rtcp-mux')));
      expect(sdp, isNot(contains('a=candidate')));
      expect(sdp, contains('a=crypto:1 AES_CM_128_HMAC_SHA1_80 inline:abc'),
          reason: 'SDES-SRTP stays end to end');
      expect(sdp, contains('a=rtpmap:101 telephone-event/8000'));
    });

    test('gives each stream its own legs and leaves port-0 streams alone',
        () async {
      final res = await client.offer(
        OfferRequest(
          callId: 'c1',
          fromTag: 'a-leg',
          sdp: '${_sdp('alice', 4000)}'
              'm=video 0 RTP/AVP 96\r\n'
              'm=video 4002 RTP/AVP 97\r\na=rtpmap:97 VP8/90000\r\n',
        ),
      );
      final media = parseSdpMedia(res.sdp);

      expect(media.map((m) => m.kind), ['audio', 'video', 'video']);
      expect(media[1].port, 0);
      expect(media[2].port, isNot(media[0].port));
      expect((await client.stats())['legs'], 4, reason: '2 streams x 2 sides');
    });

    test('a repeated offer keeps the same ports', () async {
      final first = await client.offer(
        OfferRequest(callId: 'c1', fromTag: 'a-leg', sdp: _sdp('a', 4000)),
      );
      final again = await client.offer(
        OfferRequest(callId: 'c1', fromTag: 'a-leg', sdp: _sdp('a', 4000)),
      );

      expect(_audioPort(again.sdp), _audioPort(first.sdp));
    });
  });

  group('relaying', () {
    test('carries RTP both ways between the parties', () async {
      final (offer, answer) = await connect();
      final toBob = _audioPort(offer); // bob sends here
      final toAlice = _audioPort(answer); // alice sends here

      final atBob = bob.next();
      alice.send([0x80, 0, 1], toAlice);
      final dg = await atBob;
      expect(dg.data, [0x80, 0, 1]);
      expect(dg.port, toBob, reason: 'from the port bob was given');

      final atAlice = alice.next();
      bob.send([0x80, 0, 2], toBob);
      expect((await atAlice).data, [0x80, 0, 2]);

      final detail = await client.getCall('c1');
      expect(detail.legStats.keys, unorderedEquals(['a-leg', 'b-leg']));
      expect(detail.legStats['a-leg']!.packetsIn, 1);
      expect(detail.legStats['b-leg']!.packetsOut, 1);
      expect(detail.legStats['b-leg']!.peerRtpPort, bob.port);
    });

    test('blocks media from one party', () async {
      final (offer, answer) = await connect();
      await client.blockMedia(callId: 'c1', tag: 'a-leg');

      alice.send([1], _audioPort(answer));
      await Future<void>.delayed(const Duration(milliseconds: 100));

      final stats = (await client.getCall('c1')).legStats['a-leg']!;
      expect(stats.packetsDropped, 1);
      await client.unblockMedia(callId: 'c1', tag: 'a-leg');
      final atBob = bob.next();
      alice.send([2], _audioPort(answer));
      expect((await atBob).data, [2]);
      expect(_audioPort(offer), isPositive);
    });

    test('delete releases the ports and forgets the call', () async {
      await connect();
      expect(pool.inUse, 2);

      final res = await client.deleteCall('c1');

      expect(res.deleted, ['c1']);
      expect(pool.inUse, 0);
      expect((await client.deleteCall('c1')).deleted, isEmpty);
      await expectLater(
        client.getCall('c1'),
        throwsA(isA<RtpengineException>()),
      );
    });
  });

  group('through MediaAnchor, as pabx_server uses it', () {
    late BodyRewriter rewrite;

    setUp(() {
      rewrite = MediaAnchor(
        client: client,
        defaultFlags: const OfferAnswerFlags(
          replaceOrigin: true,
          replaceSessionConnection: true,
        ),
      ).asBodyRewriter(
        fromTagFor: (_, __) => 'a-leg',
        toTagFor: (_, __) => 'b-leg',
      );
    });

    Future<String> body(String sdp, BodyPhase phase) async => utf8.decode(
          await rewrite(_b(sdp), 'application/sdp', 'c1', phase),
        );

    test('hold re-INVITEs from either side keep media flowing', () async {
      final toBob = _audioPort(
        await body(_sdp('alice', alice.port), BodyPhase.aOfferToB),
      );
      final toAlice = _audioPort(
        await body(_sdp('bob', bob.port), BodyPhase.bAnswerToA),
      );

      // alice holds; bob answers (phases name the sender: sip_b2bua
      // 92bd3bd). Then bob holds and alice answers.
      for (final (offerPhase, answerPhase, offerer, answerer) in [
        (BodyPhase.aReinviteToB, BodyPhase.bReinviteToA, alice, bob),
        (BodyPhase.bReinviteToA, BodyPhase.aReinviteToB, bob, alice),
      ]) {
        final o = await body(
          _sdp('x', offerer.port, direction: 'sendonly'),
          offerPhase,
        );
        final a = await body(
          _sdp('y', answerer.port, direction: 'recvonly'),
          answerPhase,
        );
        expect({_audioPort(o), _audioPort(a)}, {toAlice, toBob},
            reason: 'ports stay the same through re-INVITEs');
      }

      final atBob = bob.next();
      alice.send([7], toAlice);
      expect((await atBob).data, [7]);
      final atAlice = alice.next();
      bob.send([8], toBob);
      expect((await atAlice).data, [8]);
    });
  });

  group('media timeout', () {
    test('reports an answered call whose media stopped, once', () async {
      final timeouts = <String>[];
      engine.mediaTimeouts.listen(timeouts.add);
      final (_, answer) = await connect();
      final atBob = bob.next();
      alice.send([1], _audioPort(answer));
      await atBob;

      now = now.add(const Duration(seconds: 29));
      engine.checkTimeouts();
      expect(timeouts, isEmpty);
      now = now.add(const Duration(seconds: 2));
      engine.checkTimeouts();
      engine.checkTimeouts();
      await Future<void>.delayed(Duration.zero);

      expect(timeouts, ['c1']);
    });

    test('counts from the answer when no media ever arrives', () async {
      final timeouts = <String>[];
      engine.mediaTimeouts.listen(timeouts.add);
      await client.offer(
        OfferRequest(callId: 'c1', fromTag: 'a-leg', sdp: _sdp('a', 4000)),
      );
      now = now.add(const Duration(minutes: 5));
      engine.checkTimeouts();
      await Future<void>.delayed(Duration.zero);
      expect(timeouts, isEmpty, reason: 'still ringing');

      await client.answer(
        AnswerRequest(
          callId: 'c1',
          fromTag: 'a-leg',
          toTag: 'b-leg',
          sdp: _sdp('b', 4002),
        ),
      );
      now = now.add(const Duration(seconds: 31));
      engine.checkTimeouts();
      await Future<void>.delayed(Duration.zero);
      expect(timeouts, ['c1']);
    });

    test('ignores calls on hold', () async {
      final timeouts = <String>[];
      engine.mediaTimeouts.listen(timeouts.add);
      await connect();
      await client.offer(
        OfferRequest(
          callId: 'c1',
          fromTag: 'a-leg',
          sdp: _sdp('alice', alice.port, direction: 'sendonly'),
        ),
      );

      now = now.add(const Duration(minutes: 10));
      engine.checkTimeouts();
      await Future<void>.delayed(Duration.zero);

      expect(timeouts, isEmpty);
    });
  });

  test('refuses what it cannot do with 501', () async {
    await expectLater(
      client.offer(
        OfferRequest(
          callId: 'c1',
          fromTag: 'a-leg',
          sdp: _sdp('a', 4000),
          flags: const OfferAnswerFlags(iceLite: true),
        ),
      ),
      throwsA(
          isA<RtpengineException>().having((e) => e.statusCode, 'code', 501)),
    );
    await connect(callId: 'c2');
    await expectLater(
      client.blockDtmf(callId: 'c2', tag: 'a-leg'),
      throwsA(
          isA<RtpengineException>().having((e) => e.statusCode, 'code', 501)),
    );
    expect(await client.ping(), 'pong');
  });
}
