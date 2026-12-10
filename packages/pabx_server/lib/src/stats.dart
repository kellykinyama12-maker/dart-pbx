import 'package:pabx_metrics/pabx_metrics.dart';

/// One periodic `stats` log line: how busy the PBX is and how late its
/// event loop runs, so load and its effect on latency can be read from
/// the journal (docs/plans/CONCURRENCY.md, C0).
///
/// `loop lag p50 0.2 p90 0.4 p99 1.1 max 6.0 ms (n 6000), 2 stalls,
/// cpu 1.5 %, waiting for cpu 0.3 %, calls 3 active, 1 ringing,
/// 3 relayed, rss 18 MB`.
///
/// [sched] is the process's scheduler delta over [window] (Linux only):
/// time on the CPU, and time runnable but waiting for one.
String formatStats({
  required LatencySnapshot loopLag,
  int stalls = 0,
  SchedSample? sched,
  Duration window = const Duration(minutes: 1),
  required int activeCalls,
  required int ringingCalls,
  int? relayedCalls,
  required int rssBytes,
}) {
  String pct(int ns) =>
      (ns / 1000 / window.inMicroseconds * 100).toStringAsFixed(1);
  return 'loop lag $loopLag, $stalls stall${stalls == 1 ? '' : 's'}'
      '${sched == null ? '' : ', cpu ${pct(sched.onCpuNs)} %, '
          'waiting for cpu ${pct(sched.waitNs)} %'}'
      ', calls $activeCalls active, $ringingCalls ringing'
      '${relayedCalls == null ? '' : ', $relayedCalls relayed'}'
      ', rss ${(rssBytes / (1024 * 1024)).round()} MB';
}
