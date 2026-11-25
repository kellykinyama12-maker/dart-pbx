// Relay latency benchmark: concurrent G.711 calls through one
// InProcessMediaEngine isolate, phones in a second isolate.
//
//   dart run benchmark/relay_bench.dart --calls 200 --seconds 10
//   dart run benchmark/relay_bench.dart --mode bare     # dart:io floor
//   dart run benchmark/relay_bench.dart --mode direct   # no relay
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
import 'dart:typed_data';

import 'package:pabx_media/pabx_media.dart';
import 'package:pabx_media_engine/pabx_media_engine.dart';
import 'package:pabx_rtp/pabx_rtp.dart';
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
}

final class BenchResult {
  BenchResult(this.mode, this.calls, this.seconds, this.sent, this.received,
      List<int> latencies)
      : latencies = List.unmodifiable(latencies.toList()..sort());

  final BenchMode mode;
  final int calls;
  final int seconds;
  final int sent;
  final int received;

  /// Phone-to-phone latencies in µs, sorted, first second dropped.
  final List<int> latencies;

  double get packetsPerSecond => sent / seconds;
  double get loss => 1 - received / sent;
  int percentile(double p) => latencies[(latencies.length * p).floor()];

  @override
  String toString() => 'relay bench (${mode.name}): $calls calls, '
      '${packetsPerSecond.round()} packets/s, '
      'loss ${(loss * 100).toStringAsFixed(3)} %, latency µs '
      'p50 ${percentile(0.5)} p90 ${percentile(0.9)} '
      'p99 ${percentile(0.99)} max ${latencies.last}';
}

Future<BenchResult> runRelayBench({
  int calls = 200,
  int seconds = 10,
  BenchMode mode = BenchMode.engine,
}) async {
  final lo = InternetAddress.loopbackIPv4;
  final engine = InProcessMediaEngine(
    pool: RtpPortPool(bindAddress: lo, minPort: 44000, maxPort: 47999),
    advertisedAddress: lo,
    codecPolicy: mode == BenchMode.transcode
        ? (_, {required caller}) =>
            [if (caller) AudioCodec.pcmu else AudioCodec.pcma]
        : null,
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
      case BenchMode.engine || BenchMode.transcode:
        final bobPt = mode == BenchMode.transcode ? 8 : 0;
        for (var i = 0; i < calls; i++) {
          String sdp(int port, [int pt = 0]) =>
              'v=0\r\no=p 1 1 IN IP4 127.0.0.1\r\ns=-\r\n'
              'c=IN IP4 127.0.0.1\r\nt=0 0\r\nm=audio $port RTP/AVP $pt\r\n';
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
    // Callees (odd sockets) send PCMA when the engine translates.
    toPhones.send((targets, mode == BenchMode.transcode ? 8 : 0));

    await messages.moveNext();
    final r = messages.current as (int, int, Uint32List);
    return BenchResult(mode, calls, seconds, r.$1, r.$2, r.$3);
  } finally {
    fromPhones.close();
    for (final s in bare) {
      s.close();
    }
    await engine.close();
  }
}

/// The phones: 2 sockets per call, each sending one 172-byte G.711 packet
/// per 20 ms with its send time (µs) as the RTP timestamp, and timing what
/// comes back.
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
      // The send time rides in the RTP timestamp, which translation keeps.
      final sentAt = ByteData.sublistView(dg.data).getUint32(4);
      latencies.add(clock.elapsedMicroseconds - sentAt);
    });
  }

  var sent = 0;
  final end = clock.elapsed + Duration(seconds: seconds);
  var next = clock.elapsed;
  while (clock.elapsed < end) {
    // Spread each 20 ms tick's packets over the tick, as real phones are
    // not synchronised.
    for (var i = 0; i < sockets.length; i++) {
      final packet = Uint8List(172)
        ..[0] = 0x80
        ..[1] = i.isOdd ? calleePt : 0;
      ByteData.sublistView(packet).setUint32(4, clock.elapsedMicroseconds);
      queues[i].send(packet, lo, targets[i]);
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
  );
  stdout.writeln(result);
}
