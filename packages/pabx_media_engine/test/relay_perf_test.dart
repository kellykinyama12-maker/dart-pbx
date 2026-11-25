@Tags(['perf'])
library;

import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:pabx_media_engine/pabx_media_engine.dart';
import 'package:pabx_rtp/pabx_rtp.dart';
import 'package:sip_media/sip_media.dart';
import 'package:test/test.dart';

/// P2 benchmark: 200 concurrent G.711 calls relayed by one engine
/// isolate ("one core"). The phones run in a second isolate and stamp
/// every 172-byte packet with its send time, so the measured latency is
/// the relay's plus one isolate hop each way.
///
///   dart test -t perf test/relay_perf_test.dart
///   PERF_CALLS=50 PERF_SECONDS=5 dart test -t perf ...
final _calls = int.parse(Platform.environment['PERF_CALLS'] ?? '200');
final _seconds = int.parse(Platform.environment['PERF_SECONDS'] ?? '10');

/// PERF_DIRECT=1: phones send to each other, no relay. The baseline the
/// harness itself adds.
final _direct = Platform.environment['PERF_DIRECT'] == '1';

/// PERF_BARE=1: a bare receive-and-send relay instead of the engine. The
/// floor set by dart:io sockets.
final _bare = Platform.environment['PERF_BARE'] == '1';

void main() {
  test('relays $_calls G.711 calls on one isolate', () async {
    final engine = InProcessMediaEngine(
      pool: RtpPortPool(
        bindAddress: InternetAddress.loopbackIPv4,
        minPort: 44000,
        maxPort: 47999,
      ),
      advertisedAddress: InternetAddress.loopbackIPv4,
    );
    addTearDown(engine.close);
    final client = RtpengineClient(transport: engine);

    final fromPhones = ReceivePort();
    addTearDown(fromPhones.close);
    final messages = StreamIterator(fromPhones);
    await Isolate.spawn(_phones, (fromPhones.sendPort, _calls, _seconds));
    await messages.moveNext();
    final (toPhones, phonePorts) = messages.current as (SendPort, List<int>);

    final legPorts = <int>[];
    for (var i = 0; i < _calls; i++) {
      String sdp(int port) => 'v=0\r\no=p 1 1 IN IP4 127.0.0.1\r\ns=-\r\n'
          'c=IN IP4 127.0.0.1\r\nt=0 0\r\nm=audio $port RTP/AVP 0\r\n';
      final offer = await client.offer(
        OfferRequest(callId: 'c$i', fromTag: 'a', sdp: sdp(phonePorts[2 * i])),
      );
      final answer = await client.answer(
        AnswerRequest(
          callId: 'c$i',
          fromTag: 'a',
          toTag: 'b',
          sdp: sdp(phonePorts[2 * i + 1]),
        ),
      );
      // alice sends to the port in the answer, bob to the one in the offer.
      legPorts
        ..add(parseSdpMedia(answer.sdp).first.port)
        ..add(parseSdpMedia(offer.sdp).first.port);
    }
    if (_bare) {
      legPorts.clear();
      final socks = [
        for (var i = 0; i < 2 * _calls; i++)
          await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0),
      ];
      for (var i = 0; i < socks.length; i++) {
        final s = socks[i];
        final out = socks[i ^ 1];
        final target = phonePorts[i ^ 1];
        s.listen((e) {
          if (e != RawSocketEvent.read) return;
          final dg = s.receive();
          if (dg != null) {
            out.send(dg.data, InternetAddress.loopbackIPv4, target);
          }
        });
        legPorts.add(s.port);
      }
      addTearDown(() {
        for (final s in socks) {
          s.close();
        }
      });
    }
    final relayStart = ProcessInfo.currentRss;
    toPhones.send(
      _direct
          ? [for (var i = 0; i < 2 * _calls; i++) phonePorts[i ^ 1]]
          : legPorts,
    );

    await messages.moveNext();
    final r = messages.current as Map<String, Object>;
    final sent = r['sent']! as int;
    final received = r['received']! as int;
    final latencies = (r['latencies']! as Uint32List)..sort();
    int pct(double p) => latencies[(latencies.length * p).floor()];
    final loss = 1 - received / sent;
    final pps = sent / _seconds;

    // ignore: avoid_print
    print(
      'relay perf${_direct ? ' (direct baseline)' : _bare ? ' (bare relay)' : ''}: $_calls calls, ${pps.round()} packets/s in, '
      'loss ${(loss * 100).toStringAsFixed(3)} %, latency µs '
      'p50 ${pct(0.5)} p90 ${pct(0.9)} p99 ${pct(0.99)} max ${latencies.last}, '
      'RSS ${(relayStart / 1e6).round()} MB',
    );
    expect(pps, greaterThan(_calls * 2 * 40), reason: 'offered load');
    expect(loss, lessThan(0.005));
    // dart:io alone (PERF_BARE) adds ~1-1.2 ms median at 20k packets/s on
    // one isolate (Linux), so the roadmap's < 1 ms needs relay workers on
    // several isolates or batched FFI I/O. Gate on what voice needs.
    expect(pct(0.5), lessThan(5000), reason: 'median latency < 5 ms');
  }, timeout: const Timeout(Duration(minutes: 2)));
}

/// The phones: 2 sockets per call, each sending one 20 ms G.711 packet
/// per tick to its relay leg, and timing what comes back.
Future<void> _phones((SendPort, int, int) args) async {
  final (toTest, calls, seconds) = args;
  final clock = Stopwatch()..start();
  final inbox = ReceivePort();
  final sockets = [
    for (var i = 0; i < 2 * calls; i++)
      await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0),
  ];
  toTest.send((inbox.sendPort, [for (final s in sockets) s.port]));
  final targets = (await inbox.first) as List<int>;

  var received = 0;
  final latencies = <int>[];
  final queues = <UdpSendQueue>[];
  for (final s in sockets) {
    final q = UdpSendQueue(s, maxQueued: 100);
    queues.add(q);
    s.listen((e) {
      if (e == RawSocketEvent.write) q.flush();
      if (e != RawSocketEvent.read) return;
      Datagram? dg;
      while ((dg = s.receive()) != null) {
        received++;
        final sentAt = ByteData.sublistView(dg!.data).getUint32(12);
        latencies.add(clock.elapsedMicroseconds - sentAt);
      }
    });
  }

  final packet = Uint8List(172)..[0] = 0x80;
  var sent = 0;
  final end = clock.elapsed + Duration(seconds: seconds);
  var next = clock.elapsed;
  while (clock.elapsed < end) {
    // Spread each 20 ms tick's packets over the tick, as real phones are
    // not synchronised.
    for (var i = 0; i < sockets.length; i++) {
      ByteData.sublistView(packet).setUint32(12, clock.elapsedMicroseconds);
      queues[i].send(
          Uint8List.fromList(packet), InternetAddress.loopbackIPv4, targets[i]);
      sent++;
      if (i % 20 == 19) await Future<void>.delayed(Duration.zero);
    }
    next += const Duration(milliseconds: 20);
    final wait = next - clock.elapsed;
    if (wait > Duration.zero) await Future<void>.delayed(wait);
  }
  await Future<void>.delayed(const Duration(milliseconds: 500));
  for (final s in sockets) {
    s.close();
  }
  toTest.send({
    'sent': sent,
    'received': received,
    'latencies': Uint32List.fromList(
      // Drop the first second: sockets warming up, latching.
      latencies.skip(latencies.length ~/ seconds).toList(),
    ),
  });
}
