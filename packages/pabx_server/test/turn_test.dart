// The TURN relay for browsers: a browser behind it reaches the engine's
// WebRTC leg, and nothing else.
@Tags(['loopback'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:pabx_core/pabx_core.dart';
import 'package:pabx_server/pabx_server.dart';
import 'package:pabx_webrtc/pabx_webrtc.dart';
import 'package:pure_dart_webrtc/turn.dart';
import 'package:sip_media/sip_media.dart';
import 'package:test/test.dart';

const _secret = 'turn-test-secret-0123456789';
final _lo = InternetAddress.loopbackIPv4;

Future<int> _freePort() async {
  final s = await ServerSocket.bind(_lo, 0);
  final port = s.port;
  await s.close();
  return port;
}

/// A TURN client on a TCP or TLS connection, with TURN REST credentials.
final class _TurnClient {
  _TurnClient(this.socket) {
    socket.listen((chunk) {
      _buf.addAll(chunk);
      while (_buf.length >= 4) {
        final len = (_buf[2] << 8) | _buf[3];
        final cd = _buf[0] >> 6 == 1;
        final frame = cd ? 4 + ((len + 3) & ~3) : 20 + len;
        if (_buf.length < frame) break;
        _frames.add(Uint8List.fromList(_buf.sublist(0, cd ? 4 + len : frame)));
        _buf.removeRange(0, frame);
      }
    });
  }

  final Socket socket;
  final _buf = <int>[];
  final _frames = StreamController<Uint8List>();
  late final _next = StreamIterator(_frames.stream);
  final username =
      '${DateTime.now().millisecondsSinceEpoch ~/ 1000 + 600}:browser';
  String? nonce;

  Uint8List get _key => turnLongTermKey(
      username, 'pbx.test', turnRestPassword(_secret, username));

  Future<StunPacket> next() async {
    expect(await _next.moveNext().timeout(const Duration(seconds: 3)), isTrue);
    return StunPacket.decode(_next.current)!;
  }

  Future<StunPacket> request(int method, List<StunAttr> attrs) async {
    socket.add(StunPacket.request(method, [
      ...attrs,
      StunAttr.string(StunAttr.username, username),
      StunAttr.string(StunAttr.realm, 'pbx.test'),
      if (nonce != null) StunAttr.string(StunAttr.nonce, nonce!),
    ]).encode(integrityKey: nonce == null ? null : _key));
    return next();
  }

  Future<StunPacket> allocate() async {
    final attrs = [StunAttr.requestedTransport(17)];
    var r = await request(TurnMethod.allocate, attrs);
    if (r.errorCode == 401) {
      nonce = r.string(StunAttr.nonce);
      r = await request(TurnMethod.allocate, attrs);
    }
    return r;
  }

  Future<StunPacket> permit(InternetAddress a, int port) => request(
      TurnMethod.createPermission,
      [StunAttr.xorAddress(StunAttr.xorPeerAddress, a, port)]);

  void send(InternetAddress a, int port, Uint8List data) =>
      socket.add(StunPacket.indication(TurnMethod.send, [
        StunAttr.xorAddress(StunAttr.xorPeerAddress, a, port),
        StunAttr(StunAttr.data, data),
      ]).encode());
}

void main() {
  final pbx = PabxConfig(
    domain: 'pbx.test',
    bindAddress: '127.0.0.1',
    media: MediaMode.inprocess,
    rtpPortMin: 31000,
    rtpPortMax: 31099,
  );

  test('the config needs a port and exactly one secret', () {
    void bad(Map<String, Object?> json) =>
        expect(() => TurnConfig.fromJson(json, []), throwsFormatException,
            reason: '$json');
    bad({'secret': _secret});
    bad({'tcpPort': 3478});
    bad({'tcpPort': 3478, 'secret': _secret, 'secretFile': 'x'});
    bad({'tcpPort': 3478, 'secret': 'short'});
    bad({'tcpPort': 0, 'secret': _secret});
    final warnings = <String>[];
    final c =
        TurnConfig.fromJson({'tcpPort': 3478, 'secret': _secret}, warnings);
    expect(c.tcpPort, 3478);
    expect(warnings.single, contains('secretFile'));
    expect(
      () => startTurnServer(c, PabxConfig(domain: 'pbx.test')),
      throwsFormatException,
      reason: 'media: direct has nothing to relay to',
    );
  });

  test(
      'a browser behind the relay runs ICE with its WebRTC leg; '
      'no other peer is reachable', () async {
    final engine = inProcessMediaEngine(pbx);
    addTearDown(engine.close);
    final tcpPort = await _freePort();
    final turn = await startTurnServer(
      TurnConfig(tcpPort: tcpPort, secret: _secret),
      pbx,
    );
    addTearDown(turn.close);

    final client = RtpengineClient(transport: engine);
    await client.offer(OfferRequest(
      callId: 'c1',
      fromTag: 'a-leg',
      sdp: 'v=0\r\no=- 1 2 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\n'
          'm=audio 9 UDP/TLS/RTP/SAVPF 0\r\nc=IN IP4 0.0.0.0\r\n'
          'a=ice-ufrag:brws\r\na=ice-pwd:browserpasswordbrowserpw\r\n'
          'a=fingerprint:${DtlsIdentity().fingerprint}\r\n'
          'a=setup:actpass\r\na=mid:0\r\na=rtcp-mux\r\n'
          'a=rtpmap:0 PCMU/8000\r\n',
    ));
    final toBrowser = (await client.answer(const AnswerRequest(
      callId: 'c1',
      fromTag: 'a-leg',
      toTag: 'b-leg',
      sdp: 'v=0\r\no=bob 1 1 IN IP4 127.0.0.1\r\ns=-\r\n'
          'c=IN IP4 127.0.0.1\r\nt=0 0\r\nm=audio 40000 RTP/AVP 0\r\n',
    )))
        .sdp
        .replaceAll('\r', '');
    String attr(String name) =>
        RegExp('^a=$name:(.*)\$', multiLine: true).firstMatch(toBrowser)![1]!;
    final port = int.parse(
        RegExp(r'^m=audio (\d+)', multiLine: true).firstMatch(toBrowser)![1]!);

    final browser = _TurnClient(await Socket.connect(_lo, tcpPort));
    addTearDown(browser.socket.destroy);
    final alloc = await browser.allocate();
    expect(alloc.cls, StunClass.successResponse);
    final relayed = alloc.address(StunAttr.xorRelayedAddress)!;
    expect(relayed.$1, _lo, reason: 'announced as the media address');

    // Only the media ports.
    expect((await browser.permit(_lo, 9)).errorCode, 403);
    expect((await browser.permit(InternetAddress('10.1.2.3'), port)).errorCode,
        403);
    expect((await browser.permit(_lo, port)).cls, StunClass.successResponse);

    // The browser's relayed candidate checks the PBX's host candidate.
    browser.send(
      _lo,
      port,
      Stun.build(
        Stun.bindingRequest,
        Uint8List(12)..[11] = 7,
        [
          (
            Stun.username,
            Uint8List.fromList(utf8.encode('${attr('ice-ufrag')}:brws')),
          ),
          (Stun.useCandidate, Uint8List(0)),
        ],
        key: attr('ice-pwd'),
      ),
    );
    final data = await browser.next();
    expect(data.method, TurnMethod.data);
    expect(data.address(StunAttr.xorPeerAddress), (_lo, port));
    final answer = StunMessage.parse(data.bytes(StunAttr.data)!)!;
    expect(answer.type, Stun.bindingSuccess);
    expect(answer.verify(attr('ice-pwd')), isTrue);

    final call = jsonDecode(utf8.decode((await engine
            .request(const RtpengineRequest(method: 'GET', path: '/calls/c1')))
        .bodyBytes)) as Map<String, Object?>;
    final stats = (call['legStats']! as Map)['a-leg'] as Map;
    expect(stats['stunChecks'], 1);
    expect(stats['selected'], '127.0.0.1:${relayed.$2}',
        reason: "media goes to the browser's relayed address");
  });

  test('TURN over TLS', () async {
    final tlsPort = await _freePort();
    final context = SecurityContext()
      ..useCertificateChain('test/fixtures/server_cert.pem')
      ..usePrivateKey('test/fixtures/server_key.pem');
    final turn = await startTurnServer(
      TurnConfig(tlsPort: tlsPort, secret: _secret),
      pbx,
      tlsContext: context,
    );
    addTearDown(turn.close);
    final browser = _TurnClient(await SecureSocket.connect(_lo, tlsPort,
        onBadCertificate: (_) => true));
    addTearDown(browser.socket.destroy);
    expect((await browser.allocate()).cls, StunClass.successResponse);
    expect(turn.allocationCount, 1);
  });
}
