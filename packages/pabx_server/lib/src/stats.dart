import 'package:pabx_metrics/pabx_metrics.dart';

/// One periodic `stats` log line: how busy the PBX is and how late its
/// event loop runs, so load and its effect on latency can be read from
/// the journal (docs/plans/CONCURRENCY.md, C0).
///
/// `loop lag p50 0.2 p90 0.4 p99 1.1 max 6.0 ms (n 6000), calls 3 active,
/// 1 ringing, 3 relayed, rss 18 MB`.
String formatStats({
  required LatencySnapshot loopLag,
  required int activeCalls,
  required int ringingCalls,
  int? relayedCalls,
  required int rssBytes,
}) =>
    'loop lag $loopLag, calls $activeCalls active, $ringingCalls ringing'
    '${relayedCalls == null ? '' : ', $relayedCalls relayed'}'
    ', rss ${(rssBytes / (1024 * 1024)).round()} MB';
