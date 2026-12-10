import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// The skip reason for tests that need call state shared by all calls:
/// busy extensions, pickup, park slots, lamps, joining two calls, ring
/// group rotation. With call workers (`PBX_SIP_WORKERS` not 0) each
/// worker knows only its own calls until docs/plans/CONCURRENCY.md C4
/// stage S2; `null` (run) otherwise.
final String? needsSharedCallState =
    (Platform.environment['PBX_SIP_WORKERS'] ?? '0') == '0'
    ? null
    : 'needs call state shared across call workers (C4 S2)';

/// A real `pabx_server` process on a loopback UDP port, started from the
/// dart_pabx workspace with a generated YAML config.
final class PbxProcess {
  PbxProcess._(this.port, this.ports, this._process, this._dir);

  /// The dart_pabx workspace root: the nearest directory above the
  /// current directory or the running executable whose pubspec declares
  /// `dart_pabx_workspace`. A desktop test app does not run from the
  /// project folder, so both starting points are tried.
  static String findWorkspace() {
    for (final start in [
      Directory.current,
      File(Platform.resolvedExecutable).parent,
    ]) {
      Directory? dir = start.absolute;
      while (dir != null) {
        final pubspec = File('${dir.path}/pubspec.yaml');
        if (pubspec.existsSync() &&
            pubspec.readAsStringSync().contains('name: dart_pabx_workspace')) {
          return dir.path;
        }
        final parent = dir.parent;
        dir = parent.path == dir.path ? null : parent;
      }
    }
    throw StateError(
      'dart_pabx workspace not found above ${Directory.current}',
    );
  }

  /// The UDP listener's port.
  final int port;

  /// Listener port per transport (udp, 	cp, 	ls, ws, wss).
  final Map<String, int> ports;

  /// The serverUri a flutter_sip_ua account uses to reach the PBX over
  /// [transport].
  Uri serverUri(String transport) {
    final port = ports[transport]!;
    return switch (transport) {
      'udp' => Uri.parse('sip:127.0.0.1:$port'),
      'tcp' || 'tls' => Uri.parse('sip:127.0.0.1:$port;transport=$transport'),
      _ => Uri.parse('$transport://127.0.0.1:$port'),
    };
  }

  final Process _process;
  final Directory _dir;

  /// Holds the generated config; relative paths in it (e.g. `cdr.csv`)
  /// resolve here. Deleted by [stop].
  Directory get dir => _dir;
  final List<String> output = [];
  final StreamController<String> _lines = StreamController.broadcast();

  /// Lines logged as `event` by the server, without the timestamp.
  Iterable<String> get events sync* {
    for (final line in output) {
      final i = line.indexOf(' event ');
      if (i >= 0) yield line.substring(i + 7);
    }
  }

