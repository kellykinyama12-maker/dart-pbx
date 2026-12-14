@Tags(['loopback'])
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:pabx_media/pabx_media.dart';
import 'package:pabx_media_engine/pabx_media_engine.dart';
import 'package:pabx_rtp/pabx_rtp.dart';
import 'package:sip_media/sip_media.dart';
import 'package:test/test.dart';

final _lo = InternetAddress.loopbackIPv4;

String _sdp(String user, int port, {List<int> pts = const [0]}) =>
    'v=0\r\no=$user 1 1 IN IP4 127.0.0.1\r\ns=-\r\n'
    'c=IN IP4 127.0.0.1\r\nt=0 0\r\n'
    'm=audio $port RTP/AVP ${[...pts, 101].join(' ')}\r\n'
    '${[
      for (final pt in pts)
        'a=rtpmap:$pt ${AudioCodec.values.firstWhere((c) => c.payloadType == pt).rtpmap}\r\n',
    ].join()}'
    'a=rtpmap:101 telephone-event/8000\r\na=fmtp:101 0-15\r\n';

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

Uint8List _rtp(int pt, List<int> payload) =>
    Uint8List.fromList([0x80, pt, 0, 1, 0, 0, 0, 160, 1, 2, 3, 4, ...payload]);

int _port(String sdp) => parseSdpMedia(sdp).first.port;

