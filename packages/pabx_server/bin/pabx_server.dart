// dart_pabx server.
//
//   dart run pabx_server:pabx_server --config pabx.yaml [--sip-log]
//
// --sip-log logs every SIP message sent and received (unredacted), for
// tests and debugging.
//
// Loads the YAML config, seeds the store (and its JSON snapshot when
// configured), opens every SIP listener (UDP, TCP, TLS, WS, WSS), and runs
// the registrar and B2BUA on them until SIGINT/SIGTERM. With an `ari:`
// section it serves the REST and event interface (docs/api/openapi.yaml).
//
// Build with -DPABX_VERSION=<git describe> to report the version.

import 'dart:async';
import 'dart:io';

import 'package:pabx_admin/pabx_admin.dart';
import 'package:pabx_ari/pabx_ari.dart';
import 'package:pabx_cdr/pabx_cdr.dart';
import 'package:pabx_core/pabx_core.dart';
import 'package:pabx_media_engine/pabx_media_engine.dart';
import 'package:pabx_metrics/pabx_metrics.dart';
import 'package:pabx_server/pabx_server.dart';
import 'package:pabx_store/pabx_store.dart';
import 'package:sip_media/sip_media.dart';
import 'package:path/path.dart' as p;
import 'package:sip_transport/sip_transport.dart';

