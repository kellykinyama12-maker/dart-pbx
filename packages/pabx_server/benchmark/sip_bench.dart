// SIP signalling benchmark: a SIPp-style load generator against the real
// PabxSipStack, both on loopback UDP.
//
//   dart run benchmark/sip_bench.dart --cps 100 --seconds 10 --hold 2000
//       [--sip-workers N]
//
// The PBX runs on this isolate (media: direct, so only signalling is
// measured), its calls on N call worker isolates (default 0: here too);
// the generator on a second isolate. Callee phones register
// with digest first. Each call then is a real phone's call: INVITE, 407,
// ACK, INVITE with Proxy-Authorization, 100, 180, 200, ACK, a hold of
// --hold ms, BYE, 200; the PBX forwards it to a callee that answers at
// once. Reports calls offered and completed, failures by status, setup
// latency (first INVITE to its 200) and the PBX's event-loop lag.
//
// AOT on Linux, cross-compiled from any host:
//
//   dart compile exe --target-os=linux --target-arch=x64 \
//       benchmark/sip_bench.dart -o build/linux/sip_bench

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:pabx_metrics/pabx_metrics.dart';
import 'package:pabx_server/pabx_server.dart';
import 'package:pabx_store/pabx_store.dart';
import 'package:sip_auth/sip_auth.dart';
import 'package:sip_core/sip_core.dart';

const _domain = 'bench.test';

final class SipBenchResult {
  SipBenchResult({
    required this.cps,
    required this.seconds,
    this.sipWorkers = 0,
    required this.offered,
    required this.completed,
    required this.failures,
    required List<int> setupMicros,
    required this.loopLag,
    required this.generatorLagP99,
  }) : setup = List.unmodifiable(setupMicros.toList()..sort());

  final int cps;
  final int seconds;
  final int sipWorkers;
  final int offered;
  final int completed;

  /// Failed calls by reason (a SIP status, or `timeout`).
  final Map<String, int> failures;

  /// Setup latencies in µs, sorted.
  final List<int> setup;
  final LatencySnapshot loopLag;

  /// The generator's own loop lag p99 (µs): if this is high, the
  /// generator, not the PBX, is the bottleneck and the run is invalid.
  final int generatorLagP99;

  int get failed => failures.values.fold(0, (a, b) => a + b);
  double get failureRate => offered == 0 ? 0 : failed / offered;
  int percentile(double p) => setup.isEmpty
      ? 0
      : setup[(setup.length * p).floor().clamp(0, setup.length - 1)];

  @override
  String toString() => 'sip bench: $cps cps for ${seconds}s'
      '${sipWorkers == 0 ? '' : ' on $sipWorkers call workers'}, '
      'offered $offered, completed $completed, '
      'failed ${(failureRate * 100).toStringAsFixed(2)} %'
      '${failures.isEmpty ? '' : ' $failures'}, setup µs '
      'p50 ${percentile(0.5)} p90 ${percentile(0.9)} p99 ${percentile(0.99)} '
      'max ${setup.isEmpty ? 0 : setup.last}, loop lag $loopLag, '
      'generator lag p99 ${(generatorLagP99 / 1000).toStringAsFixed(1)} ms';
}

Future<SipBenchResult> runSipBench({
  int cps = 100,
  int seconds = 10,
  int holdMs = 2000,
  int callers = 50,
  int callees = 50,
  int sipWorkers = 0,
}) async {
  final lo = InternetAddress.loopbackIPv4;
  final probe = await RawDatagramSocket.bind(lo, 0);
  final port = probe.port;
  probe.close();

  final config = PabxServerConfig.parseYaml('''
pbx:
  domain: $_domain
  bindAddress: 127.0.0.1
  listeners:
    - {transport: udp, port: $port}
  media: direct
  sipWorkers: $sipWorkers
extensions:
${[
    for (var i = 0; i < callers; i++)
      "  - {number: '${3000 + i}', sipUser: c$i, password: pw-c$i}",
    for (var i = 0; i < callees; i++)
      "  - {number: '${4000 + i}', sipUser: r$i, password: pw-r$i}",
  ].join('\n')}
''');
  final store = InMemoryPabxStore();
  await config.seed(store);
  final transport = await openSipTransports(config.pbx);
  final stack = PabxSipStack(
    config: config.pbx,
    dialplanConfig: config.dialplan,
    store: store,
    transport: transport,
  );
  await stack.start();

  final fromGen = ReceivePort();
  final lag = LoopLagMonitor();
  try {
    final messages = StreamIterator(fromGen);
    await Isolate.spawn(
      _generator,
      (fromGen.sendPort, port, callers, callees, cps, seconds, holdMs),
      debugName: 'sip-generator',
    );
    await messages.moveNext();
    if (messages.current != 'ready') {
      throw StateError('generator: ${messages.current}');
    }
    lag.start();
    await messages.moveNext();
    lag.stop();
    final (offered, completed, failures, setup, genLag) =
        messages.current as (int, int, Map<String, int>, Uint32List, int);
    return SipBenchResult(
      cps: cps,
      seconds: seconds,
      sipWorkers: sipWorkers,
      offered: offered,
      completed: completed,
      failures: failures,
      setupMicros: setup,
      loopLag: lag.snapshot(),
      generatorLagP99: genLag,
    );
  } finally {
    fromGen.close();
    await stack.stop();
    await transport.close();
  }
}

