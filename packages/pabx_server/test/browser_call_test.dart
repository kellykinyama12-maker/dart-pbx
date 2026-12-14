// A real browser (headless Chrome or Edge, driven over the DevTools
// protocol) calls through the PBX: its own ICE, DTLS-SRTP and RTP stack
// against the engine's WebRTC termination, a plain G.711 phone on the
// other side. Audio is checked both ways. Skipped when no Chromium
// browser is installed (CHROME_PATH picks one).
@Tags(['loopback', 'browser'])
@Timeout(Duration(seconds: 120))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:pabx_core/pabx_core.dart';
import 'package:pabx_dialplan/pabx_dialplan.dart';
import 'package:pabx_media/pabx_media.dart';
import 'package:pabx_media_engine/pabx_media_engine.dart';
import 'package:pabx_server/pabx_server.dart';
import 'package:pabx_store/pabx_store.dart';
import 'package:pabx_testkit/pabx_testkit.dart';
import 'package:sip_auth/sip_auth.dart';
import 'package:sip_media/sip_media.dart';
import 'package:sip_transaction/sip_transaction.dart';
import 'package:sip_transport/sip_transport.dart';
import 'package:test/test.dart';

const _domain = 'pbx.test';
final _lo = InternetAddress.loopbackIPv4;
const _wait = Duration(seconds: 20);