  /// Start the server with [configBody] appended to a generated `pbx:`
  /// section (domain, loopback bind, a free port per transport in
  /// [transports]). TLS and WSS use the self-signed test certificate in
  /// pabx_server's test fixtures. [media] is `direct` or `inprocess`
  /// (the PBX relays RTP); it defaults to `PBX_MEDIA` from the environment,
  /// so `PBX_MEDIA=inprocess flutter test` runs every suite through the
  /// PBX's media engine. `PBX_MEDIA_WORKERS` and `PBX_SIP_WORKERS` set
  /// `mediaWorkers` (default auto) and `sipWorkers` (default 0: calls on
  /// the main isolate). [workspace] is the dart_pabx root.
  static Future<PbxProcess> start({
    required String workspace,
    required String domain,
    required String configBody,
    int ringTimeoutSeconds = 30,
    Set<String> transports = const {'udp'},
    String? media,
  }) async {
    media ??= Platform.environment['PBX_MEDIA'] ?? 'direct';
    final probe = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = probe.port;
    probe.close();
    final ports = <String, int>{'udp': port};
    for (final t in transports.where((t) => t != 'udp')) {
      final s = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      ports[t] = s.port;
      await s.close();
    }
    final dir = await Directory.systemTemp.createTemp('pabx_interop');
    final fixtures = '$workspace/packages/pabx_server/test/fixtures';
    for (final name in ['server_cert.pem', 'server_key.pem']) {
      File('$fixtures/$name').copySync('${dir.path}/$name');
    }
    final listeners = [
      for (final MapEntry(key: t, value: p) in ports.entries)
        if (t == 'tls' || t == 'wss')
          '    - {transport: $t, port: $p, certificate: server_cert.pem, '
              'privateKey: server_key.pem}'
        else
          '    - {transport: $t, port: $p}',
    ].join('\n');
    final config = File('${dir.path}/pabx.yaml')
      ..writeAsStringSync('''
pbx:
  domain: $domain
  bindAddress: 127.0.0.1
  sipPort: $port
  listeners:
$listeners
  ringTimeoutSeconds: $ringTimeoutSeconds
  media: $media
  mediaWorkers: ${Platform.environment['PBX_MEDIA_WORKERS'] ?? 'auto'}
  sipWorkers: ${Platform.environment['PBX_SIP_WORKERS'] ?? '0'}
$configBody
''');
    final process = await Process.start(
      'dart',
      [
        'run',
        'pabx_server:pabx_server',
        '--config',
        config.path,
        // Every SIP message in the output (printed when a test fails).
        if (Platform.environment['PBX_SIP_LOG'] == '1') '--sip-log',
      ],
      workingDirectory: workspace,
      runInShell: true,
    );
    final pbx = PbxProcess._(port, ports, process, dir);
    void onLine(String line) {
      pbx.output.add(line);
      // stdout can still deliver lines after stop() closed the stream.
      if (!pbx._lines.isClosed) pbx._lines.add(line);
    }

    process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(onLine);
    process.stderr
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(onLine);
    await pbx
        .waitForLine((l) => l.contains('listening on'))
        .timeout(
          const Duration(minutes: 2),
          onTimeout: () => throw StateError(
            'pabx_server did not start:\n${pbx.output.join('\n')}',
          ),
        );
    return pbx;
  }

  /// Position in [output]; pass to `since:` to ignore earlier lines.
  int mark() => output.length;

  /// Completes with the first output line at or after [since] (including
  /// future lines) matching [test].
  Future<String> waitForLine(bool Function(String line) test, {int since = 0}) {
    // Synchronous check-then-subscribe: no line can arrive in between.
    for (final l in output.skip(since)) {
      if (test(l)) return Future.value(l);
    }
    return _lines.stream.firstWhere(test);
  }

  /// Completes when the server logs an event containing [text] at or after
  /// [since].
  Future<void> waitForEvent(
    String text, {
    int since = 0,
    Duration timeout = const Duration(seconds: 15),
  }) =>
      waitForLine(
        (l) => l.contains(' event ') && l.contains(text),
        since: since,
      ).timeout(
        timeout,
        onTimeout: () => throw TimeoutException(
          'no event "$text"; events so far:\n${events.join('\n')}',
        ),
      );

  static final _callEvent = RegExp(r' event call (\S+) (started|ended):');

  /// Ids of calls logged as started at or after [since] that have not
  /// ended.
  Set<String> openCalls({int since = 0}) {
    final open = <String>{};
    for (final line in output.skip(since)) {
      final m = _callEvent.firstMatch(line);
      if (m == null) continue;
      m[2] == 'started' ? open.add(m[1]!) : open.remove(m[1]);
    }
    return open;
  }

  /// Waits until every call started at or after [since] has ended in the
  /// PBX, so the next test starts with nothing ringing (a call left
  /// ringing would be picked up by the next test's `*8`). Throws if
  /// calls are still open after [timeout].
  Future<void> expectNoOpenCalls({
    int since = 0,
    Duration timeout = const Duration(seconds: 10),
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (openCalls(since: since).isNotEmpty) {
      if (DateTime.now().isAfter(deadline)) {
        throw StateError(
          'calls still open in the PBX after the test: '
          '${openCalls(since: since).join(', ')}',
        );
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }

  Future<void> stop() async {
    _process.kill(ProcessSignal.sigint);
    await _process.exitCode.timeout(
      const Duration(seconds: 10),
      onTimeout: () {
        _process.kill();
        return -1;
      },
    );
    await _lines.close();
    await _dir.delete(recursive: true);
  }
}