// ---------------------------------------------------------------------------
// The generator isolate.

final class _Call {
  _Call(this.callId, this.caller, this.callee, this.startedAt);

  final String callId;
  final _Ua caller;
  final String callee;
  final int startedAt;
  final String fromTag = _token();
  var cseq = 1;
  var branch = '';
  String? toTag;
  String? remoteTarget;
  var stage = 'invite';
}

final class _Ua {
  _Ua(this.user, this.socket);

  final String user;
  final RawDatagramSocket socket;
  final List<Uint8List> _queue = [];

  int get port => socket.port;

  void send(String msg, int pbxPort) {
    final bytes = Uint8List.fromList(utf8.encode(msg));
    if (_queue.isNotEmpty ||
        socket.send(bytes, InternetAddress.loopbackIPv4, pbxPort) == 0) {
      _queue.add(bytes);
      socket.writeEventsEnabled = true;
    }
  }

  void flush(int pbxPort) {
    while (_queue.isNotEmpty) {
      if (socket.send(_queue.first, InternetAddress.loopbackIPv4, pbxPort) ==
          0) {
        return;
      }
      _queue.removeAt(0);
    }
  }
}

var _counter = 0;
String _token() => '${DateTime.now().microsecondsSinceEpoch.toRadixString(36)}'
    '${(_counter++).toRadixString(36)}';

const _sdp = 'v=0\r\no=- 1 1 IN IP4 127.0.0.1\r\ns=-\r\n'
    'c=IN IP4 127.0.0.1\r\nt=0 0\r\nm=audio 40000 RTP/AVP 0\r\n'
    'a=rtpmap:0 PCMU/8000\r\n';

String? _header(SipMessage m, String name) => m.firstHeader(name)?.value();

String _register(_Ua ua, {required int cseq, String? auth}) =>
    'REGISTER sip:$_domain SIP/2.0\r\n'
    'Via: SIP/2.0/UDP 127.0.0.1:${ua.port};branch=z9hG4bK${_token()};rport\r\n'
    'Max-Forwards: 70\r\n'
    'From: <sip:${ua.user}@$_domain>;tag=reg${ua.user}\r\n'
    'To: <sip:${ua.user}@$_domain>\r\n'
    'Call-ID: reg-${ua.user}@bench\r\n'
    'CSeq: $cseq REGISTER\r\n'
    'Contact: <sip:${ua.user}@127.0.0.1:${ua.port}>\r\n'
    'Expires: 3600\r\n'
    '${auth == null ? '' : 'Authorization: $auth\r\n'}'
    'Content-Length: 0\r\n\r\n';