String? _findBrowser() {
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

/// A headless Chromium and one page, driven over the DevTools protocol.
final class _Browser {
  _Browser._(this._process, this._profile, this._ws) {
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

  static Future<_Browser> launch(String executable) async {
    final profile = await Directory.systemTemp.createTemp('pabx_browser');
    final process = await Process.start(executable, [
      '--headless=new',
      '--remote-debugging-port=0',
      '--user-data-dir=${profile.path}',
      '--no-first-run',
      '--no-default-browser-check',
      '--disable-extensions',
      // The PBX is on 127.0.0.1 here.
      '--allow-loopback-in-peer-connection',
      '--disable-features=WebRtcHideLocalIpsWithMdns',
      '--autoplay-policy=no-user-gesture-required',
      'about:blank',
    ]);
    unawaited(process.stdout.drain<void>());
    unawaited(process.stderr.drain<void>());
    final portFile = File('${profile.path}${Platform.pathSeparator}'
        'DevToolsActivePort');
    final deadline = DateTime.now().add(_wait);
    // The browser may still be writing the file (Windows: locked).
    List<String> lines() {
      try {
        return portFile.existsSync() ? portFile.readAsLinesSync() : const [];
      } on FileSystemException {
        return const [];
      }
    }

    while (lines().length < 2) {
      if (DateTime.now().isAfter(deadline)) {
        process.kill();
        throw StateError('the browser never opened its DevTools port');
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    final port = int.parse(lines().first);
    final http = HttpClient();
    try {
      final req = await http.getUrl(Uri.parse('http://127.0.0.1:$port/json'));
      final targets =
          jsonDecode(await (await req.close()).transform(utf8.decoder).join())
              as List;
      final page = targets.cast<Map<String, Object?>>().firstWhere(
            (t) => t['type'] == 'page',
          );
      final ws =
          await WebSocket.connect(page['webSocketDebuggerUrl']! as String);
      final b = _Browser._(process, profile, ws);
      await b._send('Runtime.enable');
      return b;
    } finally {
      http.close();
    }
  }

  final Process _process;
  final Directory _profile;
  final WebSocket _ws;
  final _pending = <int, Completer<Map<String, Object?>>>{};
  var _id = 0;
  final console = <String>[];

  Future<Map<String, Object?>> _send(
    String method, [
    Map<String, Object?> params = const {},
  ]) {
    final id = ++_id;
    final c = _pending[id] = Completer();
    _ws.add(jsonEncode({'id': id, 'method': method, 'params': params}));
    return c.future.timeout(_wait);
  }

  /// Runs [body] (an async function body) in the page; returns its value.
  Future<Object?> run(String body) async {
    final r = await _send('Runtime.evaluate', {
      'expression': '(async () => { $body })()',
      'awaitPromise': true,
      'returnByValue': true,
    });
    final result = r['result']! as Map<String, Object?>;
    if (result['exceptionDetails'] case final Map<String, Object?> e) {
      throw StateError(
          'in the page: ${(e['exception'] as Map?)?['description'] ?? e['text']}');
    }
    return (result['result']! as Map)['value'];
  }

  Future<void> close() async {
    try {
      await _send('Browser.close').timeout(const Duration(seconds: 5));
    } on Object {
      _process.kill();
    }
    await _process.exitCode.timeout(
      const Duration(seconds: 10),
      onTimeout: () {
        _process.kill(ProcessSignal.sigkill);
        return -1;
      },
    );
    await _ws.close();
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

/// The page's side: a 440 Hz tone as its microphone, the far end's audio
/// measured through Web Audio.
const _pageSetup = r'''
  const ctx = new AudioContext();
  await ctx.resume();
  const osc = ctx.createOscillator();
  osc.frequency.value = 440;
  const mic = ctx.createMediaStreamDestination();
  osc.connect(mic);
  osc.start();
  const pc = window.pc = new RTCPeerConnection();
  pc.addTrack(mic.stream.getAudioTracks()[0], mic.stream);
  window.heard = 0;
  pc.ontrack = (e) => {
    const stream = e.streams[0] || new MediaStream([e.track]);
    // Chrome only feeds a remote stream to Web Audio while an element
    // plays it.
    const el = new Audio();
    el.muted = true;
    el.srcObject = stream;
    el.play().catch(() => {});
    const an = ctx.createAnalyser();
    ctx.createMediaStreamSource(stream).connect(an);
    const buf = new Float32Array(an.fftSize);
    setInterval(() => {
      an.getFloatTimeDomainData(buf);
      let sum = 0;
      for (const v of buf) sum += v * v;
      window.heard = Math.max(window.heard, Math.sqrt(sum / buf.length));
    }, 50);
  };
  window.gathered = () => new Promise((r) => {
    if (pc.iceGatheringState === 'complete') return r();
    pc.addEventListener('icegatheringstatechange', () => {
      if (pc.iceGatheringState === 'complete') r();
    });
    setTimeout(r, 3000);
  });
  window.connected = () => new Promise((r, j) => {
    const check = () => {
      if (pc.connectionState === 'connected') r();
      if (pc.connectionState === 'failed') j(new Error('connection failed'));
    };
    pc.addEventListener('connectionstatechange', check);
    check();
  });
  window.inbound = async () => {
    const stats = await pc.getStats();
    for (const s of stats.values()) {
      if (s.type === 'inbound-rtp' && s.kind === 'audio') {
        return {packets: s.packetsReceived, lost: s.packetsLost,
                codec: stats.get(s.codecId)?.mimeType};
      }
    }
    return null;
  };
  return true;
''';

/// Adds a camera to the page before it offers: a 176x144 canvas whose
/// top row of 16x16 blocks shows the frame number in binary (as
/// [TestPattern] draws it), a square moving below. Video the page gets is
/// drawn to a canvas and the numbers in it collected in `seen`.
const _pageVideo = r'''
  const W = 176, H = 144, BITS = 11;
  const cam = document.createElement('canvas');
  cam.width = W; cam.height = H;
  const g = cam.getContext('2d');
  let n = 0;
  setInterval(() => {
    g.fillStyle = '#606060'; g.fillRect(0, 0, W, H);
    for (let b = 0; b < BITS; b++) {
      g.fillStyle = (n >> (BITS - 1 - b)) & 1 ? '#fff' : '#000';
      g.fillRect(b * 16, 0, 16, 16);
    }
    g.fillStyle = '#fff'; g.fillRect((n * 4) % (W - 32), 48, 32, 32);
    n = (n + 1) % (1 << BITS);
  }, 66);
  const camStream = cam.captureStream(15);
  pc.addTrack(camStream.getVideoTracks()[0], camStream);

  window.seen = [];
  const audioOnTrack = pc.ontrack;
  pc.ontrack = (e) => {
    if (e.track.kind !== 'video') return audioOnTrack(e);
    const v = document.createElement('video');
    v.muted = true;
    v.srcObject = new MediaStream([e.track]);
    v.play().catch(() => {});
    const c = document.createElement('canvas');
    c.width = W; c.height = H;
    const cg = c.getContext('2d', {willReadFrequently: true});
    setInterval(() => {
      if (v.videoWidth === 0) return;
      cg.drawImage(v, 0, 0, W, H);
      const px = cg.getImageData(0, 0, W, 16).data;
      let num = 0;
      for (let b = 0; b < BITS; b++) {
        const i = (8 * W + b * 16 + 8) * 4;
        const y = (px[i] + px[i + 1] + px[i + 2]) / 3;
        if (y > 90 && y < 160) return;
        num = num << 1 | (y >= 160 ? 1 : 0);
      }
      if (window.seen[window.seen.length - 1] !== num) window.seen.push(num);
    }, 30);
  };
  window.inboundVideo = async () => {
    for (const s of (await pc.getStats()).values()) {
      if (s.type === 'inbound-rtp' && s.kind === 'video') {
        return {frames: s.framesDecoded, width: s.frameWidth,
                packets: s.packetsReceived};
      }
    }
    return null;
  };
  return true;
''';

/// A video phone's camera and screen: [TestPattern] VP8 out, what comes
/// in reassembled and decoded.
final class _VideoPhone {
  _VideoPhone._(this.socket, this.payloadType)
      : receiver = VideoReceiver(payloadType: payloadType) {
    socket.listen((e) {
      if (e != RawSocketEvent.read) return;
      for (Datagram? d; (d = socket.receive()) != null;) {
        receiver.push(d!.data);
      }
    });
  }

  static Future<_VideoPhone> bind(int payloadType) async =>
      _VideoPhone._(await RawDatagramSocket.bind(_lo, 0), payloadType);

  final RawDatagramSocket socket;
  final int payloadType;
  final VideoReceiver receiver;
  late final VideoSender _sender =
      VideoSender(payloadType: payloadType, keyframeInterval: 15);
  Timer? _timer;

  void sendTo(int port) {
    _timer = Timer.periodic(const Duration(milliseconds: 66), (_) {
      for (final p in _sender.packets()) {
        socket.send(p, _lo, port);
      }
    });
  }

  void close() {
    _timer?.cancel();
    _sender.close();
    receiver.close();
    socket.close();
  }
}

/// A G.711 phone's media: a 1 kHz tone out, what comes in decoded.
final class _RtpPhone {
  _RtpPhone._(this.socket) {
    socket.listen((e) {
      if (e != RawSocketEvent.read) return;
      for (Datagram? d; (d = socket.receive()) != null;) {
        final p = d!.data;
        if (p.length <= 12 || p[1] & 0x7f != 0) continue;
        received++;
        final pcm = _decode(Uint8List.sublistView(p, 12));
        var sum = 0.0;
        for (final s in pcm) {
          sum += s * s;
        }
        peakRms = max(peakRms, sqrt(sum / pcm.length));
      }
    });
  }

  static Future<_RtpPhone> bind() async =>
      _RtpPhone._(await RawDatagramSocket.bind(_lo, 0));

  final RawDatagramSocket socket;
  final _decode = AudioCodec.pcmu.newDecoder();
  final _encode = AudioCodec.pcmu.newEncoder();
  int received = 0;
  double peakRms = 0;
  Timer? _sender;

  String sdp() => 'v=0\r\no=bob 1 1 IN IP4 127.0.0.1\r\ns=-\r\n'
      'c=IN IP4 127.0.0.1\r\nt=0 0\r\n'
      'm=audio ${socket.port} RTP/AVP 0\r\na=rtpmap:0 PCMU/8000\r\n'
      'a=sendrecv\r\n';

  void sendTo(int port) {
    var seq = 0;
    var phase = 0.0;
    _sender = Timer.periodic(const Duration(milliseconds: 20), (_) {
      final pcm = Int16List(160);
      for (var i = 0; i < 160; i++) {
        pcm[i] = (8000 * sin(phase)).round();
        phase += 2 * pi * 1000 / 8000;
      }
      final payload = _encode(pcm);
      final p = Uint8List(12 + payload.length)
        ..[0] = 0x80
        ..[1] = seq == 0 ? 0x80 : 0
        ..setRange(12, 12 + payload.length, payload);
      ByteData.sublistView(p)
        ..setUint16(2, seq)
        ..setUint32(4, seq * 160)
        ..setUint32(8, 0xB0B);
      seq++;
      socket.send(p, _lo, port);
    });
  }

  void close() {
    _sender?.cancel();
    socket.close();
  }
}

int _mediaPort(String sdp) =>
    int.parse(RegExp(r'^m=audio (\d+)', multiLine: true).firstMatch(sdp)![1]!);

void main() {
  final executable = _findBrowser();
  late MultiSipTransport transport;
  late PabxSipStack pbx;
  late InProcessMediaEngine engine;
  late _Browser browser;
  late _RtpPhone bobMedia;
  late VirtualPhone alice;
  late VirtualPhone bob;
  late String browserSdp;

  /// The codecs each side of a call may use (`codecs:` on extensions);
  /// null: whatever they offer.
  List<String>? Function(bool caller)? codecs;

  setUp(() async {
    final store = InMemoryPabxStore();
    for (final (number, user, srtp) in [
      ('100', 'alice', SrtpPolicy.dtls),
      ('101', 'bob', SrtpPolicy.off),
    ]) {
      await store.extensions.put(
        Extension(
          number: ExtensionNumber(number),
          sipUser: SipUser(user),
          srtp: srtp,
          ha1: computeHa1(
            algorithm: DigestAlgorithm.md5,
            username: user,
            realm: _domain,
            password: 'pw-$user',
          ),
        ),
      );
    }
    final udp = await RawDatagramSocket.bind(_lo, 0);
    final sipPort = udp.port;
    udp.close();
    final config = PabxConfig(
      domain: _domain,
      bindAddress: '127.0.0.1',
      media: MediaMode.inprocess,
      rtpPortMin: 33000,
      rtpPortMax: 33099,
      listeners: [SipListener(transport: SipTransportKind.udp, port: sipPort)],
    );
    PabxSipStack? stackRef;
    engine = inProcessMediaEngine(
      config,
      srtpFor: (callId, {required caller}) =>
          stackRef?.srtpFor(callId, caller: caller),
      codecsFor: (callId, {required caller}) => codecs?.call(caller),
    );
    transport = await openSipTransports(config);
    pbx = stackRef = PabxSipStack(
      config: config,
      dialplanConfig: DialplanConfig(),
      store: store,
      transport: transport,
      media: engine,
      bodyRewriter: anchorBodyRewriter(MediaAnchor(
        client: RtpengineClient(transport: engine),
        defaultFlags: sipPhoneFlags,
      )),
    );
    await pbx.start();

    browser = await _Browser.launch(executable!);
    expect(await browser.run(_pageSetup), isTrue);
    bobMedia = await _RtpPhone.bind();

    final registrar = Endpoint(
      address: _lo,
      port: sipPort,
      protocol: TransportProtocol.udp,
    );
    Future<VirtualPhone> phone(String user, String Function() sdp) async {
      final t = UdpSipTransport(bindAddress: _lo, bindPort: 0);
      await t.start();
      addTearDown(t.close);
      final p = VirtualPhone(
        testbed: Testbed(),
        scheduler: const SystemScheduler(),
        user: user,
        domain: _domain,
        registrar: registrar,
        password: 'pw-$user',
        sdp: sdp,
      );
      await p.start(transport: t);
      expect((await p.register().timeout(_wait)).statusCode, 200);
      return p;
    }

    alice = await phone('alice', () => browserSdp);
    bob = await phone('bob', bobMedia.sdp);
  });

  tearDown(() async {
    codecs = null;
    await alice.close();
    await bob.close();
    bobMedia.close();
    await browser.close();
    await pbx.stop();
    await engine.close();
    await transport.close();
  });

  /// Both ends hear the other's tone for a few seconds; the browser
  /// receives [codec].
  Future<void> talk(int phonePort, {String codec = 'audio/PCMU'}) async {
    await browser.run('await connected(); return true;').timeout(_wait);
    bobMedia.sendTo(phonePort);
    await Future<void>.delayed(const Duration(seconds: 3));
    final inbound = await browser.run('return await inbound();') as Map;
    final heard = await browser.run('return heard;') as num;
    printOnFailure('browser: $inbound, heard $heard; console '
        '${browser.console}');
    expect(inbound['packets'], greaterThan(100), reason: 'SRTP from the PBX');
    expect(inbound['codec'], codec);
    expect(heard, greaterThan(0.05), reason: "the phone's tone");
    expect(bobMedia.received, greaterThan(100), reason: 'RTP from the PBX');
    expect(bobMedia.peakRms, greaterThan(1000), reason: "the browser's tone");
  }

  test('a browser calls a phone', () async {
    browserSdp = await browser.run('''
      await pc.setLocalDescription(await pc.createOffer());
      await gathered();
      return pc.localDescription.sdp;
    ''') as String;
    final ringing = bob.incomingCalls.first;
    final call = await alice.call('101');
    final incoming = await ringing.timeout(_wait);
    final offer = utf8.decode(incoming.invite.bodyBytes());
    expect(offer, contains('RTP/AVP'));
    expect(offer, isNot(contains('a=fingerprint')));
    incoming.answer();
    final answer = await call.finalResponse.timeout(_wait);
    expect(answer.statusCode, 200);
    final answerSdp = utf8.decode(answer.bodyBytes());
    expect(answerSdp, contains('UDP/TLS/RTP/SAVPF'));
    await browser.run('''
      await pc.setRemoteDescription({type: 'answer',
          sdp: ${jsonEncode(answerSdp)}});
      return true;
    ''');
    await incoming.established.timeout(_wait);

    await talk(_mediaPort(offer));

    expect(await call.hangup().timeout(_wait), 200);
    await incoming.remoteHangup.timeout(_wait);
  }, skip: executable == null ? 'no Chrome or Edge (set CHROME_PATH)' : null);

  test('a browser kept on Opus calls a G.711 phone: the PBX translates',
      () async {
    codecs = (caller) => caller ? ['opus'] : ['pcmu'];
    browserSdp = await browser.run('''
      await pc.setLocalDescription(await pc.createOffer());
      await gathered();
      return pc.localDescription.sdp;
    ''') as String;
    final ringing = bob.incomingCalls.first;
    final call = await alice.call('101');
    final incoming = await ringing.timeout(_wait);
    final offer = utf8.decode(incoming.invite.bodyBytes());
    expect(offer, contains('PCMU/8000'));
    expect(offer, isNot(contains('opus')));
    incoming.answer();
    final answer = await call.finalResponse.timeout(_wait);
    final answerSdp = utf8.decode(answer.bodyBytes());
    expect(answerSdp, contains('opus/48000/2'));
    expect(answerSdp, isNot(contains('PCMU')));
    await browser.run('''
      await pc.setRemoteDescription({type: 'answer',
          sdp: ${jsonEncode(answerSdp)}});
      return true;
    ''');
    await incoming.established.timeout(_wait);

    await talk(_mediaPort(offer), codec: 'audio/opus');

    expect(await call.hangup().timeout(_wait), 200);
    await incoming.remoteHangup.timeout(_wait);
  }, skip: executable == null ? 'no Chrome or Edge (set CHROME_PATH)' : null);

  test(
      'a browser with a camera calls a video phone: VP8 both ways, '
      'decoded by the other side', () async {
    expect(await browser.run(_pageVideo), isTrue);
    browserSdp = await browser.run('''
      await pc.setLocalDescription(await pc.createOffer());
      await gathered();
      return pc.localDescription.sdp;
    ''') as String;
    final ringing = bob.incomingCalls.first;
    final call = await alice.call('101');
    final incoming = await ringing.timeout(_wait);
    final offer = utf8.decode(incoming.invite.bodyBytes());
    final vp8 = int.parse(RegExp(r'^a=rtpmap:(\d+) VP8/90000', multiLine: true)
        .firstMatch(offer)![1]!);
    final video = await _VideoPhone.bind(vp8);
    addTearDown(video.close);
    incoming.answer(
      sdp: '${bobMedia.sdp()}'
          'm=video ${video.socket.port} RTP/AVP $vp8\r\n'
          'a=rtpmap:$vp8 VP8/90000\r\na=sendrecv\r\n',
    );
    final answer = await call.finalResponse.timeout(_wait);
    final answerSdp = utf8.decode(answer.bodyBytes());
    expect(answerSdp, contains('m=video '));
    await browser.run('''
      await pc.setRemoteDescription({type: 'answer',
          sdp: ${jsonEncode(answerSdp)}});
      return true;
    ''');
    await incoming.established.timeout(_wait);
    await browser.run('await connected(); return true;').timeout(_wait);
    video.sendTo(int.parse(
        RegExp(r'^m=video (\d+)', multiLine: true).firstMatch(offer)![1]!));
    await Future<void>.delayed(const Duration(seconds: 4));

    final inbound = await browser.run('return await inboundVideo();') as Map?;
    final seen = (await browser.run('return seen;') as List).cast<int>();
    final got = video.receiver;
    printOnFailure('browser: $inbound, seen $seen; phone: ${got.packets} '
        'packets, ${got.numbers}, skipped ${got.skipped}; console '
        '${browser.console}');
    // The browser's VP8 (libvpx), decoded by the pure-Dart decoder.
    final numbers = got.numbers.whereType<int>().toList();
    expect(numbers.length, greaterThan(20));
    expect(numbers, orderedEquals(numbers.toSet().toList()..sort()));
    // The pure-Dart encoder's VP8, decoded by the browser.
    expect(inbound?['frames'], greaterThan(20));
    expect(inbound?['width'], 176);
    expect(seen.length, greaterThan(10));
    expect(seen, orderedEquals(seen.toSet().toList()..sort()));

    expect(await call.hangup().timeout(_wait), 200);
    await incoming.remoteHangup.timeout(_wait);
  }, skip: executable == null ? 'no Chrome or Edge (set CHROME_PATH)' : null);

  test('a phone calls a browser (srtp: dtls)', () async {
    final ringing = alice.incomingCalls.first;
    final call = await bob.call('100');
    final incoming = await ringing.timeout(_wait);
    final offer = utf8.decode(incoming.invite.bodyBytes());
    expect(offer, contains('UDP/TLS/RTP/SAVPF'));
    expect(offer, contains('a=setup:actpass'));
    browserSdp = await browser.run('''
      await pc.setRemoteDescription({type: 'offer',
          sdp: ${jsonEncode(offer)}});
      await pc.setLocalDescription(await pc.createAnswer());
      await gathered();
      return pc.localDescription.sdp;
    ''') as String;
    incoming.answer(sdp: browserSdp);
    final answer = await call.finalResponse.timeout(_wait);
    expect(answer.statusCode, 200);
    final answerSdp = utf8.decode(answer.bodyBytes());
    expect(answerSdp, contains('RTP/AVP'));
    await incoming.established.timeout(_wait);

    await talk(_mediaPort(answerSdp));

    expect(await incoming.hangup().timeout(_wait), 200);
    await call.remoteHangup.timeout(_wait);
  }, skip: executable == null ? 'no Chrome or Edge (set CHROME_PATH)' : null);
}
