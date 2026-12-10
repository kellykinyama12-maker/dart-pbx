import 'package:pabx_ari/pabx_ari.dart';
import 'package:pabx_core/pabx_core.dart';
import 'package:pabx_metrics/pabx_metrics.dart';

/// The build's version: `dart compile exe -DPABX_VERSION=<git describe>`.
const pabxVersion = String.fromEnvironment(
  'PABX_VERSION',
  defaultValue: 'dev',
);

/// The PBX's part of `GET /ari/system`.
Map<String, Object?> ariSystemInfo({
  required PabxConfig pbx,
  required DateTime startedAt,
  required int activeCalls,
  required int ringingCalls,
  int mediaWorkers = 0,
  int sipWorkers = 0,
  DateTime? now,
}) =>
    {
      'name': 'dart_pabx',
      'version': pabxVersion,
      'started_at': startedAt.toUtc().toIso8601String(),
      'uptime_seconds': (now ?? DateTime.now()).difference(startedAt).inSeconds,
      'domain': pbx.domain,
      'listeners': [
        for (final l in pbx.listeners)
          {'transport': l.transport.name, 'port': l.port},
      ],
      'media': pbx.media.name,
      'media_workers': mediaWorkers,
      'sip_workers': sipWorkers,
      'calls': {'active': activeCalls, 'ringing': ringingCalls},
    };

/// The PBX's metrics for `GET /ari/metrics`. [loopLag] is the current
/// minute's event-loop lag (the `stats` log line's window).
void ariPbxMetrics(
  PrometheusText out, {
  required DateTime startedAt,
  required int activeCalls,
  required int ringingCalls,
  int? relayedCalls,
  LatencySnapshot? loopLag,
  int? rssBytes,
  int mediaWorkers = 0,
  int sipWorkers = 0,
  DateTime? now,
}) {
  out
    ..gauge('pabx_info', 'Build version.', 1, labels: {'version': pabxVersion})
    ..gauge(
      'pabx_uptime_seconds',
      'Seconds since the PBX started.',
      (now ?? DateTime.now()).difference(startedAt).inSeconds,
    )
    ..gauge('pabx_calls_active', 'Answered calls.', activeCalls)
    ..gauge('pabx_calls_ringing', 'Calls still ringing.', ringingCalls)
    ..gauge('pabx_media_workers', 'Media worker isolates.', mediaWorkers)
    ..gauge('pabx_sip_workers', 'Call worker isolates.', sipWorkers);
  if (relayedCalls != null) {
    out.gauge('pabx_calls_relayed', 'Calls whose media the PBX relays.',
        relayedCalls);
  }
  if (rssBytes != null) {
    out.gauge('pabx_resident_memory_bytes', 'Resident memory.', rssBytes);
  }
  if (loopLag != null && loopLag.count > 0) {
    for (final (q, v) in [
      ('0.5', loopLag.p50),
      ('0.99', loopLag.p99),
      ('1', loopLag.max),
    ]) {
      out.gauge(
        'pabx_event_loop_lag_seconds',
        'Event-loop lag over the current minute, by quantile.',
        v / 1e6,
        labels: {'quantile': q},
      );
    }
  }
}
