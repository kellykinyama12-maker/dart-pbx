// Relay latency benchmark: concurrent G.711 calls through one
// InProcessMediaEngine isolate, phones in a second isolate.
//
//   dart run benchmark/relay_bench.dart --calls 200 --seconds 10
//   dart run benchmark/relay_bench.dart --mode bare     # dart:io floor
//   dart run benchmark/relay_bench.dart --mode direct   # no relay
//   dart run benchmark/relay_bench.dart --load 2000     # + SIP parsing on
//                                                       #   the relay's isolate
//   dart run benchmark/relay_bench.dart --mode pool --workers 4
//                                       # relay on MediaWorkerPool isolates;
//                                       # --load then runs beside them
//
// AOT on Linux, cross-compiled from any host:
//
//   dart compile exe --target-os=linux --target-arch=x64 \
//       benchmark/relay_bench.dart -o build/linux/relay_bench
//
// test/relay_perf_test.dart (tag perf) runs the same benchmark as a gate.

import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:media_codecs/media_codecs.dart' show OpusEncoder;
import 'package:pabx_media/pabx_media.dart';
import 'package:pabx_media_engine/pabx_media_engine.dart';
import 'package:pabx_metrics/pabx_metrics.dart';
import 'package:pabx_rtp/pabx_rtp.dart';
import 'package:sip_core/sip_core.dart';
import 'package:sip_media/sip_media.dart';

enum BenchMode {
  /// Through [InProcessMediaEngine].
  engine,

  /// A bare receive-and-send relay: the floor set by dart:io sockets.
  bare,

  /// Phones send to each other: what the harness itself adds.
  direct,

  /// Through the engine, callers on PCMU and callees on PCMA: every
  /// packet is translated.
  transcode,

  /// Through the engine, callers on PCMU and callees on Opus: every
  /// packet is translated, one Opus encode and one decode per call per
  /// 20 ms.
  opus,

  /// Through a [MediaWorkerPool]: the relay on worker isolates.
  pool,
}

final class BenchResult {
  BenchResult(this.mode, this.calls, this.seconds, this.sent, this.received,
      List<int> latencies,
      {this.load = 0, this.workers = 0, this.loopLag = LatencySnapshot.empty})
      : latencies = List.unmodifiable(latencies.toList()..sort());

  final BenchMode mode;
  final int calls;
  final int seconds;
  final int sent;
  final int received;

  /// SIP messages parsed per second on the bench's main isolate.
  final int load;

  /// Worker isolates in [BenchMode.pool].
  final int workers;

  /// Event-loop lag on the relay's isolate during the run.
  final LatencySnapshot loopLag;

  /// Phone-to-phone latencies in Âµs, sorted, first second dropped.
  final List<int> latencies;

  double get packetsPerSecond => sent / seconds;
  double get loss => 1 - received / sent;
  int percentile(double p) => latencies[(latencies.length * p).floor()];

  @override
  String toString() => 'relay bench (${mode.name}'
      '${workers == 0 ? '' : ', $workers workers'}): $calls calls, '
      '${packetsPerSecond.round()} packets/s, '
      'loss ${(loss * 100).toStringAsFixed(3)} %, latency Âµs '
      'p50 ${percentile(0.5)} p90 ${percentile(0.9)} '
      'p99 ${percentile(0.99)} max ${latencies.last}'
      '${load == 0 ? '' : ', load $load SIP msg/s'}, loop lag $loopLag';
}

/// A SIP INVITE with SDP, as the signalling side parses many times a
/// second.
final _invite = Uint8List.fromList(
  ('INVITE sip:101@pbx.test SIP/2.0\r\n'
          'Via: SIP/2.0/UDP 192.0.2.7:5060;branch=z9hG4bK776asdhds;rport\r\n'
          'Max-Forwards: 70\r\n'
          'From: "Alice" <sip:100@pbx.test>;tag=1928301774\r\n'
          'To: <sip:101@pbx.test>\r\n'
          'Call-ID: a84b4c76e66710@pc33.example.com\r\n'
          'CSeq: 314159 INVITE\r\n'
          'Contact: <sip:100@192.0.2.7:5060>\r\n'
          'Content-Type: application/sdp\r\n'
          'Content-Length: 133\r\n'
          '\r\n'
          'v=0\r\no=alice 1 1 IN IP4 192.0.2.7\r\ns=-\r\nc=IN IP4 192.0.2.7\r\n'
          't=0 0\r\nm=audio 49170 RTP/AVP 0 8 101\r\n'
          'a=rtpmap:101 telephone-event/8000\r\n')
      .codeUnits,
);

