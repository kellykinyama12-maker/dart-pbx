import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// A headless Chrome or Edge, driven over the DevTools protocol: pages
/// that run scripts. Its microphone is Chromium's fake device (a beep),
/// allowed without a prompt, so WebRTC calls carry audio unattended.
final class HeadlessBrowser {
  HeadlessBrowser._(this._process, this._profile, this.devToolsPort);

  /// Chrome or Edge on this machine (`CHROME_PATH` first), or null.
  static String? find() {
    final env = Platform.environment['CHROME_PATH'];
    if (env != null && File(env).existsSync()) return env;
    final candidates = Platform.isWindows
        ? [
            for (final base in [
              Platform.environment['ProgramFiles'],
              Platform.environment['ProgramFiles(x86)'],
              Platform.environment['LOCALAPPDATA'],
            ])
              if (base != null) ...[
                '$base\\Google\\Chrome\\Application\\chrome.exe',
                '$base\\Microsoft\\Edge\\Application\\msedge.exe',
              ],
          ]
        : Platform.isMacOS
        ? [
            '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
            '/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge',
          ]
        : [
            '/usr/bin/google-chrome',
            '/usr/bin/chromium',
            '/usr/bin/chromium-browser',
            '/usr/bin/microsoft-edge',
          ];
    for (final c in candidates) {
      if (File(c).existsSync()) return c;
    }
    return null;
  }

  static Future<HeadlessBrowser> launch(String executable) async {
    final profile = await Directory.systemTemp.createTemp('pabx_browser');
    final process = await Process.start(executable, [
      '--headless=new',
      '--remote-debugging-port=0',
      '--user-data-dir=${profile.path}',
      '--no-first-run',
      '--no-default-browser-check',
      '--disable-extensions',
      '--use-fake-device-for-media-stream',
      '--use-fake-ui-for-media-stream',
      '--autoplay-policy=no-user-gesture-required',
      // The PBX is on 127.0.0.1 here.
      '--allow-loopback-in-peer-connection',
      '--disable-features=WebRtcHideLocalIpsWithMdns',
      'about:blank',
    ]);
    unawaited(process.stdout.drain<void>());
    unawaited(process.stderr.drain<void>());
    final portFile = File(
      '${profile.path}${Platform.pathSeparator}DevToolsActivePort',
    );
    final deadline = DateTime.now().add(const Duration(seconds: 30));
    while (!portFile.existsSync() || portFile.readAsLinesSync().length < 2) {
      if (DateTime.now().isAfter(deadline)) {
        process.kill();
        throw StateError('the browser never opened its DevTools port');
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    return HeadlessBrowser._(
      process,
      profile,
      int.parse(portFile.readAsLinesSync().first),
    );
  }

  final Process _process;
  final Directory _profile;
  final int devToolsPort;
  final List<BrowserPage> _pages = [];

  /// A new tab at [url].
  Future<BrowserPage> open(Uri url) async {
    final http = HttpClient();
    try {
      final req = await http.openUrl(
        'PUT',
        Uri.parse('http://127.0.0.1:$devToolsPort/json/new?$url'),
      );
      final target =
          jsonDecode(await (await req.close()).transform(utf8.decoder).join())
              as Map<String, Object?>;
      final page = BrowserPage._(
        await WebSocket.connect(target['webSocketDebuggerUrl']! as String),
      );
      _pages.add(page);
      await page._send('Runtime.enable');
      return page;
    } finally {
      http.close();
    }
  }

  Future<void> close() async {
    for (final p in _pages) {
      await p._ws.close();
    }
    // On Windows msedge.exe/chrome.exe hand over to a browser process of
    // their own: killing [_process] leaves it running. Closing it over
    // the DevTools protocol ends the real one.
    try {
      final http = HttpClient();
      try {
        final req = await http.getUrl(
          Uri.parse('http://127.0.0.1:$devToolsPort/json/version'),
        );
        final version =
            jsonDecode(await (await req.close()).transform(utf8.decoder).join())
                as Map<String, Object?>;
        final ws = await WebSocket.connect(
          version['webSocketDebuggerUrl']! as String,
        );
        ws.add(jsonEncode({'id': 1, 'method': 'Browser.close'}));
        await ws.first.timeout(const Duration(seconds: 5));
        await ws.close();
      } finally {
        http.close();
      }
    } on Object {
      // Already gone, or not answering: killed below.
    }
    _process.kill();
    await _process.exitCode.timeout(
      const Duration(seconds: 10),
      onTimeout: () {
        _process.kill(ProcessSignal.sigkill);
        return -1;
      },
    );
    // The profile is free once the browser process is gone.
    for (var i = 0; i < 40; i++) {
      try {
        await _profile.delete(recursive: true);
        return;
      } on FileSystemException {
        await Future<void>.delayed(const Duration(milliseconds: 250));
      }
    }
  }
}

/// One tab.
final class BrowserPage {
  BrowserPage._(this._ws) {
    _ws.listen((m) {
      final msg = jsonDecode(m as String) as Map<String, Object?>;
      final id = msg['id'];
      if (id is int) _pending.remove(id)?.complete(msg);
      if (msg['method'] == 'Runtime.consoleAPICalled') {
        final args = (msg['params']! as Map)['args'] as List;
        console.add(args.map((a) => (a as Map)['value']).join(' '));
      }
    });
  }

  final WebSocket _ws;
  final _pending = <int, Completer<Map<String, Object?>>>{};
  var _id = 0;

  /// What the page logged (console.log, Dart print).
  final List<String> console = [];

  Future<Map<String, Object?>> _send(
    String method, [
    Map<String, Object?> params = const {},
  ]) {
    final id = ++_id;
    final c = _pending[id] = Completer();
    _ws.add(jsonEncode({'id': id, 'method': method, 'params': params}));
    return c.future.timeout(const Duration(seconds: 30));
  }

  /// Runs [body], the body of an async function, in the page; returns its
  /// value (JSON-like).
  Future<Object?> run(String body) async {
    final r = await _send('Runtime.evaluate', {
      'expression': '(async () => { $body })()',
      'awaitPromise': true,
      'returnByValue': true,
    });
    final result = r['result']! as Map<String, Object?>;
    if (result['exceptionDetails'] case final Map<String, Object?> e) {
      final ex = e['exception'] as Map<String, Object?>?;
      throw StateError('in the page: ${ex?['description'] ?? e['text']}');
    }
    return (result['result']! as Map<String, Object?>)['value'];
  }

  /// Waits until [condition] (a JS expression) is truthy.
  Future<void> until(
    String condition, {
    Duration timeout = const Duration(seconds: 15),
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (await run('return !!($condition);') != true) {
      if (DateTime.now().isAfter(deadline)) {
        throw TimeoutException('page: $condition');
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }
}