Future<void> main(List<String> args) async {
  final configPath = _option(args, '--config') ?? 'pabx.yaml';
  final PabxServerConfig config;
  try {
    config = PabxServerConfig.parseYaml(await File(configPath).readAsString());
  } on FileSystemException catch (e) {
    _log('error', 'cannot read $configPath: ${e.message}');
    exitCode = 2;
    return;
  } on FormatException catch (e) {
    _log('error', '$configPath: ${e.message}');
    exitCode = 2;
    return;
  }
  for (final w in config.warnings) {
    _log('warn', w);
  }
  final startedAt = DateTime.now();
  // Every event for ARI clients, numbered and kept for replay.
  final ariLog = switch (config.ari) {
    final a? => AriEventLog(capacity: a.replayBuffer),
    null => null,
  };
  // Calls in progress and recent records, for ARI's read model.
  final ariCalls = ariLog == null ? null : AriCalls();
  final ariCdrs = switch (config.ari) {
    final a? => AriCdrLog(capacity: a.replayBuffer),
    null => null,
  };

  final snapshot = config.snapshotPath == null
      ? null
      : JsonSnapshot(File(config.snapshotPath!));
  final store = snapshot == null ? InMemoryPabxStore() : await snapshot.load();
  await config.seed(store);
  if (config.tenants.isNotEmpty) {
    // Trunk calls (Teams hosting, shared carriers) are served; phones
    // per tenant come with T2 (docs/plans/MULTITENANCY.md).
    _log(
      'info',
      'tenants ${config.tenants.map((t) => t.tenant.id).join(', ')}: '
          'trunk calls only (no phones per tenant yet)'
          '${config.pbx.tenantBaseDomain == null ? '' : ', Teams derived trunks '
              '<id>.${config.pbx.tenantBaseDomain}'}',
    );
  }
  final state =
      config.statePath == null ? null : PabxStateFile(File(config.statePath!));
  if (state != null) {
    await state.load();
    final applied = await state.applyTo(store);
    if (applied.isNotEmpty) {
      _log(
          'info', 'features of ${applied.join(', ')} from ${config.statePath}');
    }
  }
  await snapshot?.save(store);

  final pbx = config.pbx;
  MediaEngine? engine;
  // Set once the stack exists; the engine asks it for each call's codecs.
  PabxSipStack? stackRef;
  if (pbx.media == MediaMode.inprocess) {
    try {
      engine = await startMediaEngine(
        pbx,
        advertiseAddress: config.advertiseAddress,
        codecsFor: (callId, {required caller}) =>
            stackRef?.codecsFor(callId, caller: caller),
        srtpFor: (callId, {required caller}) =>
            stackRef?.srtpFor(callId, caller: caller),
        onLog: _log,
      );
    } on FormatException catch (e) {
      _log('error',
          '$configPath: ${e.message}${e.source == null ? '' : ' (${e.source})'}');
      exitCode = 2;
      return;
    }
    final workers = engine is MediaWorkerPool ? engine.workerCount : 0;
    _log(
      'info',
      workers == 0
          ? 'media relayed on the main isolate'
          : 'media relayed on $workers worker isolate${workers == 1 ? '' : 's'} '
              '(${Platform.numberOfProcessors} CPUs)',
    );
  }

  // Traced per listener, so messages appear exactly as on the wire.
  final sipLog = args.contains('--sip-log');
  final trace = config.sipTrace == null && !sipLog ? null : SipTrace();
  if (sipLog) {
    trace!.events.listen((e) {
      final j = e.toJson(redact: false);
      _log(
          'sip',
          '${j['direction'] == 'out' ? '-->' : '<--'} ${j['transport']} '
              '${j['remote']}\n${(j['message']! as String).trimRight()}');
    });
  }
  // Scanners and password guessing, logged for fail2ban; trunks exempt.
  final guard = SipGuard(
    domains: {
      pbx.domain,
      // Tenants' phone domains and Teams derived trunks are the PBX too.
      for (final t in config.tenants) ...[
        ...t.tenant.domains,
        if (pbx.tenantBaseDomain case final base?) t.tenant.derivedFqdn(base),
      ],
    },
    addresses: {
      if (config.advertiseAddress case final a?) a,
      pbx.bindAddress,
    },
    isTrusted: (address) => stackRef?.router.trunkAt(address) != null,
  );
  guard.events.listen((e) {
    _log('guard', '$e');
    ariLog?.add(AriEvent.guard(
      kind: e.kind,
      address: e.source.address.address,
      port: e.source.port,
      detail: e.detail,
    ));
  });
  final MultiSipTransport transport;
  try {
    transport = await openSipTransports(
      pbx,
      advertisedHost: config.advertiseAddress,
      baseDir: File(configPath).absolute.parent.path,
      trustedCertificates: pbx.tlsTrustedCertificates,
      wrap: (listener) => guard.watch(trace?.tap(listener) ?? listener),
    );
  } on Object catch (e) {
    _log('error', 'cannot open SIP listeners: $e');
    exitCode = 1;
    return;
  }

  SipTraceServer? traceServer;
  if (config.sipTrace case final t?) {
    final context = t.tls
        ? listenerTlsContext(pbx,
            baseDir: File(configPath).absolute.parent.path)
        : null;
    if (t.tls && context == null) {
      _log('error', '$configPath: sipTrace.tls needs a tls or wss listener');
      await transport.close();
      exitCode = 2;
      return;
    }
    traceServer = SipTraceServer(
      trace: trace!.events,
      tokenHashes: t.tokenHashes,
      redact: t.redact,
      maxClients: t.maxClients,
      onLog: _log,
    );
    try {
      await traceServer.start(
        address: InternetAddress(pbx.bindAddress),
        port: t.port,
        context: context,
      );
    } on Object catch (e) {
      _log('error', 'cannot open SIP trace port ${t.port}: $e');
      await transport.close();
      exitCode = 1;
      return;
    }
    _log(
      'info',
      'SIP trace on ${t.tls ? 'wss' : 'ws'}://${pbx.bindAddress}:${t.port}'
          '/sip-trace${t.redact ? '' : ' (unredacted)'}',
    );
  }

  final RtpengineTransport? engineTransport = switch (pbx.media) {
    MediaMode.direct => null,
    MediaMode.rtpengine => HttpRtpengineTransport(baseUri: pbx.rtpengineUrl!),
    MediaMode.inprocess => engine,
  };
  final mediaClient = engineTransport == null
      ? null
      : RtpengineClient(transport: engineTransport);
  final anchor = mediaClient == null
      ? null
      : MediaAnchor(client: mediaClient, defaultFlags: sipPhoneFlags);

  final events = EventBus();
  final callsStarted = <TenantId, int>{};
  events.on<CallStarted>().listen(
        (e) => callsStarted[e.tenant] = (callsStarted[e.tenant] ?? 0) + 1,
      );
  final configDir = File(configPath).absolute.parent.path;
  final cdr = config.cdr;
  // Before the CDR recorder, so ARI clients get a call's CallEnded
  // before its CallRecord.
  if (ariLog != null) {
    events.events.listen((event) {
      ariCalls?.onEvent(event);
      ariLog.add(AriEvent.of(event, calls: ariCalls));
    });
  }
  final recorder = CdrRecorder(
    events,
    sinks: [
      CallbackCdrSink((r) => _log('cdr', '$r')),
      if (ariLog != null)
        CallbackCdrSink((r) {
          ariCdrs?.add(r);
          ariLog.add(AriEvent.cdr(r));
        }),
      if (cdr.csvPath case final csv?)
        CsvCdrSink(File(p.normalize(p.join(configDir, csv)))),
      if (cdr.webhook case final url?)
        WebhookCdrSink(url, headers: cdr.webhookHeaders),
      // Each tenant's own records.
      for (final t in config.tenants) ...[
        if (t.cdr.csvPath case final csv?)
          TenantCdrSink(
            t.tenant.id,
            CsvCdrSink(File(p.normalize(p.join(configDir, csv)))),
          ),
        if (t.cdr.webhook case final url?)
          TenantCdrSink(
            t.tenant.id,
            WebhookCdrSink(url, headers: t.cdr.webhookHeaders),
          ),
      ],
    ],
    onError: (e, st) => _log('error', 'cdr: $e'),
  );
  final stack = PabxSipStack(
    config: pbx,
    dialplanConfig: config.dialplan,
    tenantDialplans: {for (final t in config.tenants) t.tenant.id: t.dialplan},
    store: store,
    transport: transport,
    events: events,
    bodyRewriter: anchor == null ? null : anchorBodyRewriter(anchor),
    media: engineTransport,
    contactHost: config.advertiseAddress,
    onError: (e, st) => _log('error', '$e'),
    log: (m) => _log('info', m),
  );
  events.events.listen((event) {
    _log('event', _describe(event));
    if (event is CallEnded && anchor != null) {
      unawaited(_endMedia(mediaClient!, anchor, event.callId));
    }
  });
  stackRef = stack;
  if (state != null) {
    state.lamps.forEach(stack.lamps.set);
    stack.lamps.changes.listen(
      (_) => unawaited(
        state
            .recordLamps(stack.lamps.all)
            .catchError((Object e) => _log('error', 'state: $e')),
      ),
    );
  }
  stack.trunks.changes.listen((c) {
    _log(c.up ? 'info' : 'warn', '$c');
    ariLog?.add(AriEvent.trunk(c));
  });
  await stack.start();
  if (stack.workers case final w?) {
    _log(
      'info',
      'calls on ${w.workerCount} worker isolate${w.workerCount == 1 ? '' : 's'} '
          '(${Platform.numberOfProcessors} CPUs)',
    );
  }
  engine?.mediaTimeouts.listen((callId) {
    _log('warn',
        'call $callId: no media for ${pbx.mediaTimeout.inSeconds}s, hanging up');
    unawaited(stack.hangup(callId));
  });
  // Keys pressed in calls (RFC 4733), for the ARI and the log.
  engine?.dtmf.listen((d) => events.emit(DtmfReceived(
        d.at,
        callId: d.callId,
        fromCaller: d.caller,
        digit: d.digit,
        duration: d.duration,
        source: d.inband ? DtmfSource.inband : DtmfSource.rfc4733,
      )));

  // Event-loop lag and load, logged every minute (CONCURRENCY.md, C0).
  // Stalls (ticks > 20 ms late) are logged with what the process was
  // doing, at most 10 a minute; on Linux from /proc scheduler stats.
  final sampler = SchedSampler.forThisProcess();
  var stalls = 0;
  final loopLag = LoopLagMonitor(
    sched: sampler?.sample,
    onStall: (s) {
      if (++stalls <= 10) _log('stall', '$s');
    },
  )..start();
  var lastSched = sampler?.sample();
  final statsTimer = Timer.periodic(const Duration(minutes: 1), (_) {
    final now = sampler?.sample();
    final sched = now == null || lastSched == null ? null : now - lastSched!;
    lastSched = now;
    final minuteStalls = stalls;
    stalls = 0;
    _log(
      'stats',
      formatStats(
        loopLag: loopLag.snapshot(reset: true),
        stalls: minuteStalls,
        sched: sched,
        activeCalls: stack.activeCalls,
        ringingCalls: stack.ringingCalls,
        relayedCalls: engine?.callIds.length,
        rssBytes: ProcessInfo.currentRss,
      ),
    );
  });

  AriServer? ariServer;
  if ((config.ari, ariLog) case (final a?, final log?)) {
    final context = a.tls
        ? listenerTlsContext(pbx,
            baseDir: File(configPath).absolute.parent.path)
        : null;
    final mediaWorkers = engine is MediaWorkerPool ? engine.workerCount : 0;
    final sipWorkers = stack.workers?.workerCount ?? 0;
    if (a.tls && context == null) {
      _log('error', '$configPath: ari.tls needs a tls or wss listener');
    } else {
      ariServer = AriServer(
        keys: AriKeyring(a.keys),
        events: log,
        resources: AriResources(
          StackAriPbx(
            stack,
            state: state,
            onError: (e, _) => _log('error', 'state: $e'),
          ),
          ariCalls!,
        ),
        cdrs: ariCdrs,
        maxClients: a.maxClients,
        system: () => ariSystemInfo(
          pbx: pbx,
          startedAt: startedAt,
          activeCalls: stack.activeCalls,
          ringingCalls: stack.ringingCalls,
          mediaWorkers: mediaWorkers,
          sipWorkers: sipWorkers,
        ),
        metrics: (out) => ariPbxMetrics(
          out,
          startedAt: startedAt,
          activeCalls: stack.activeCalls,
          ringingCalls: stack.ringingCalls,
          relayedCalls: engine?.callIds.length,
          loopLag: loopLag.snapshot(),
          rssBytes: ProcessInfo.currentRss,
          mediaWorkers: mediaWorkers,
          sipWorkers: sipWorkers,
          tenantCalls: ariCalls.countByTenant(),
          tenantCallsStarted: callsStarted,
        ),
        onLog: _log,
      );
      try {
        await ariServer.start(
          address: InternetAddress(pbx.bindAddress),
          port: a.port,
          context: context,
        );
        _log(
          'info',
          'ARI on ${a.tls ? 'https' : 'http'}://${pbx.bindAddress}:${a.port}'
              '/ari/ (${a.keys.length} key${a.keys.length == 1 ? '' : 's'})',
        );
      } on Object catch (e) {
        _log('error', 'cannot open ARI port ${a.port}: $e');
        ariServer = null;
      }
    }
  }

  TurnServer? turnServer;
  if (config.turn case final t?) {
    final baseDir = File(configPath).absolute.parent.path;
    try {
      turnServer = await startTurnServer(
        t,
        pbx,
        advertiseAddress: config.advertiseAddress,
        tlsContext: t.tlsPort == null
            ? null
            : listenerTlsContext(pbx, baseDir: baseDir),
        baseDir: baseDir,
      );
      _log(
        'info',
        'TURN on ${[
          if (t.udpPort case final p?) 'udp:$p',
          if (t.tcpPort case final p?) 'tcp:$p',
          if (t.tlsPort case final p?) 'tls:$p',
        ].join(', ')} (relays to the media ports only)',
      );
    } on Object catch (e) {
      _log('error', 'cannot start TURN: $e');
    }
  }

  // Registrar bindings expire lazily; sweeping publishes the expiries.
  final sweeper = Timer.periodic(
    const Duration(seconds: 30),
    (_) => unawaited(stack.locations.sweep(DateTime.now())),
  );

  _log(
    'info',
    'dart_pabx ${pbx.domain} listening on '
        '${pbx.listeners.map((l) => '${l.transport.name}://${pbx.bindAddress}:${l.port}').join(', ')}, media ${pbx.media.name}, '
        '${config.extensions.length} extensions, ${config.trunks.length} trunks'
        '${cdr.enabled ? ', CDRs to ${[
            if (cdr.csvPath != null) cdr.csvPath,
            if (cdr.webhook != null) cdr.webhook
          ].join(' and ')}' : ''}',
  );

  final stop = Completer<void>();
  final subs = [
    for (final signal in [
      ProcessSignal.sigint,
      if (!Platform.isWindows) ProcessSignal.sigterm,
    ])
      signal.watch().listen((sig) {
        if (!stop.isCompleted) {
          _log('info', 'received $sig, shutting down');
          stop.complete();
        }
      }),
  ];
  await stop.future;

  sweeper.cancel();
  statsTimer.cancel();
  loopLag.stop();
  for (final s in subs) {
    await s.cancel();
  }
  await ariServer?.close();
  await turnServer?.close();
  await stack.stop();
  await engine?.close();
  await traceServer?.close();
  await transport.close();
  await trace?.close();
  await guard.close();
  await snapshot?.save(store);
  await recorder.close();
  await events.close();
  await ariLog?.close();
  _log('info', 'stopped');
}