/// Parses [perSecond] SIP messages a second in 10 ms batches, like a
/// signalling load sharing the isolate.
Timer? _sipLoad(int perSecond) {
  if (perSecond <= 0) return null;
  var owed = 0.0;
  return Timer.periodic(const Duration(milliseconds: 10), (_) {
    owed += perSecond / 100;
    for (; owed >= 1; owed--) {
      final m = const SipParser().parse(_invite);
      m.parseVias();
      m.parseFrom();
      m.parseTo();
      m.callId;
    }
  });
}

Future<BenchResult> runRelayBench({
  int calls = 200,
  int seconds = 10,
  BenchMode mode = BenchMode.engine,
  int load = 0,
  int workers = 2,
}) async {
  final lo = InternetAddress.loopbackIPv4;
  final MediaEngine engine = mode == BenchMode.pool
      ? await MediaWorkerPool.start(
          workers: workers,
          bindAddress: lo,
          advertisedAddress: lo,
          minPort: 44000,
          maxPort: 47999,
        )
      : InProcessMediaEngine(
          pool: RtpPortPool(bindAddress: lo, minPort: 44000, maxPort: 47999),
          advertisedAddress: lo,
          codecPolicy: switch (mode) {
            BenchMode.transcode => (_, {required caller}) =>
                [if (caller) AudioCodec.pcmu else AudioCodec.pcma],
            BenchMode.opus => (_, {required caller}) =>
                [if (caller) AudioCodec.pcmu else AudioCodec.opus],
            _ => null,
          },
        );
  final client = RtpengineClient(transport: engine);
  final bare = <RawDatagramSocket>[];
  final fromPhones = ReceivePort();
  try {
    final messages = StreamIterator(fromPhones);
    await Isolate.spawn(_phones, (fromPhones.sendPort, calls, seconds));
    await messages.moveNext();
    final (toPhones, phonePorts) = messages.current as (SendPort, List<int>);

    final targets = <int>[];
    switch (mode) {
      case BenchMode.direct:
        targets.addAll([for (var i = 0; i < 2 * calls; i++) phonePorts[i ^ 1]]);
      case BenchMode.bare:
        for (var i = 0; i < 2 * calls; i++) {
          bare.add(await RawDatagramSocket.bind(lo, 0));
        }
        for (var i = 0; i < bare.length; i++) {
          final s = bare[i];
          final out = bare[i ^ 1];
          final target = phonePorts[i ^ 1];
          s.listen((e) {
            if (e != RawSocketEvent.read) return;
            final dg = s.receive();
            if (dg != null) out.send(dg.data, lo, target);
          });
          targets.add(s.port);
        }
      case BenchMode.engine ||
            BenchMode.transcode ||
            BenchMode.opus ||
            BenchMode.pool:
        final bobPt = _calleePt(mode);
        for (var i = 0; i < calls; i++) {
          String sdp(int port, [int pt = 0]) =>
              'v=0\r\no=p 1 1 IN IP4 127.0.0.1\r\ns=-\r\n'
              'c=IN IP4 127.0.0.1\r\nt=0 0\r\nm=audio $port RTP/AVP $pt\r\n'
              '${pt == 111 ? 'a=rtpmap:111 opus/48000/2\r\n' : ''}';
          final offer = await client.offer(
            OfferRequest(
              callId: 'c$i',
              fromTag: 'a',
              sdp: sdp(phonePorts[2 * i]),
            ),
          );
          final answer = await client.answer(
            AnswerRequest(
              callId: 'c$i',
              fromTag: 'a',
              toTag: 'b',
              sdp: sdp(phonePorts[2 * i + 1], bobPt),
            ),
          );
          // alice sends to the port in the answer, bob to the offer's.
          targets
            ..add(parseSdpMedia(answer.sdp).first.port)
            ..add(parseSdpMedia(offer.sdp).first.port);
        }
    }
    final lag = LoopLagMonitor()..start();
    final sipLoad = _sipLoad(load);
    // Callees (odd sockets) send PCMA or Opus when the engine translates.
    toPhones.send((targets, _calleePt(mode)));

    await messages.moveNext();
    sipLoad?.cancel();
    lag.stop();
    final r = messages.current as (int, int, Uint32List);
    return BenchResult(mode, calls, seconds, r.$1, r.$2, r.$3,
        load: load,
        workers: mode == BenchMode.pool ? workers : 0,
        loopLag: lag.snapshot());
  } finally {
    fromPhones.close();
    for (final s in bare) {
      s.close();
    }
    await engine.close();
  }
}