void main() {
  late MediaWorkerPool pool;
  late RtpengineClient client;
  late _Phone alice;
  late _Phone bob;
  final policy = <bool, List<AudioCodec>?>{};
  final security = <bool, MediaSecurity?>{};
  final logs = <String>[];

  Future<void> startPool({int workers = 2, int minPort = 44000}) async {
    pool = await MediaWorkerPool.start(
      workers: workers,
      bindAddress: _lo,
      advertisedAddress: InternetAddress('192.0.2.10'),
      minPort: minPort,
      maxPort: minPort + 399,
      mediaTimeout: const Duration(milliseconds: 300),
      timeoutCheckInterval: const Duration(milliseconds: 50),
      codecPolicy: (_, {required caller}) => policy[caller],
      srtpPolicy: (_, {required caller}) => security[caller],
      onLog: (level, m) => logs.add('$level $m'),
    );
    client = RtpengineClient(transport: pool);
  }

  setUp(() async {
    policy.clear();
    security.clear();
    logs.clear();
    await startPool();
    alice = await _Phone.bind();
    bob = await _Phone.bind();
  });

  tearDown(() async {
    await pool.close();
    alice.close();
    bob.close();
  });

  Future<(String, String)> connect(String callId,
      {List<int> alicePts = const [0], List<int> bobPts = const [0]}) async {
    final offer = await client.offer(OfferRequest(
      callId: callId,
      fromTag: 'a-leg',
      sdp: _sdp('alice', alice.port, pts: alicePts),
    ));
    final answer = await client.answer(AnswerRequest(
      callId: callId,
      fromTag: 'a-leg',
      toTag: 'b-leg',
      sdp: _sdp('bob', bob.port, pts: bobPts),
    ));
    return (offer.sdp, answer.sdp);
  }

  test('relays RTP both ways through a worker isolate', () async {
    final (offer, answer) = await connect('c1');
    expect(_port(offer), inInclusiveRange(44000, 44399));

    final atBob = bob.next();
    alice.send(_rtp(0, [1, 2, 3]), _port(answer));
    expect((await atBob).data.sublist(12), [1, 2, 3]);

    final atAlice = alice.next();
    bob.send(_rtp(0, [4, 5]), _port(offer));
    expect((await atAlice).data.sublist(12), [4, 5]);
  });

  test('DTMF a worker hears reaches the pool', () async {
    final (_, answer) = await connect('c1');
    final digit = pool.dtmf.first.timeout(const Duration(seconds: 2));
    // Digit 9, ended, 50 ms at 8 kHz.
    alice.send(_rtp(101, [9, 0x8A, 0x01, 0x90]), _port(answer));
    final d = await digit;
    expect((d.callId, d.caller, d.digit), ('c1', true, '9'));
    expect(d.duration, const Duration(milliseconds: 50));
  });

  test('spreads calls over workers; each stays on its worker', () async {
    for (var i = 0; i < 4; i++) {
      await connect('c$i');
    }
    expect(pool.callsPerWorker, [2, 2]);
    expect(pool.callIds.toSet(), {'c0', 'c1', 'c2', 'c3'});

    // A re-INVITE (new offer) for c0 lands on the worker that has it.
    final reoffer = await client.offer(OfferRequest(
      callId: 'c0',
      fromTag: 'a-leg',
      sdp: _sdp('alice', alice.port),
    ));
    expect(reoffer.sdp, contains('192.0.2.10'));
    expect(pool.callsPerWorker, [2, 2]);

    final stats = (await pool.request(
      const RtpengineRequest(method: 'GET', path: '/stats'),
    ))
        .decodeJson()!;
    expect((stats['calls'], stats['workers']), (4, 2));
    expect(stats['portsInUse'], 8, reason: 'two pairs per call');

    await client.deleteCall('c0');
    await client.deleteCall('c1');
    expect(pool.callsPerWorker, [1, 1]);
    expect(pool.callIds.toSet(), {'c2', 'c3'});
    await connect('c4');
    expect(pool.callsPerWorker.reduce((a, b) => a + b), 3);
  });

  test('unknown calls: 404 for requests, nothing to delete', () async {
    final r = await pool.request(
      const RtpengineRequest(method: 'GET', path: '/calls/nope'),
    );
    expect(r.statusCode, 404);
    final d = await pool.request(
      const RtpengineRequest(method: 'DELETE', path: '/calls/nope'),
    );
    expect(d.statusCode, 200);
    expect(d.decodeJson()!['deleted'], isEmpty);
  });

  test('codec policy evaluated here reaches the worker: translation', () async {
    policy[false] = [AudioCodec.pcma];
    final (offer, answer) = await connect('c1', bobPts: [8]);
    expect(sdpFormats(offer, 0).payloadTypes, [8, 101],
        reason: 'bob may only use PCMA');
    expect(sdpFormats(answer, 0).payloadTypes, [0, 101],
        reason: 'alice keeps PCMU: translated');

    final atBob = bob.next();
    alice.send(_rtp(0, List.filled(160, 0xff)), _port(answer));
    expect((await atBob).data[1] & 0x7f, 8, reason: 'PCMU in, PCMA out');
  });

  test('SRTP policy evaluated here reaches the worker: termination', () async {
    security[false] = MediaSecurity.srtp;
    final offer = await client.offer(OfferRequest(
      callId: 'c1',
      fromTag: 'a-leg',
      sdp: _sdp('alice', alice.port),
    ));
    expect(offer.sdp, contains('RTP/SAVP'));
    expect(offer.sdp, contains('a=crypto:'));
  });

  test('a dtls policy reaches the worker: the browser gets WebRTC SDP',
      () async {
    security[false] = MediaSecurity.dtls;
    final offer = await client.offer(OfferRequest(
      callId: 'c1',
      fromTag: 'a-leg',
      sdp: _sdp('alice', alice.port),
    ));
    expect(offer.sdp, contains('UDP/TLS/RTP/SAVPF'));
    expect(offer.sdp, contains('a=fingerprint:sha-256 '));
    expect(offer.sdp, contains('a=ice-lite'));
  });

  test('media timeouts come back from the worker', () async {
    final timedOut = pool.mediaTimeouts.first;
    await connect('quiet');
    expect(await timedOut.timeout(const Duration(seconds: 3)), 'quiet');
  });

  test('a dead worker: its calls get 503, new calls go elsewhere', () async {
    // A killed worker's sockets stay bound (see MediaWorkerPool): use a
    // port range no other test uses.
    await pool.close();
    await startPool(minPort: 45000);
    await connect('c0');
    await connect('c1');
    final onDead = pool.callsPerWorker.indexOf(1);
    final deadCall = onDead == 0 ? 'c0' : 'c1';
    pool.killWorker(onDead);
    await Future<void>.delayed(const Duration(milliseconds: 300));

    expect(logs.single, contains('media worker $onDead exited'));
    final r = await pool.request(RtpengineRequest(
      method: 'GET',
      path: '/calls/$deadCall',
    ));
    expect(r.statusCode, 503);
    await connect('c2');
    await connect('c3');
    final alive = 1 - onDead;
    expect(pool.callsPerWorker[alive], 3, reason: 'all new calls');
  });

  test('close releases every port', () async {
    await connect('c1');
    await pool.close();
    final pairs = <RawDatagramSocket>[];
    for (var p = 44000; p <= 44399; p += 50) {
      pairs.add(await RawDatagramSocket.bind(_lo, p, reuseAddress: false));
    }
    for (final s in pairs) {
      s.close();
    }
    // tearDown closes again: must be harmless.
    await startPool(workers: 1);
  });
}