/// Logs the call's relay counters, then releases its media.
Future<void> _endMedia(
  RtpengineClient client,
  MediaAnchor anchor,
  String callId,
) async {
  try {
    final legs = (await client.getCall(callId)).legStats;
    _log(
      'media',
      'call $callId: ${[
        for (final MapEntry(key: tag, value: s) in legs.entries)
          '$tag in ${s.packetsIn} out ${s.packetsOut} '
              'dropped ${s.packetsDropped}',
      ].join('; ')}',
    );
  } on RtpengineException {
    // Never anchored (rejected before an offer) or already deleted.
  } on Object catch (e) {
    _log('error', 'media stats: $e');
  }
  try {
    await anchor.tearDown(callId);
  } on Object catch (e) {
    _log('error', 'media teardown: $e');
  }
}

String? _option(List<String> args, String name) {
  for (var i = 0; i < args.length; i++) {
    if (args[i] == name && i + 1 < args.length) return args[i + 1];
    if (args[i].startsWith('$name=')) return args[i].substring(name.length + 1);
  }
  return null;
}

void _log(String level, String message) => stdout.writeln(
      '${DateTime.now().toUtc().toIso8601String()} '
      '${level.padRight(5)} $message',
    );

String _describe(PabxEvent event) => switch (event) {
      DeviceRegistered(:final extension, :final contact, :final expires) =>
        'registered $extension at $contact for ${expires.inSeconds}s',
      DeviceUnregistered(:final extension, :final contact) =>
        'unregistered $extension at $contact',
      CallStarted(:final callId, :final from, :final to) =>
        'call $callId started: $from -> $to',
      CallAnswered(:final callId, :final answeredBy, :final pickedUp) =>
        'call $callId ${pickedUp ? 'picked up' : 'answered'}'
            '${answeredBy == null ? '' : ' by $answeredBy'}',
      CallParked(:final callId, :final slot, :final parkedBy) =>
        'call $callId parked in $slot${parkedBy == null ? '' : ' by $parkedBy'}',
      CallTransferred(
        :final callId,
        :final callerReplaced,
        :final connectedTo,
        :final joinedCallId,
      ) =>
        'call $callId transferred: ${callerReplaced ? 'caller' : 'callee'} '
            'now ${connectedTo ?? 'external'}'
            '${joinedCallId == null ? '' : ' (joined $joinedCallId)'}',
      CallEnded(:final callId, :final disposition, :final sipStatus) =>
        'call $callId ended: ${disposition.name}'
            '${sipStatus == null ? '' : ' ($sipStatus)'}',
      DtmfReceived(
        :final callId,
        :final fromCaller,
        :final digit,
        :final source,
      ) =>
        'call $callId: ${fromCaller ? 'caller' : 'callee'} pressed $digit '
            '(${source.name})',
    };
