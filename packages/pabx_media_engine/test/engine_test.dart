@Tags(['loopback'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:dart_quiche/dart_quiche.dart'
    show EcdsaCert, generateSelfSignedP256Cert;
import 'package:dart_quiche/roq.dart';
import 'package:media_codecs/media_codecs.dart';
import 'package:pabx_media/pabx_media.dart';
import 'package:pabx_media_engine/pabx_media_engine.dart';
import 'package:pabx_rtp/pabx_rtp.dart';
import 'package:pabx_testkit/pabx_testkit.dart';
import 'package:pabx_webrtc/pabx_webrtc.dart';
// ignore: implementation_imports
import 'package:pure_dart_webrtc/src/dtls/client/dtls_client.dart';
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

const _videoLine = 'm=video %d RTP/%s 96\r\na=rtpmap:96 VP8/90000\r\n';

/// [frames] of test video from [sender] at [from] to the engine's [port];
/// returns what [at] decoded ([protect] / [unprotect]: SRTP on the way).
Future<VideoReceiver> _video(
  _Phone from,
  int port,
  _Phone at, {
  int frames = 20,
  Uint8List Function(Uint8List)? protect,
  Uint8List? Function(Uint8List)? unprotect,
}) async {
  final sender = VideoSender(keyframeInterval: 10);
  final receiver = VideoReceiver(payloadType: 96);
  final sub = at._rx.stream.listen(
    (d) {
      final p = unprotect == null ? d.data : unprotect(d.data);
      if (p != null) receiver.push(p);
    },
  );
  for (var i = 0; i < frames; i++) {
    for (final p in sender.packets()) {
      from.send(protect == null ? p : protect(p), port);
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  await Future<void>.delayed(const Duration(milliseconds: 200));
  await sub.cancel();
  sender.close();
  receiver.close();
  return receiver;
}

Uint8List _b(String s) => Uint8List.fromList(utf8.encode(s));

late Future<void> Function(Uint8List) sendFromBrowser;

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

    test('VP8 video both ways arrives whole and moving', () async {
      final aliceCam = await _Phone.bind();
      final bobCam = await _Phone.bind();
      addTearDown(aliceCam.close);
      addTearDown(bobCam.close);
      final offer = await client.offer(OfferRequest(
        callId: 'c1',
        fromTag: 'a-leg',
        sdp: _sdp('alice', alice.port) +
            _videoLine
                .replaceFirst('%d', '${aliceCam.port}')
                .replaceFirst('%s', 'AVP'),
      ));
      final answer = await client.answer(AnswerRequest(
        callId: 'c1',
        fromTag: 'a-leg',
        toTag: 'b-leg',
        sdp: _sdp('bob', bob.port) +
            _videoLine
                .replaceFirst('%d', '${bobCam.port}')
                .replaceFirst('%s', 'AVP'),
      ));
      final toBob = parseSdpMedia(offer.sdp)[1].port;
      final toAlice = parseSdpMedia(answer.sdp)[1].port;

      final atBob = await _video(aliceCam, toAlice, bobCam);
      final atAlice = await _video(bobCam, toBob, aliceCam);
      for (final r in [atBob, atAlice]) {
        expect(r.numbers, [for (var i = 0; i < 20; i++) i]);
        expect(r.sawMovingPictures(), isTrue, reason: 'PSNR ${r.minPsnr}');
      }
    });

    test(
        'reports RFC 4733 digits once each, from either party, still '
        'relayed', () async {
      final (offer, answer) = await connect();
      final toBob = _audioPort(offer);
      final toAlice = _audioPort(answer);
      final digits = <MediaDtmf>[];
      final sub = engine.dtmf.listen(digits.add);
      addTearDown(sub.cancel);

      /// [digit] for 100 ms as phones send it: start, an update, three
      /// end packets, all with the event's start timestamp.
      Future<void> press(_Phone phone, int port, int event, int ts) async {
        var seq = 100;
        List<int> pkt(int duration, {bool end = false}) => [
              0x80, seq++ == 100 ? 0x80 | 101 : 101, 0, seq & 0xFF, //
              ts >> 24 & 0xFF, ts >> 16 & 0xFF, ts >> 8 & 0xFF, ts & 0xFF,
              0, 0, 0, 7, //
              event, (end ? 0x80 : 0) | 10, duration >> 8, duration & 0xFF,
            ];
        for (final p in [
          pkt(400),
          pkt(800, end: true),
          pkt(800, end: true),
          pkt(800, end: true),
        ]) {
          phone.send(p, port);
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
      }

      final relayed = bob.next();
      await press(alice, toAlice, 5, 8000);
      expect((await relayed).data[12], 5, reason: 'bob still gets it');
      await press(bob, toBob, 11, 16000); // '#'
      await Future<void>.delayed(const Duration(milliseconds: 100));

      expect(digits.map((d) => (d.callId, d.caller, d.digit)),
          [('c1', true, '5'), ('c1', false, '#')]);
      expect(digits.first.duration, const Duration(milliseconds: 100));
    });

    test(
        'hears tones in the audio of parties without telephone-event, '
        'not when it is negotiated', () async {
      final digits = <MediaDtmf>[];
      final sub = engine.dtmf.listen(digits.add);
      addTearDown(sub.cancel);
      String pcmuOnly(String user, int port) => _sdp(user, port)
          .replaceAll(' 0 101', ' 0')
          .replaceAll('a=rtpmap:101 telephone-event/8000\r\n', '');
      const tones = {'7': (852, 1209), '0': (941, 1336)};
      final ulaw = G711Encoder(law: G711Law.uLaw);
      var seq = 0;
      var ts = 0;
      Future<void> key(_Phone phone, int port, String digit) async {
        for (var f = 0; f < 7; f++) {
          final pcm = Int16List(160);
          if (f < 4) {
            final (low, high) = tones[digit]!;
            for (var i = 0; i < 160; i++) {
              final t = (ts + i) / 8000;
              pcm[i] =
                  (6000 * sin(2 * pi * low * t) + 6000 * sin(2 * pi * high * t))
                      .round();
            }
          }
          phone.send([
            0x80, 0, seq >> 8 & 0xFF, seq & 0xFF, //
            ts >> 24 & 0xFF, ts >> 16 & 0xFF, ts >> 8 & 0xFF, ts & 0xFF,
            0, 0, 0, 9,
            ...ulaw.encode(pcm),
          ], port);
          seq++;
          ts += 160;
          await Future<void>.delayed(const Duration(milliseconds: 2));
        }
      }

      final offer = await client.offer(OfferRequest(
        callId: 'c1',
        fromTag: 'a-leg',
        sdp: pcmuOnly('alice', alice.port),
      ));
      final answer = await client.answer(AnswerRequest(
        callId: 'c1',
        fromTag: 'a-leg',
        toTag: 'b-leg',
        sdp: pcmuOnly('bob', bob.port),
      ));
      await key(alice, _audioPort(answer.sdp), '7');
      await key(bob, _audioPort(offer.sdp), '0');
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(digits.map((d) => (d.caller, d.digit, d.inband)),
          [(true, '7', true), (false, '0', true)]);
      expect(digits.first.duration.inMilliseconds, closeTo(80, 30));

      digits.clear();
      final (offer2, answer2) = await connect(callId: 'c2');
      await key(alice, _audioPort(answer2), '7');
      await key(bob, _audioPort(offer2), '0');
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(digits, isEmpty, reason: 'telephone-event negotiated');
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

  group('codec translation', () {
    final policy = <bool, List<AudioCodec>?>{};

    setUp(() async {
      await engine.close();
      policy.clear();
      engine = InProcessMediaEngine(
        pool: pool,
        advertisedAddress: InternetAddress('192.0.2.10'),
        clock: () => now,
        codecPolicy: (_, {required caller}) => policy[caller],
      );
      client = RtpengineClient(transport: engine);
    });

    String sdp(String user, int port, List<int> pts, {String extra = ''}) =>
        'v=0\r\no=$user 1 1 IN IP4 127.0.0.1\r\ns=-\r\n'
        'c=IN IP4 127.0.0.1\r\nt=0 0\r\n'
        'm=audio $port RTP/AVP ${[...pts, 101].join(' ')}\r\n'
        '${[
          for (final pt in pts)
            'a=rtpmap:$pt ${AudioCodec.values.firstWhere((c) => c.payloadType == pt).rtpmap}\r\n',
        ].join()}'
        'a=rtpmap:101 telephone-event/8000\r\na=fmtp:101 0-15\r\n'
        '$extra';

    Future<(String, String)> call(List<int> alicePts, List<int> bobPts,
        {String extra = ''}) async {
      final offer = await client.offer(
        OfferRequest(
          callId: 'c1',
          fromTag: 'a-leg',
          sdp: sdp('alice', alice.port, alicePts, extra: extra),
        ),
      );
      final answer = await client.answer(
        AnswerRequest(
          callId: 'c1',
          fromTag: 'a-leg',
          toTag: 'b-leg',
          sdp: sdp('bob', bob.port, bobPts, extra: extra),
        ),
      );
      return (offer.sdp, answer.sdp);
    }

    List<int> pts(String sdp) => sdpFormats(sdp, 0).payloadTypes;

    Uint8List rtp(int pt, List<int> payload) => Uint8List.fromList(
        [0x80, pt, 0, 1, 0, 0, 0, 160, 1, 2, 3, 4, ...payload]);

    test('a shared codec is used without translation', () async {
      policy[false] = [AudioCodec.pcma];
      final (offer, answer) = await call([0, 8], [8]);

      expect(pts(offer), [8, 101], reason: 'bob may only use PCMA');
      expect(pts(answer), [8, 101]);
      final atBob = bob.next();
      alice.send(rtp(8, [1, 2, 3]), parseSdpMedia(answer).first.port);
      expect((await atBob).data.sublist(12), [1, 2, 3], reason: 'untouched');
    });

    test('different codecs are translated both ways, DTMF mapped', () async {
      policy[false] = [AudioCodec.pcma];
      final (offer, answer) = await call([0], [8]);

      expect(pts(offer), [8, 101]);
      expect(offer, contains('a=rtpmap:8 PCMA/8000'));
      expect(pts(answer), [0, 101], reason: 'alice keeps PCMU');
      expect(answer, contains('a=rtpmap:0 PCMU/8000'));
      expect(answer, isNot(contains('PCMA')));

      final toAlicePort = parseSdpMedia(answer).first.port;
      final toBobPort = parseSdpMedia(offer).first.port;
      final tone = Int16List.fromList([
        for (var i = 0; i < 160; i++) (i.isEven ? 6000 : -6000),
      ]);
      final atBob = bob.next();
      alice.send(rtp(0, G711Encoder().encode(tone)), toAlicePort);
      final translated = await atBob;
      expect(translated.data[1], 8);
      expect(
        G711Decoder(law: G711Law.aLaw).decode(translated.data.sublist(12))[1],
        // A-law steps are 256 wide here, plus the µ-law error.
        closeTo(-6000, 400),
      );

      final atAlice = alice.next();
      bob.send(rtp(8, G711Encoder(law: G711Law.aLaw).encode(tone)), toBobPort);
      expect((await atAlice).data[1], 0);

      final dtmf = bob.next();
      alice.send(rtp(101, [1, 0x0A, 0, 160]), toAlicePort);
      expect((await dtmf).data.sublist(12), [1, 0x0A, 0, 160]);
      final detail = (await client.getCall('c1')).legStats;
      expect(detail.keys, unorderedEquals(['a-leg', 'b-leg']));
    });

    // A browser's audio formats (Firefox numbering): Opus at 109 and
    // telephone-event at both clocks.
    String opusSdp(String user, int port) =>
        'v=0\r\no=$user 1 1 IN IP4 127.0.0.1\r\ns=-\r\n'
        'c=IN IP4 127.0.0.1\r\nt=0 0\r\n'
        'm=audio $port RTP/AVP 109 0 110 126\r\n'
        'a=rtpmap:109 opus/48000/2\r\na=fmtp:109 useinbandfec=1\r\n'
        'a=rtpmap:0 PCMU/8000\r\n'
        'a=rtpmap:110 telephone-event/48000\r\na=fmtp:110 0-15\r\n'
        'a=rtpmap:126 telephone-event/8000\r\na=fmtp:126 0-15\r\n';
    String pcmuSdp(String user, int port) =>
        'v=0\r\no=$user 1 1 IN IP4 127.0.0.1\r\ns=-\r\n'
        'c=IN IP4 127.0.0.1\r\nt=0 0\r\n'
        'm=audio $port RTP/AVP 0 126\r\n'
        'a=rtpmap:0 PCMU/8000\r\n'
        'a=rtpmap:126 telephone-event/8000\r\na=fmtp:126 0-15\r\n';
    Uint8List rtpAt(int pt, int seq, int ts, List<int> payload) {
      final p = Uint8List(12 + payload.length)
        ..[0] = 0x80
        ..[1] = pt
        ..setRange(12, 12 + payload.length, payload);
      ByteData.sublistView(p)
        ..setUint16(2, seq)
        ..setUint32(4, ts)
        ..setUint32(8, 0x0B0E);
      return p;
    }

    double rms(Int16List pcm) => sqrt(
          pcm.fold<double>(0, (s, v) => s + v * v) / pcm.length,
        );

    test(
        'an Opus caller kept on Opus talks to a G.711 phone: its payload '
        'types, timestamps and DTMF clock', () async {
      policy[true] = [AudioCodec.opus];
      policy[false] = [AudioCodec.pcmu];
      final offer = (await client.offer(OfferRequest(
              callId: 'c1',
              fromTag: 'a-leg',
              sdp: opusSdp('alice', alice.port))))
          .sdp;
      expect(pts(offer), [0, 126], reason: 'PCMU, DTMF at 8 kHz');
      expect(offer, isNot(contains('opus')));
      expect(offer, isNot(contains('telephone-event/48000')));
      final answer = (await client.answer(AnswerRequest(
              callId: 'c1',
              fromTag: 'a-leg',
              toTag: 'b-leg',
              sdp: pcmuSdp('bob', bob.port))))
          .sdp;
      expect(pts(answer), [109, 110], reason: "alice's own numbers");
      expect(answer, contains('a=rtpmap:109 opus/48000/2'));
      expect(answer, contains('a=fmtp:109 minptime=10;useinbandfec=1'));
      expect(answer, contains('a=rtpmap:110 telephone-event/48000'));
      expect(answer, isNot(contains('PCMU')));

      final toAlicePort = parseSdpMedia(answer).first.port;
      final toBobPort = parseSdpMedia(offer).first.port;
      final opusOut = OpusEncoder(sampleRate: 48000);
      final opusIn = OpusDecoder(sampleRate: 48000);
      final ulaw = G711Encoder();
      final unulaw = G711Decoder();
      var heardAtBob = 0.0, heardAtAlice = 0.0;
      for (var f = 0; f < 10; f++) {
        final atBob = bob.next();
        final tone48 = Int16List.fromList([
          for (var i = 0; i < 960; i++)
            (8000 * sin(2 * pi * 600 * (f * 960 + i) / 48000)).round(),
        ]);
        alice.send(rtpAt(109, f, 48000 + f * 960, opusOut.encode(tone48, 960)),
            toAlicePort);
        final b = (await atBob).data;
        expect(b[1] & 0x7F, 0);
        expect(ByteData.sublistView(b).getUint32(4), 48000 + f * 160);
        heardAtBob = rms(unulaw.decode(b.sublist(12)));

        final atAlice = alice.next();
        final tone8 = Int16List.fromList([
          for (var i = 0; i < 160; i++)
            (8000 * sin(2 * pi * 600 * (f * 160 + i) / 8000)).round(),
        ]);
        bob.send(rtpAt(0, f, 8000 + f * 160, ulaw.encode(tone8)), toBobPort);
        final a = (await atAlice).data;
        expect(a[1] & 0x7F, 109);
        expect(ByteData.sublistView(a).getUint32(4), 8000 + f * 960);
        heardAtAlice = rms(opusIn.decode(a.sublist(12)));
      }
      expect(heardAtBob, greaterThan(3000), reason: "alice's tone");
      expect(heardAtAlice, greaterThan(3000), reason: "bob's tone");

      // 100 ms of digit 5 at 48 kHz reaches bob as 100 ms at 8 kHz.
      final dtmf = bob.next();
      alice.send(
          rtpAt(110, 10, 48000 + 9600, [5, 0x0A, 0x12, 0xC0]), toAlicePort);
      final d = (await dtmf).data;
      expect(d[1] & 0x7F, 126);
      expect(ByteData.sublistView(d).getUint16(14), 800);
      final detail = jsonDecode(utf8.decode((await engine.request(
              const RtpengineRequest(method: 'GET', path: '/calls/c1')))
          .bodyBytes)) as Map<String, Object?>;
      expect(((detail['legStats']! as Map)['a-leg'] as Map)['codec'], 'OPUS');
    });

    test('a G.711 caller to an Opus-only callee: the engine offers Opus',
        () async {
      policy[false] = [AudioCodec.opus];
      final offer = (await client.offer(OfferRequest(
              callId: 'c1',
              fromTag: 'a-leg',
              sdp: pcmuSdp('alice', alice.port))))
          .sdp;
      expect(pts(offer), [111, 126]);
      expect(offer, contains('a=rtpmap:111 opus/48000/2'));
      expect(offer, contains('a=fmtp:111 minptime=10;useinbandfec=1'));
      // The callee answers with its own number for Opus (RFC 3264 lets it).
      final answer = (await client.answer(AnswerRequest(
              callId: 'c1',
              fromTag: 'a-leg',
              toTag: 'b-leg',
              sdp: opusSdp('bob', bob.port))))
          .sdp;
      expect(pts(answer), [0, 126]);
      final toBobPort = parseSdpMedia(offer).first.port;
      final atBob = bob.next();
      alice.send(rtpAt(0, 1, 160, G711Encoder().encode(Int16List(160))),
          parseSdpMedia(answer).first.port);
      expect((await atBob).data[1] & 0x7F, 109, reason: "bob's own number");
      final atAlice = alice.next();
      bob.send(
          rtpAt(109, 1, 960,
              OpusEncoder(sampleRate: 48000).encode(Int16List(960), 960)),
          toBobPort);
      expect((await atAlice).data[1] & 0x7F, 0);
    });

    test('never translates SRTP', () async {
      policy[false] = [AudioCodec.pcma];
      final (offer, _) = await call(
        [0],
        [0],
        extra: 'a=crypto:1 AES_CM_128_HMAC_SHA1_80 inline:abc\r\n',
      );

      expect(pts(offer), [0, 101], reason: 'left for the callee to refuse');
    });

    test("the caller's own list limits what it can use", () async {
      policy[true] = [AudioCodec.pcmu];
      final (offer, _) = await call([9, 0, 8], [0]);

      expect(pts(offer), [0, 101]);
      expect(offer, isNot(contains('G722')));
    });

    test('a translated call keeps each leg on its codec through hold',
        () async {
      policy[false] = [AudioCodec.g722];
      final (offer, answer) = await call([0], [9]);
      expect(pts(answer), [0, 101]);

      final hold = await client.offer(
        OfferRequest(
          callId: 'c1',
          fromTag: 'a-leg',
          sdp: sdp('alice', alice.port, [0], extra: 'a=sendonly\r\n'),
        ),
      );
      final held = await client.answer(
        AnswerRequest(
          callId: 'c1',
          fromTag: 'a-leg',
          toTag: 'b-leg',
          sdp: sdp('bob', bob.port, [9], extra: 'a=recvonly\r\n'),
        ),
      );

      expect(pts(hold.sdp), [9, 101]);
      expect(pts(held.sdp), [0, 101]);
      expect(
        parseSdpMedia(hold.sdp).first.port,
        parseSdpMedia(offer).first.port,
      );
    });
  });

  group('SRTP termination', () {
    final security = <bool, MediaSecurity?>{};
    final codecs = <bool, List<AudioCodec>?>{};
    const suite = SrtpSuite.aesCm128HmacSha1_80;

    setUp(() async {
      await engine.close();
      security.clear();
      codecs.clear();
      engine = InProcessMediaEngine(
        pool: pool,
        advertisedAddress: InternetAddress('192.0.2.10'),
        clock: () => now,
        codecPolicy: (_, {required caller}) => codecs[caller],
        srtpPolicy: (_, {required caller}) => security[caller],
      );
      client = RtpengineClient(transport: engine);
    });

    String sdp(String user, int port,
            {SrtpKeyMaterial? key, String pts = '0', String extra = ''}) =>
        'v=0\r\no=$user 1 1 IN IP4 127.0.0.1\r\ns=-\r\n'
        'c=IN IP4 127.0.0.1\r\nt=0 0\r\n'
        'm=audio $port RTP/${key == null ? 'AVP' : 'SAVP'} $pts\r\n'
        'a=rtpmap:0 PCMU/8000\r\n'
        '${key == null ? '' : 'a=crypto:1 ${suite.sdpName} inline:${key.inline}|2^31\r\n'}'
        '$extra';

    Future<String> offer(String sdp) async => (await client.offer(
          OfferRequest(callId: 'c1', fromTag: 'a-leg', sdp: sdp),
        ))
            .sdp;

    Future<String> answer(String sdp) async => (await client.answer(
          AnswerRequest(
              callId: 'c1', fromTag: 'a-leg', toTag: 'b-leg', sdp: sdp),
        ))
            .sdp;

    SrtpKeyMaterial engineKey(String sdp) {
      final c = sdpCryptos(sdp, 0).single;
      expect(c.suite, suite.sdpName);
      return SrtpKeyMaterial.fromInline(c.inlineKey)!;
    }

    Uint8List rtp(int seq, List<int> payload) => Uint8List.fromList(
        [0x80, 0, 0, seq, 0, 0, 0, 160, 1, 2, 3, 4, ...payload]);

    test('an RTP caller reaches an SRTP callee', () async {
      security[false] = MediaSecurity.srtp;
      final bobKey = SrtpKeyMaterial.random();
      final toBob = await offer(sdp('alice', alice.port));
      expect(toBob, contains('m=audio ${_audioPort(toBob)} RTP/SAVP 0'));
      final toAlice = await answer(sdp('bob', bob.port, key: bobKey));
      expect(toAlice, contains('RTP/AVP 0'));
      expect(toAlice, isNot(contains('a=crypto')));

      final bobReceives = SrtpContext(suite, engineKey(toBob));
      final atBob = bob.next();
      alice.send(rtp(1, [1, 2, 3]), _audioPort(toAlice));
      expect(bobReceives.unprotectRtp((await atBob).data), rtp(1, [1, 2, 3]));

      final atAlice = alice.next();
      bob.send(SrtpContext(suite, bobKey).protectRtp(rtp(5, [7])),
          _audioPort(toBob));
      expect((await atAlice).data, rtp(5, [7]));
    });

    test('VP8 video from an RTP caller to an SRTP callee and back', () async {
      security[false] = MediaSecurity.srtp;
      final aliceCam = await _Phone.bind();
      final bobCam = await _Phone.bind();
      addTearDown(aliceCam.close);
      addTearDown(bobCam.close);
      final bobAudioKey = SrtpKeyMaterial.random();
      final bobKey = SrtpKeyMaterial.random();
      String video(int port, SrtpKeyMaterial? key) =>
          _videoLine
              .replaceFirst('%d', '$port')
              .replaceFirst('%s', key == null ? 'AVP' : 'SAVP') +
          (key == null
              ? ''
              : 'a=crypto:1 ${suite.sdpName} inline:${key.inline}|2^31\r\n');
      final toBob =
          await offer(sdp('alice', alice.port) + video(aliceCam.port, null));
      expect(toBob, contains('RTP/SAVP 96'));
      final toAlice = await answer(
          sdp('bob', bob.port, key: bobAudioKey) + video(bobCam.port, bobKey));
      expect(toAlice, isNot(contains('a=crypto')));
      final engineVideoKey =
          SrtpKeyMaterial.fromInline(sdpCryptos(toBob, 1).single.inlineKey)!;

      final bobIn = SrtpContext(suite, engineVideoKey);
      final atBob = await _video(
        aliceCam,
        parseSdpMedia(toAlice)[1].port,
        bobCam,
        unprotect: bobIn.unprotectRtp,
      );
      final bobOut = SrtpContext(suite, bobKey);
      final atAlice = await _video(
        bobCam,
        parseSdpMedia(toBob)[1].port,
        aliceCam,
        protect: bobOut.protectRtp,
      );
      for (final r in [atBob, atAlice]) {
        expect(r.numbers, [for (var i = 0; i < 20; i++) i]);
        expect(r.sawMovingPictures(), isTrue, reason: 'PSNR ${r.minPsnr}');
      }
    });

    test('an SRTP caller reaches an RTP callee', () async {
      security[false] = MediaSecurity.rtp;
      final aliceKey = SrtpKeyMaterial.random();
      final toBob = await offer(sdp('alice', alice.port, key: aliceKey));
      expect(toBob, contains('RTP/AVP 0'));
      expect(toBob, isNot(contains('a=crypto')));
      final toAlice = await answer(sdp('bob', bob.port));
      expect(toAlice, contains('RTP/SAVP 0'));
      expect(toAlice, contains('a=crypto:1 '), reason: 'the offered tag');

      final atBob = bob.next();
      alice.send(SrtpContext(suite, aliceKey).protectRtp(rtp(1, [4])),
          _audioPort(toAlice));
      expect((await atBob).data, rtp(1, [4]));

      final atAlice = alice.next();
      bob.send(rtp(2, [5, 6]), _audioPort(toBob));
      expect(
        SrtpContext(suite, engineKey(toAlice)).unprotectRtp(
          (await atAlice).data,
        ),
        rtp(2, [5, 6]),
      );
    });

    test('converts an early answer (183) and the 200 alike', () async {
      security[false] = MediaSecurity.rtp;
      final aliceKey = SrtpKeyMaterial.random();
      final toBob = await offer(sdp('alice', alice.port, key: aliceKey));
      final early = await answer(sdp('bob', bob.port));
      final ok = await answer(sdp('bob', bob.port));

      for (final toAlice in [early, ok]) {
        expect(toAlice, contains('RTP/SAVP 0'));
        expect(engineKey(toAlice), engineKey(early));
      }

      final atAlice = alice.next();
      bob.send(rtp(3, [8]), _audioPort(toBob));
      expect(
        SrtpContext(suite, engineKey(ok)).unprotectRtp((await atAlice).data),
        rtp(3, [8]),
      );
    });

    test('an SRTP callee answering twice keeps one key', () async {
      security[false] = MediaSecurity.srtp;
      final bobKey = SrtpKeyMaterial.random();
      final toBob = await offer(sdp('alice', alice.port));
      for (var i = 0; i < 2; i++) {
        final toAlice = await answer(sdp('bob', bob.port, key: bobKey));
        expect(toAlice, isNot(contains('a=crypto')));
      }
      final atAlice = alice.next();
      bob.send(SrtpContext(suite, bobKey).protectRtp(rtp(9, [1])),
          _audioPort(toBob));
      expect((await atAlice).data, rtp(9, [1]));
    });

    test('keeps its keys through a re-INVITE', () async {
      security[false] = MediaSecurity.srtp;
      final bobKey = SrtpKeyMaterial.random();
      final first = await offer(sdp('alice', alice.port));
      await answer(sdp('bob', bob.port, key: bobKey));
      final again = await offer(
        sdp('alice', alice.port, extra: 'a=sendonly\r\n'),
      );
      expect(engineKey(again), engineKey(first));
    });

    test('leaves SRTP on both sides end to end', () async {
      final aliceKey = SrtpKeyMaterial.random();
      final toBob = await offer(sdp('alice', alice.port, key: aliceKey));
      expect(engineKey(toBob), aliceKey);
    });

    test('a terminated stream can be transcoded', () async {
      security[false] = MediaSecurity.srtp;
      codecs[false] = [AudioCodec.pcma];
      final toBob = await offer(sdp('alice', alice.port));
      expect(sdpFormats(toBob, 0).payloadTypes, [8]);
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

  group('WebRTC (DTLS-SRTP)', () {
    final security = <bool, MediaSecurity?>{};
    const suite = SrtpSuite.aesCm128HmacSha1_80;

    setUp(() async {
      await engine.close();
      security.clear();
      engine = InProcessMediaEngine(
        pool: pool,
        advertisedAddress: InternetAddress('192.0.2.10'),
        clock: () => now,
        srtpPolicy: (_, {required caller}) => security[caller],
      );
      client = RtpengineClient(transport: engine);
    });

    /// A browser's SDP: Chrome-like, its address hidden (mDNS candidate,
    /// c=0.0.0.0), so the engine finds it by its packets.
    String browserSdp(DtlsIdentity id,
            {String setup = 'actpass', String ufrag = 'brws'}) =>
        'v=0\r\no=- 46117 2 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\n'
        'a=group:BUNDLE 0\r\na=extmap-allow-mixed\r\n'
        'a=msid-semantic: WMS stream\r\n'
        'm=audio 9 UDP/TLS/RTP/SAVPF 111 0 101\r\n'
        'c=IN IP4 0.0.0.0\r\na=rtcp:9 IN IP4 0.0.0.0\r\n'
        'a=candidate:1 1 udp 2113937151 1f3d.local 50000 typ host\r\n'
        'a=ice-ufrag:$ufrag\r\na=ice-pwd:browserpasswordbrowserpw\r\n'
        'a=ice-options:trickle\r\n'
        'a=fingerprint:${id.fingerprint}\r\na=setup:$setup\r\n'
        'a=mid:0\r\n'
        'a=extmap:1 urn:ietf:params:rtp-hdrext:ssrc-audio-level\r\n'
        'a=sendrecv\r\na=msid:stream track\r\na=rtcp-mux\r\n'
        'a=rtpmap:111 opus/48000/2\r\na=rtcp-fb:111 transport-cc\r\n'
        'a=rtpmap:0 PCMU/8000\r\na=rtpmap:101 telephone-event/8000\r\n'
        'a=ssrc:1001 cname:browser\r\n';

    String phoneSdp(String user, int port, {SrtpKeyMaterial? key}) =>
        'v=0\r\no=$user 1 1 IN IP4 127.0.0.1\r\ns=-\r\n'
        'c=IN IP4 127.0.0.1\r\nt=0 0\r\n'
        'm=audio $port RTP/${key == null ? 'AVP' : 'SAVP'} 0 101\r\n'
        'a=rtpmap:0 PCMU/8000\r\na=rtpmap:101 telephone-event/8000\r\n'
        '${key == null ? '' : 'a=crypto:1 ${suite.sdpName} inline:${key.inline}\r\n'}';

    String? attr(String sdp, String name) =>
        RegExp('^a=$name:(.*)\$', multiLine: true)
            .firstMatch(sdp.replaceAll('\r', ''))?[1];

    Uint8List rtp(int seq, List<int> payload) => Uint8List.fromList(
        [0x80, 0, 0, seq, 0, 0, 0, 160, 1, 2, 3, 4, ...payload]);

    /// Connects a browser holding [id] to the engine port in [toBrowser];
    /// returns its SRTP (out, in) and what it receives.
    Future<(SrtpContext, SrtpContext, StreamController<Uint8List>)> dial(
      DtlsIdentity id,
      String toBrowser,
    ) async {
      final dtls = DtlsClient(
        _lo,
        _audioPort(toBrowser),
        certificate: id.certificate,
        // ICE first, as a browser does: the engine takes DTLS only from an
        // address that passed a check.
        beforeHandshake: (s) async {
          final check = Stun.build(
            Stun.bindingRequest,
            Uint8List(12)..[11] = 1,
            [
              (
                Stun.username,
                Uint8List.fromList(
                    utf8.encode('${attr(toBrowser, 'ice-ufrag')}:brws')),
              ),
              (Stun.useCandidate, Uint8List(0)),
            ],
            key: attr(toBrowser, 'ice-pwd'),
          );
          while (s.send(check, _lo, _audioPort(toBrowser)) == 0) {
            await Future<void>.delayed(const Duration(milliseconds: 2));
          }
          await Future<void>.delayed(const Duration(milliseconds: 50));
        },
      );
      addTearDown(dtls.close);
      await dtls.connect().timeout(const Duration(seconds: 20));
      final got = StreamController<Uint8List>.broadcast();
      dtls.onApplicationDatagram = (d) => got.add(d.data);
      expect(dtls.srtpProfile, 0x0001);
      final m = dtls.exportKeyingMaterial(60);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      Future<void> send(Uint8List d) async {
        while (dtls.socket.send(d, _lo, _audioPort(toBrowser)) == 0) {
          await Future<void>.delayed(const Duration(milliseconds: 2));
        }
      }

      sendFromBrowser = send;
      return (
        SrtpContext(
            suite, SrtpKeyMaterial(m.sublist(0, 16), m.sublist(32, 46))),
        SrtpContext(
            suite, SrtpKeyMaterial(m.sublist(16, 32), m.sublist(46, 60))),
        got,
      );
    }

    test(
        'a browser offering audio and video BUNDLEd gets a transport per '
        'stream', () async {
      final browser = DtlsIdentity();
      final bundled = browserSdp(browser)
          .replaceFirst('a=group:BUNDLE 0', 'a=group:BUNDLE 0 1');
      final offer = '$bundled'
          'm=video 9 UDP/TLS/RTP/SAVPF 96\r\nc=IN IP4 0.0.0.0\r\n'
          'a=ice-ufrag:brws\r\na=ice-pwd:browserpasswordbrowserpw\r\n'
          'a=fingerprint:${browser.fingerprint}\r\na=setup:actpass\r\n'
          'a=mid:1\r\na=sendrecv\r\na=rtcp-mux\r\n'
          'a=rtpmap:96 VP8/90000\r\n';
      final toBob = (await client
              .offer(OfferRequest(callId: 'c1', fromTag: 'a-leg', sdp: offer)))
          .sdp;
      expect(toBob, contains(' RTP/AVP 96\r\n'));
      final toBrowser = (await client.answer(AnswerRequest(
              callId: 'c1',
              fromTag: 'a-leg',
              toTag: 'b-leg',
              sdp: '${phoneSdp('bob', bob.port)}'
                  'm=video ${bob.port + 2} RTP/AVP 96\r\n'
                  'a=rtpmap:96 VP8/90000\r\n')))
          .sdp;
      final media = parseSdpMedia(toBrowser);
      expect(media.map((m) => m.kind), ['audio', 'video']);
      expect(media[1].port, isNot(media[0].port));
      expect(attr(toBrowser, 'group'), isNull,
          reason: 'bundled, the browser would send video to the audio leg');
      expect(RegExp('a=mid:').allMatches(toBrowser), hasLength(2));
    });

    test('a browser calls a phone: neither sees the other transport', () async {
      final browser = DtlsIdentity();
      final toBob = (await client.offer(OfferRequest(
              callId: 'c1', fromTag: 'a-leg', sdp: browserSdp(browser))))
          .sdp;
      expect(toBob, contains(' RTP/AVP 111 0 101\r\n'));
      for (final a in [
        'ice-', 'candidate', 'fingerprint', 'setup', 'mid', 'group', //
        'rtcp-mux', 'extmap', 'msid', 'ssrc', 'rtcp-fb',
      ]) {
        expect(toBob, isNot(contains('a=$a')), reason: a);
      }
      final toBrowser = (await client.answer(AnswerRequest(
              callId: 'c1',
              fromTag: 'a-leg',
              toTag: 'b-leg',
              sdp: phoneSdp('bob', bob.port))))
          .sdp;
      final port = _audioPort(toBrowser);
      expect(toBrowser, contains('m=audio $port UDP/TLS/RTP/SAVPF 0 101'));
      expect(attr(toBrowser, 'fingerprint'), engine.dtlsIdentity.fingerprint);
      expect(attr(toBrowser, 'setup'), 'passive');
      expect(attr(toBrowser, 'mid'), '0');
      expect(attr(toBrowser, 'group'), 'BUNDLE 0');
      expect(toBrowser, contains('a=ice-lite\r\n'));
      expect(toBrowser, contains('a=rtcp-mux\r\n'));
      expect(attr(toBrowser, 'candidate'),
          '1 1 UDP 2130706431 192.0.2.10 $port typ host');
      expect(attr(toBrowser, 'ice-pwd'), hasLength(24));

      final (out, into, got) = await dial(browser, toBrowser);
      final atBob = bob.next();
      await sendFromBrowser(out.protectRtp(rtp(1, [1, 2])));
      expect((await atBob).data, rtp(1, [1, 2]));
      final atBrowser = got.stream.first.timeout(const Duration(seconds: 2));
      bob.send(rtp(2, [3]), _audioPort(toBob));
      expect(into.unprotectRtp(await atBrowser), rtp(2, [3]));

      final call = jsonDecode(utf8.decode((await engine.request(
              const RtpengineRequest(method: 'GET', path: '/calls/c1')))
          .bodyBytes)) as Map<String, Object?>;
      final stats = (call['legStats']! as Map)['a-leg'] as Map;
      expect(stats['dtlsConnected'], isTrue);
      expect(stats['srtp'], isTrue);

      // The browser restarts ICE (a new network): the engine answers with
      // new credentials of its own; DTLS and media carry on.
      Future<String> reoffer(String ufrag) async {
        await client.offer(OfferRequest(
            callId: 'c1',
            fromTag: 'a-leg',
            sdp: browserSdp(browser, ufrag: ufrag)));
        return (await client.answer(AnswerRequest(
                callId: 'c1',
                fromTag: 'a-leg',
                toTag: 'b-leg',
                sdp: phoneSdp('bob', bob.port))))
            .sdp;
      }

      final same = await reoffer('brws');
      expect(attr(same, 'ice-ufrag'), attr(toBrowser, 'ice-ufrag'));
      final restarted = await reoffer('brws2');
      expect(attr(restarted, 'ice-ufrag'), isNot(attr(toBrowser, 'ice-ufrag')));
      expect(attr(restarted, 'ice-pwd'), isNot(attr(toBrowser, 'ice-pwd')));
      expect(_audioPort(restarted), _audioPort(toBrowser));
      final atBob2 = bob.next();
      await sendFromBrowser(out.protectRtp(rtp(3, [4])));
      expect((await atBob2).data, rtp(3, [4]));
    });

    test('a phone calls a browser (policy dtls)', () async {
      security[false] = MediaSecurity.dtls;
      final browser = DtlsIdentity();
      final toBrowser = (await client.offer(OfferRequest(
              callId: 'c1',
              fromTag: 'a-leg',
              sdp: phoneSdp('alice', alice.port))))
          .sdp;
      expect(toBrowser, contains(' UDP/TLS/RTP/SAVPF 0 101\r\n'));
      expect(attr(toBrowser, 'setup'), 'actpass');
      expect(attr(toBrowser, 'mid'), '0');
      expect(toBrowser, contains('a=ice-lite'));
      final toAlice = (await client.answer(AnswerRequest(
              callId: 'c1',
              fromTag: 'a-leg',
              toTag: 'b-leg',
              sdp: browserSdp(browser, setup: 'active'))))
          .sdp;
      expect(toAlice, contains(' RTP/AVP 111 0 101\r\n'));
      expect(toAlice, isNot(contains('a=fingerprint')));
      expect(toAlice, isNot(contains('a=ice-')));

      final (out, into, got) = await dial(browser, toBrowser);
      final atAlice = alice.next();
      await sendFromBrowser(out.protectRtp(rtp(1, [9])));
      expect((await atAlice).data, rtp(1, [9]));
      final atBrowser = got.stream.first.timeout(const Duration(seconds: 2));
      alice.send(rtp(2, [8]), _audioPort(toAlice));
      expect(into.unprotectRtp(await atBrowser), rtp(2, [8]));
    });

    test('an SDES phone and a browser', () async {
      security[false] = MediaSecurity.dtls;
      final browser = DtlsIdentity();
      final aliceKey = SrtpKeyMaterial.random();
      final toBrowser = (await client.offer(OfferRequest(
              callId: 'c1',
              fromTag: 'a-leg',
              sdp: phoneSdp('alice', alice.port, key: aliceKey))))
          .sdp;
      expect(toBrowser, contains(' UDP/TLS/RTP/SAVPF 0 101\r\n'));
      expect(toBrowser, isNot(contains('a=crypto')));
      final toAlice = (await client.answer(AnswerRequest(
              callId: 'c1',
              fromTag: 'a-leg',
              toTag: 'b-leg',
              sdp: browserSdp(browser, setup: 'active'))))
          .sdp;
      expect(toAlice, contains(' RTP/SAVP 111 0 101\r\n'));
      final engineKey =
          SrtpKeyMaterial.fromInline(sdpCryptos(toAlice, 0).single.inlineKey)!;

      final (out, into, got) = await dial(browser, toBrowser);
      final atAlice = alice.next();
      await sendFromBrowser(out.protectRtp(rtp(1, [7])));
      expect(SrtpContext(suite, engineKey).unprotectRtp((await atAlice).data),
          rtp(1, [7]));
      final atBrowser = got.stream.first.timeout(const Duration(seconds: 2));
      alice.send(SrtpContext(suite, aliceKey).protectRtp(rtp(2, [6])),
          _audioPort(toAlice));
      expect(into.unprotectRtp(await atBrowser), rtp(2, [6]));
    });

    test('a browser that wants the engine as DTLS client: 501', () async {
      final r = await engine.request(RtpengineRequest(
        method: 'POST',
        path: '/calls/c1/offer',
        body: {
          'fromTag': 'a-leg',
          'sdp': browserSdp(DtlsIdentity(), setup: 'passive'),
        },
      ));
      expect(r.statusCode, 501);
    });
  });

  group('RTP over QUIC', () {
    final security = <bool, MediaSecurity?>{};
    final phoneCert = generateSelfSignedP256Cert();

    setUp(() async {
      await engine.close();
      security.clear();
      engine = InProcessMediaEngine(
        pool: pool,
        advertisedAddress: InternetAddress('192.0.2.10'),
        clock: () => now,
        srtpPolicy: (_, {required caller}) => security[caller],
      );
      client = RtpengineClient(transport: engine);
    });

    /// A RoQ phone's SDP (draft-dawkins-avtcore-sdp-rtp-quic): it dials
    /// the engine (active), so its own port is the discard port.
    String roqSdp(
      String user, {
      String setup = 'active',
      String proto = 'QUIC/RTP/AVP',
      EcdsaCert? cert,
      bool fingerprint = true,
      bool video = false,
    }) =>
        'v=0\r\no=$user 1 1 IN IP4 127.0.0.1\r\ns=-\r\n'
        'c=IN IP4 127.0.0.1\r\nt=0 0\r\n'
        'm=audio 9 $proto 0 101\r\n'
        'a=rtpmap:0 PCMU/8000\r\na=rtpmap:101 telephone-event/8000\r\n'
        'a=setup:$setup\r\na=connection:new\r\na=rtcp-mux\r\n'
        '${fingerprint ? 'a=fingerprint:${roqFingerprint(cert ?? phoneCert)}\r\n' : ''}'
        '${video ? 'm=video 9 $proto 96\r\na=rtpmap:96 VP8/90000\r\n'
            'a=setup:$setup\r\na=connection:existing\r\na=rtcp-mux\r\n'
            '${fingerprint ? 'a=fingerprint:${roqFingerprint(cert ?? phoneCert)}\r\n' : ''}' : ''}';

    String? attr(String sdp, String name) =>
        RegExp('^a=$name:(.*)\$', multiLine: true)
            .firstMatch(sdp.replaceAll('\r', ''))?[1];

    Uint8List rtp(int seq, List<int> payload) => Uint8List.fromList(
        [0x80, 0, 0, seq, 0, 0, 0, 160, 1, 2, 3, 4, ...payload]);

    /// A RoQ phone dialling the engine port in [toPhone], pinning the
    /// fingerprint there; returns its session and what it receives.
    final flows = <(int, Uint8List)>[];

    Future<(RoqSession, StreamController<Uint8List>)> dial(
      String toPhone,
    ) async {
      final socket = await RawDatagramSocket.bind(_lo, 0);
      final got = StreamController<Uint8List>.broadcast();
      final session = RoqSession.client(
        server: (address: _lo, port: _audioPort(toPhone)),
        send: (d, a, p) => socket.send(d, a, p),
        pinnedCertSha256: roqFingerprintDigest(attr(toPhone, 'fingerprint')!),
        clientCertificate: phoneCert,
      )..onPacket = (flow, p) {
          if (flow == 0) got.add(p);
          flows.add((flow, p));
        };
      socket.listen((e) {
        if (e != RawSocketEvent.read) return;
        Datagram? d;
        while ((d = socket.receive()) != null) {
          session.receive(d!.data, d.address, d.port);
        }
      });
      addTearDown(() {
        session.close();
        socket.close();
      });
      final up = Completer<void>();
      session
        ..onConnected = up.complete
        ..start();
      await up.future.timeout(const Duration(seconds: 10));
      return (session, got);
    }

    test('a RoQ phone calls a UDP phone: neither sees the other transport',
        () async {
      final toBob = (await client.offer(OfferRequest(
              callId: 'c1', fromTag: 'a-leg', sdp: roqSdp('alice'))))
          .sdp;
      expect(toBob, contains(' RTP/AVP 0 101\r\n'));
      for (final a in ['setup', 'connection', 'fingerprint', 'rtcp-mux']) {
        expect(toBob, isNot(contains('a=$a')), reason: a);
      }
      final toAlice = (await client.answer(AnswerRequest(
              callId: 'c1',
              fromTag: 'a-leg',
              toTag: 'b-leg',
              sdp: _sdp('bob', bob.port))))
          .sdp;
      final port = _audioPort(toAlice);
      expect(toAlice, contains('m=audio $port QUIC/RTP/AVP 0 101'));
      expect(attr(toAlice, 'setup'), 'passive');
      expect(attr(toAlice, 'fingerprint'), engine.roqIdentity.fingerprint);
      expect(toAlice, contains('a=connection:new\r\n'));
      expect(toAlice, contains('a=rtcp-mux\r\n'));
      expect(toAlice, contains('c=IN IP4 192.0.2.10'));

      final (roq, got) = await dial(toAlice);
      final atBob = bob.next();
      roq.sendPacket(0, rtp(1, [1, 2]));
      expect((await atBob).data, rtp(1, [1, 2]));
      final atAlice = got.stream.first.timeout(const Duration(seconds: 2));
      bob.send(rtp(2, [3]), _audioPort(toBob));
      expect(await atAlice, rtp(2, [3]));

      final call = jsonDecode(utf8.decode((await engine.request(
              const RtpengineRequest(method: 'GET', path: '/calls/c1')))
          .bodyBytes)) as Map<String, Object?>;
      final stats = (call['legStats']! as Map)['a-leg'] as Map;
      expect(stats['roqConnected'], isTrue);
    });

    test('a UDP phone calls a RoQ phone (policy roq)', () async {
      security[false] = MediaSecurity.roq;
      final toPhone = (await client.offer(OfferRequest(
              callId: 'c1', fromTag: 'a-leg', sdp: _sdp('alice', alice.port))))
          .sdp;
      expect(toPhone, contains(' QUIC/RTP/AVP 0 101\r\n'));
      expect(attr(toPhone, 'setup'), 'passive');
      final toAlice = (await client.answer(AnswerRequest(
              callId: 'c1',
              fromTag: 'a-leg',
              toTag: 'b-leg',
              sdp: roqSdp('bob'))))
          .sdp;
      expect(toAlice, contains(' RTP/AVP 0 101\r\n'));
      expect(toAlice, isNot(contains('a=fingerprint')));

      final (roq, got) = await dial(toPhone);
      final atAlice = alice.next();
      roq.sendPacket(0, rtp(1, [9]));
      expect((await atAlice).data, rtp(1, [9]));
      final atPhone = got.stream.first.timeout(const Duration(seconds: 2));
      alice.send(rtp(2, [8]), _audioPort(toAlice));
      expect(await atPhone, rtp(2, [8]));
    });

    test('refuses what it cannot do with 501', () async {
      for (final sdp in [
        roqSdp('alice', setup: 'passive'),
        roqSdp('alice', proto: 'QUIC/RTP/SAVP'),
      ]) {
        final r = await engine.request(RtpengineRequest(
          method: 'POST',
          path: '/calls/c1/offer',
          body: {'fromTag': 'a-leg', 'sdp': sdp},
        ));
        expect(r.statusCode, 501, reason: sdp);
      }
    });

    test('a RoQ phone without a fingerprint gets 501', () async {
      final r = await engine.request(RtpengineRequest(
        method: 'POST',
        path: '/calls/c1/offer',
        body: {'fromTag': 'a-leg', 'sdp': roqSdp('alice', fingerprint: false)},
      ));
      expect(r.statusCode, 501);
    });

    test('audio and video share one connection, one flow each', () async {
      final camera = await _Phone.bind();
      addTearDown(camera.close);
      final toBob = (await client.offer(OfferRequest(
              callId: 'c1',
              fromTag: 'a-leg',
              sdp: roqSdp('alice', video: true))))
          .sdp;
      expect(toBob, contains('m=video '));
      expect(toBob, contains(' RTP/AVP 96'));
      final bobSdp = '${_sdp('bob', bob.port)}'
          'm=video ${camera.port} RTP/AVP 96\r\na=rtpmap:96 VP8/90000\r\n';
      final toAlice = (await client.answer(AnswerRequest(
              callId: 'c1', fromTag: 'a-leg', toTag: 'b-leg', sdp: bobSdp)))
          .sdp;
      final ports = parseSdpMedia(toAlice).map((m) => m.port).toList();
      expect(ports, hasLength(2));
      expect(ports[1], ports[0], reason: 'one connection, one port');
      expect(toAlice, contains('a=connection:new'));
      expect(toAlice, contains('a=connection:existing'));

      final (roq, _) = await dial(toAlice);
      final atCamera = camera.next();
      roq.sendPacket(1, rtp(1, [5]));
      expect((await atCamera).data, rtp(1, [5]));
      final atBob = bob.next();
      roq.sendPacket(0, rtp(2, [6]));
      expect((await atBob).data, rtp(2, [6]));

      final toVideo = parseSdpMedia(toBob)[1].port;
      camera.send(rtp(3, [7]), toVideo);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(flows.where((f) => f.$1 == 1).map((f) => f.$2), [
        rtp(3, [7])
      ]);
    });

    test('only the phone whose certificate its SDP names gets in', () async {
      final toAlice = (await client.answer(await () async {
        await client.offer(
            OfferRequest(callId: 'c1', fromTag: 'a-leg', sdp: roqSdp('alice')));
        return AnswerRequest(
            callId: 'c1',
            fromTag: 'a-leg',
            toTag: 'b-leg',
            sdp: _sdp('bob', bob.port));
      }()))
          .sdp;
      final socket = await RawDatagramSocket.bind(_lo, 0);
      addTearDown(socket.close);
      final intruder = RoqSession.client(
        server: (address: _lo, port: _audioPort(toAlice)),
        send: (d, a, p) => socket.send(d, a, p),
        pinnedCertSha256: roqFingerprintDigest(attr(toAlice, 'fingerprint')!),
        clientCertificate: generateSelfSignedP256Cert(),
      );
      addTearDown(intruder.close);
      socket.listen((e) {
        if (e != RawSocketEvent.read) return;
        Datagram? d;
        while ((d = socket.receive()) != null) {
          intruder.receive(d!.data, d.address, d.port);
        }
      });
      intruder.start();
      await Future<void>.delayed(const Duration(seconds: 1));
      expect(intruder.connected, isFalse);
      // The phone itself still connects.
      await dial(toAlice);
    });
  });
}