Future<void> _generator((SendPort, int, int, int, int, int, int) args) async {
  final (toMain, pbxPort, callerCount, calleeCount, cps, seconds, holdMs) =
      args;
  final lo = InternetAddress.loopbackIPv4;
  final clock = Stopwatch()..start();
  final responder = DigestResponder();
  const parser = SipParser();

  final calls = <String, _Call>{};
  // Callee side: To-tags per Call-ID, so retransmissions answer alike.
  final calleeTags = <String, String>{};
  final registered = <String, Completer<void>>{};
  final setup = <int>[];
  final failures = <String, int>{};
  var completed = 0;

  void fail(_Call call, String reason) {
    if (calls.remove(call.callId) == null) return;
    failures[reason] = (failures[reason] ?? 0) + 1;
  }

  String via(_Ua ua, String branch) =>
      'Via: SIP/2.0/UDP 127.0.0.1:${ua.port};branch=z9hG4bK$branch;rport\r\n';

  void sendInvite(_Call call, {String? auth}) {
    final ua = call.caller;
    call.branch = _token();
    ua.send(
      'INVITE sip:${call.callee}@$_domain SIP/2.0\r\n'
      '${via(ua, call.branch)}'
      'Max-Forwards: 70\r\n'
      'From: <sip:${ua.user}@$_domain>;tag=${call.fromTag}\r\n'
      'To: <sip:${call.callee}@$_domain>\r\n'
      'Call-ID: ${call.callId}\r\n'
      'CSeq: ${call.cseq} INVITE\r\n'
      'Contact: <sip:${ua.user}@127.0.0.1:${ua.port}>\r\n'
      '${auth == null ? '' : 'Proxy-Authorization: $auth\r\n'}'
      'Content-Type: application/sdp\r\n'
      'Content-Length: ${_sdp.length}\r\n\r\n$_sdp',
      pbxPort,
    );
  }

  /// ACK (same branch for a non-2xx, new for a 2xx) and BYE.
  void sendInDialog(_Call call, String method, {required bool newBranch}) {
    final ua = call.caller;
    if (newBranch) call.branch = _token();
    final uri = call.remoteTarget ?? 'sip:${call.callee}@$_domain';
    ua.send(
      '$method $uri SIP/2.0\r\n'
      '${via(ua, call.branch)}'
      'Max-Forwards: 70\r\n'
      'From: <sip:${ua.user}@$_domain>;tag=${call.fromTag}\r\n'
      'To: <sip:${call.callee}@$_domain>;tag=${call.toTag}\r\n'
      'Call-ID: ${call.callId}\r\n'
      'CSeq: ${call.cseq} $method\r\n'
      'Content-Length: 0\r\n\r\n',
      pbxPort,
    );
  }

  void onCallerMessage(_Ua ua, SipMessage m) {
    if (m is! SipResponse) return;
    final call = calls[_header(m, 'call-id') ?? ''];
    if (call == null) return;
    final method = (_header(m, 'cseq') ?? '').split(' ').last;
    final code = m.statusCode;
    if (method == 'INVITE') {
      if (code < 200) return;
      call.toTag = RegExp(r'tag=([^;>\s]+)')
          .firstMatch(_header(m, 'to') ?? '')
          ?.group(1);
      if (code == 407 && call.stage == 'invite') {
        sendInDialog(call, 'ACK', newBranch: false);
        final answer = responder.answer(
          challenge: AuthHeader.parse(_header(m, 'proxy-authenticate')!),
          method: 'INVITE',
          digestUri: 'sip:${call.callee}@$_domain',
          username: ua.user,
          password: 'pw-${ua.user}',
        );
        call
          ..stage = 'auth'
          ..cseq += 1
          ..toTag = null;
        sendInvite(call, auth: '$answer');
        return;
      }
      if (code >= 300) {
        sendInDialog(call, 'ACK', newBranch: false);
        fail(call, '$code');
        return;
      }
      if (call.stage == 'auth') {
        call.stage = 'up';
        setup.add(clock.elapsedMicroseconds - call.startedAt);
        call.remoteTarget = RegExp(r'<([^>]+)>')
            .firstMatch(_header(m, 'contact') ?? '')
            ?.group(1);
      }
      // ACK every 2xx, retransmissions too.
      sendInDialog(call, 'ACK', newBranch: true);
      if (call.stage == 'up') {
        call.stage = 'held';
        Timer(Duration(milliseconds: holdMs), () {
          if (calls[call.callId] != call) return;
          call
            ..stage = 'bye'
            ..cseq += 1;
          sendInDialog(call, 'BYE', newBranch: true);
        });
      }
    } else if (method == 'BYE' && call.stage == 'bye' && code >= 200) {
      calls.remove(call.callId);
      if (code < 300) {
        completed++;
      } else {
        failures['BYE $code'] = (failures['BYE $code'] ?? 0) + 1;
      }
    }
  }

  void onCalleeMessage(_Ua ua, SipMessage m) {
    if (m is SipResponse) {
      if (!(_header(m, 'cseq')?.endsWith('REGISTER') ?? false)) return;
      if (m.statusCode == 401) {
        final answer = responder.answer(
          challenge: AuthHeader.parse(_header(m, 'www-authenticate')!),
          method: 'REGISTER',
          digestUri: 'sip:$_domain',
          username: ua.user,
          password: 'pw-${ua.user}',
        );
        ua.send(_register(ua, cseq: 2, auth: '$answer'), pbxPort);
      } else if (m.statusCode == 200) {
        final done = registered[ua.user];
        if (done != null && !done.isCompleted) done.complete();
      }
      return;
    }
    final req = m as SipRequest;
    final callId = _header(m, 'call-id')!;
    String reply(int code, String reason, {String body = ''}) {
      final tag = calleeTags.putIfAbsent(callId, _token);
      final to = _header(m, 'to')!;
      return 'SIP/2.0 $code $reason\r\n'
          '${[
        for (final h in m.headersOf('via')) 'Via: ${h.value()}\r\n'
      ].join()}'
          'From: ${_header(m, 'from')}\r\n'
          'To: ${to.contains('tag=') ? to : '$to;tag=$tag'}\r\n'
          'Call-ID: $callId\r\n'
          'CSeq: ${_header(m, 'cseq')}\r\n'
          '${code == 200 && req.method == 'INVITE' ? 'Contact: <sip:${ua.user}@127.0.0.1:${ua.port}>\r\n' : ''}'
          '${body.isEmpty ? '' : 'Content-Type: application/sdp\r\n'}'
          'Content-Length: ${body.length}\r\n\r\n$body';
    }

    switch (req.method) {
      case 'INVITE':
        ua
          ..send(reply(180, 'Ringing'), pbxPort)
          ..send(reply(200, 'OK', body: _sdp), pbxPort);
      case 'BYE':
        ua.send(reply(200, 'OK'), pbxPort);
        calleeTags.remove(callId);
      case 'CANCEL' || 'OPTIONS' || 'NOTIFY':
        ua.send(reply(200, 'OK'), pbxPort);
    }
  }

  Future<_Ua> ua(String user, void Function(_Ua, SipMessage) handler) async {
    // reuseAddress (the default) lets Linux give two port-0 sockets the
    // same port; one then gets the other's responses (one UA's calls,
    // ~2 % of a run, failed with 403s and timeouts).
    final u = _Ua(
      user,
      await RawDatagramSocket.bind(lo, 0, reuseAddress: false),
    );
    u.socket.listen((e) {
      if (e == RawSocketEvent.write) u.flush(pbxPort);
      if (e != RawSocketEvent.read) return;
      Datagram? dg;
      while ((dg = u.socket.receive()) != null) {
        try {
          handler(u, parser.parse(dg!.data));
        } on Object {
          // A malformed message counts as nothing.
        }
      }
    });
    return u;
  }

  final callerUas = [
    for (var i = 0; i < callerCount; i++) await ua('c$i', onCallerMessage),
  ];
  final calleeUas = [
    for (var i = 0; i < calleeCount; i++) await ua('r$i', onCalleeMessage),
  ];
  for (final u in calleeUas) {
    registered[u.user] = Completer<void>();
    u.send(_register(u, cseq: 1), pbxPort);
  }
  try {
    await Future.wait([for (final c in registered.values) c.future])
        .timeout(const Duration(seconds: 30));
  } on TimeoutException {
    toMain.send('callees failed to register');
    return;
  }
  toMain.send('ready');
  final genLag = LoopLagMonitor()..start();

  var offered = 0;
  var owed = 0.0;
  final start = clock.elapsed;
  while (clock.elapsed - start < Duration(seconds: seconds)) {
    owed += cps / 100;
    for (; owed >= 1; owed--) {
      final call = _Call(
        'bench-$offered-${_token()}',
        callerUas[offered % callerUas.length],
        '${4000 + offered % calleeCount}',
        clock.elapsedMicroseconds,
      );
      calls[call.callId] = call;
      sendInvite(call);
      offered++;
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  // Let the last calls finish: hold time plus slack.
  final deadline = clock.elapsed + Duration(milliseconds: holdMs + 5000);
  while (calls.isNotEmpty && clock.elapsed < deadline) {
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
  for (final call in calls.values.toList()) {
    fail(call, 'timeout (${call.stage})');
  }
  for (final u in [...callerUas, ...calleeUas]) {
    u.socket.close();
  }
  genLag.stop();
  toMain.send((
    offered,
    completed,
    failures,
    Uint32List.fromList(setup),
    genLag.snapshot().p99,
  ));
}

Future<void> main(List<String> args) => runZonedGuarded(
      () => _main(args),
      (e, st) {
        // A crash under load must be visible, not just exit 255.
        stderr.writeln('sip bench: uncaught error: $e\n$st');
        exit(70);
      },
    )!;

Future<void> _main(List<String> args) async {
  String? opt(String name) {
    final i = args.indexOf('--$name');
    return i >= 0 && i + 1 < args.length ? args[i + 1] : null;
  }

  final result = await runSipBench(
    cps: int.parse(opt('cps') ?? '100'),
    seconds: int.parse(opt('seconds') ?? '10'),
    holdMs: int.parse(opt('hold') ?? '2000'),
    sipWorkers: int.parse(opt('sip-workers') ?? '0'),
  );
  stdout.writeln(result);
  // exit() does not wait for a piped stdout; the result line was lost.
  await stdout.flush();
  // The stack's timers (registration sweeps, transactions) would keep
  // the process alive.
  exit(0);
}
