import 'dart:async';

import 'package:pabx_ari/pabx_ari.dart';
import 'package:pabx_call/pabx_call.dart';
import 'package:pabx_core/pabx_core.dart';
import 'package:pabx_metrics/pabx_metrics.dart';
import 'package:pabx_store/pabx_store.dart';
import 'package:sip_core/sip_core.dart';
import 'package:sip_registrar/sip_registrar.dart';

import 'sip_stack.dart';
import 'state_file.dart';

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
  Map<TenantId, int> tenantCalls = const {},
  Map<TenantId, int> tenantCallsStarted = const {},
  DateTime? now,
}) {
  // Per tenant, when there are tenants besides the default one.
  if (tenantCallsStarted.keys.any((t) => !t.isDefault) ||
      tenantCalls.keys.any((t) => !t.isDefault)) {
    for (final t in {...tenantCalls.keys, ...tenantCallsStarted.keys}) {
      out.gauge('pabx_tenant_calls', 'Calls in progress, by tenant.',
          tenantCalls[t] ?? 0,
          labels: {'tenant': t.value});
    }
    for (final MapEntry(key: t, value: n) in tenantCallsStarted.entries) {
      out.counter('pabx_tenant_calls_started_total',
          'Calls started since the PBX started, by tenant.', n,
          labels: {'tenant': t.value});
    }
  }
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

/// The ARI's view of a running [PabxSipStack] (and its [store]).
final class StackAriPbx implements AriPbx {
  StackAriPbx(this.stack,
      {this.state, this.onError, DateTime Function()? clock})
      : _clock = clock ?? DateTime.now;

  final PabxSipStack stack;

  /// Where feature changes are kept across restarts, if anywhere.
  final PabxStateFile? state;
  final void Function(Object error, StackTrace stack)? onError;
  final DateTime Function() _clock;

  PabxStore get _store => stack.store;

  @override
  Future<List<Extension>> extensions() => _store.extensions.all();

  @override
  Future<List<Trunk>> trunks() => _store.trunks.all();

  @override
  Future<List<AriDevice>> devicesOf(Extension e) async {
    final aor = canonicalAor(
      SipUri.parse('sip:${e.sipUser.value}@${stack.config.domain}'),
    );
    final now = _clock();
    return [
      for (final b in await stack.locations.get(aor))
        if (b.expiresAt.isAfter(now))
          AriDevice(
            contact: '${b.contact.uri}',
            expiresAt: b.expiresAt,
            transport: b.source?.protocol.token.toLowerCase(),
            address: b.source?.address.address,
            port: b.source?.port,
          ),
    ];
  }

  @override
  ({bool up, String? reason})? trunkHost(Trunk trunk, String host) =>
      trunk.optionsInterval == null
          ? null
          : stack.trunks.hostState(trunk, host);

  @override
  ActivityView get activity => stack.activity;

  @override
  Iterable<String> get parkSlots => stack.dialplanConfig.features.parkSlots;

  @override
  CustomLamps get lamps => stack.lamps;

  @override
  Future<String> originate(
    ExtensionNumber extension,
    String dial, {
    OriginateOptions options = const OriginateOptions(),
  }) =>
      stack.originate(extension, dial, options: options);

  @override
  Future<void> hangup(String callId) => stack.hangup(callId);

  @override
  Future<void> redirect(
    String callId, {
    required bool callerStays,
    required String dial,
  }) =>
      stack.redirect(callId, callerStays: callerStays, dial: dial);

  @override
  Future<String> park(String callId,
          {required bool parkCaller, String? slot}) =>
      stack.park(callId, parkCaller: parkCaller, slot: slot);

  @override
  Future<Extension?> setExtensionFeatures(
    ExtensionNumber number, {
    bool? dnd,
    bool? callWaiting,
    CallForwarding? forward,
  }) async {
    final e = await stack.setExtensionFeatures(
      number,
      dnd: dnd,
      callWaiting: callWaiting,
      forward: forward,
    );
    if (e != null) {
      // The change holds now; a failed write only loses it at restart.
      unawaited(state?.record(e).catchError(
            (Object err, StackTrace st) => onError?.call(err, st),
          ));
    }
    return e;
  }
}