int _calleePt(BenchMode mode) => switch (mode) {
      BenchMode.transcode => 8,
      BenchMode.opus => 111,
      _ => 0,
    };

/// The phones: 2 sockets per call, each sending one 172-byte G.711 packet
/// (callees on Opus: 20 ms of a tone) per 20 ms with its send time (µs) as
/// the SSRC, which translation keeps (the timestamp may be rescaled), and
/// timing what comes back.
Future<void> _phones((SendPort, int, int) args) async {
  final (toBench, calls, seconds) = args;
  final lo = InternetAddress.loopbackIPv4;
  final clock = Stopwatch()..start();
  final inbox = ReceivePort();
  final sockets = [
    for (var i = 0; i < 2 * calls; i++) await RawDatagramSocket.bind(lo, 0),
  ];
  toBench.send((inbox.sendPort, [for (final s in sockets) s.port]));
  final (targets, calleePt) = (await inbox.first) as (List<int>, int);

  var received = 0;
  final latencies = <int>[];
  final queues = <UdpSendQueue>[];
  for (final s in sockets) {
    final q = UdpSendQueue(s, maxQueued: 100);
    queues.add(q);
    s.listen((e) {
      if (e == RawSocketEvent.write) q.flush();
      if (e != RawSocketEvent.read) return;
      final dg = s.receive();
      if (dg == null) return;
      received++;
      final sentAt = ByteData.sublistView(dg.data).getUint32(8);
      latencies.add(clock.elapsedMicroseconds - sentAt);
    });
  }

  // A real Opus frame, so the engine's decoder does its full work.
  final opusFrame = OpusEncoder(sampleRate: 48000).encode(
    Int16List.fromList([
      for (var i = 0; i < 960; i++)
        (8000 * sin(2 * pi * 440 * i / 48000)).round(),
    ]),
    960,
  );
  var sent = 0;
  var tick = 0;
  final end = clock.elapsed + Duration(seconds: seconds);
  var next = clock.elapsed;
  while (clock.elapsed < end) {
    // Spread each 20 ms tick's packets over the tick, as real phones are
    // not synchronised.
    for (var i = 0; i < sockets.length; i++) {
      final opus = i.isOdd && calleePt == 111;
      final packet = Uint8List(opus ? 12 + opusFrame.length : 172)
        ..[0] = 0x80
        ..[1] = i.isOdd ? calleePt : 0;
      if (opus) packet.setRange(12, packet.length, opusFrame);
      ByteData.sublistView(packet)
        ..setUint32(4, tick * 160)
        ..setUint32(8, clock.elapsedMicroseconds);
      queues[i].send(packet, lo, targets[i]);
      sent++;
      if (i % 20 == 19) await Future<void>.delayed(Duration.zero);
    }
    tick++;
    next += const Duration(milliseconds: 20);
    final wait = next - clock.elapsed;
    if (wait > Duration.zero) await Future<void>.delayed(wait);
  }
  await Future<void>.delayed(const Duration(milliseconds: 500));
  for (final s in sockets) {
    s.close();
  }
  // Drop the first second: sockets warming up, latching.
  toBench.send((
    sent,
    received,
    Uint32List.fromList(latencies.skip(latencies.length ~/ seconds).toList()),
  ));
  inbox.close();
}

Future<void> main(List<String> args) async {
  String? opt(String name) {
    final i = args.indexOf('--$name');
    return i >= 0 && i + 1 < args.length ? args[i + 1] : null;
  }

  final result = await runRelayBench(
    calls: int.parse(opt('calls') ?? '200'),
    seconds: int.parse(opt('seconds') ?? '10'),
    mode: BenchMode.values.byName(opt('mode') ?? 'engine'),
    load: int.parse(opt('load') ?? '0'),
    workers: int.parse(opt('workers') ?? '2'),
  );
  stdout.writeln(result);
}
