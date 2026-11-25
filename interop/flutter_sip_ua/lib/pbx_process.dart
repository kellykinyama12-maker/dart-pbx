import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// A real `pabx_server` process on a loopback UDP port, started from the
/// dart_pabx workspace with a generated YAML config.
final class PbxProcess {
  PbxProcess._(this.port, this._process, this._dir);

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

  final int port;
  final Process _process;
  final Directory _dir;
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
  /// section (domain, loopback bind, a free port). [workspace] is the
  /// dart_pabx root.
  static Future<PbxProcess> start({
    required String workspace,
    required String domain,
    required String configBody,
    int ringTimeoutSeconds = 30,
  }) async {
    final probe = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = probe.port;
    probe.close();
    final dir = await Directory.systemTemp.createTemp('pabx_interop');
    final config = File('${dir.path}/pabx.yaml')
      ..writeAsStringSync('''
pbx:
  domain: $domain
  bindAddress: 127.0.0.1
  sipPort: $port
  ringTimeoutSeconds: $ringTimeoutSeconds
$configBody
''');
    final process = await Process.start(
      'dart',
      ['run', 'pabx_server:pabx_server', '--config', config.path],
      workingDirectory: workspace,
      runInShell: true,
    );
    final pbx = PbxProcess._(port, process, dir);
    void onLine(String line) {
      pbx.output.add(line);
      pbx._lines.add(line);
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
