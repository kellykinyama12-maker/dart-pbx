import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:pabx_admin/pabx_admin.dart';
import 'package:sip_core/sip_core.dart';
import 'package:sip_transport/sip_transport.dart';
import 'package:test/test.dart';

final _localUdp = Endpoint(
  address: InternetAddress.loopbackIPv4,
  port: 5060,
  protocol: TransportProtocol.udp,
);
final _peer = Endpoint(
  address: InternetAddress('192.0.2.7'),
  port: 5062,
  protocol: TransportProtocol.udp,
);

final class _FakeTransport implements SipTransport {
  _FakeTransport([Endpoint? local]) : localEndpoint = local ?? _localUdp;

  final _in = StreamController<InboundSipMessage>();
  final sent = <List<int>>[];

  void receive(String text) {
    final bytes = Uint8List.fromList(utf8.encode(text));
    _in.add(
      InboundSipMessage(
        message: const SipParser().parse(bytes),
        source: _peer,
        local: _localUdp,
        receivedAt: DateTime.now(),
      ),
    );
  }

  @override
  Stream<InboundSipMessage> get incoming => _in.stream;
  @override
  Stream<TransportEvent> get events => const Stream.empty();
  @override
  final Endpoint localEndpoint;
  @override
  Future<void> send(List<int> bytes, Endpoint destination) async =>
      sent.add(bytes);
  @override
  Future<void> start() async {}
  @override
  Future<void> close() => _in.close();
}

const _sdp = 'v=0\r\n'
    'a=crypto:1 AES_CM_128_HMAC_SHA1_80 inline:c2VjcmV0a2V5c2VjcmV0a2V5\r\n'
    'm=x\r\n';

const _invite = 'INVITE sip:100@pbx SIP/2.0\r\n'
    'Via: SIP/2.0/UDP 192.0.2.7:5062;branch=z9hG4bK1\r\n'
    'From: <sip:101@pbx>;tag=a\r\n'
    'To: <sip:100@pbx>\r\n'
    'Call-ID: call-one\r\n'
    'CSeq: 1 INVITE\r\n'
    'Authorization: Digest username="101", realm="pbx", nonce="n", '
    'uri="sip:100@pbx", response="0123456789abcdef"\r\n'
    'Content-Type: application/sdp\r\n'
    'Content-Length: ${_sdp.length}\r\n'
    '\r\n'
    '$_sdp';

const _options = 'OPTIONS sip:pbx SIP/2.0\r\n'
    'Via: SIP/2.0/UDP 192.0.2.7:5062;branch=z9hG4bK2\r\n'
    'From: <sip:mon@pbx>;tag=b\r\n'
    'To: <sip:pbx>\r\n'
    'Call-ID: call-two\r\n'
    'CSeq: 1 OPTIONS\r\n'
    'Content-Length: 0\r\n'
    '\r\n';

void main() {
  late _FakeTransport inner;
  late SipTrace trace;
  late SipTransport tap;
  late SipTraceServer server;
  late StreamSubscription<InboundSipMessage> stack;

  setUp(() async {
    inner = _FakeTransport();
    trace = SipTrace();
    tap = trace.tap(inner);
    stack = tap.incoming.listen((_) {});
    server = SipTraceServer(
      trace: trace.events,
      tokenHashes: {hashTraceToken('s3cret')},
      maxFailures: 2,
    );
    await server.start(address: InternetAddress.loopbackIPv4, port: 0);
  });

  tearDown(() async {
    await stack.cancel();
    await server.close();
  });

  String url([String query = '']) =>
      'ws://127.0.0.1:${server.port}/sip-trace$query';

  Future<int> status(Map<String, String> headers) async {
    final client = HttpClient();
    final req = await client.getUrl(
      Uri.parse('http://127.0.0.1:${server.port}/sip-trace'),
    );
    headers.forEach(req.headers.set);
    final res = await req.close();
    await res.drain<void>();
    client.close();
    return res.statusCode;
  }

  Future<Map<String, Object?>> next(StreamIterator<dynamic> frames) async {
    expect(await frames.moveNext().timeout(const Duration(seconds: 5)), true);
    return jsonDecode(frames.current as String) as Map<String, Object?>;
  }

  test('rejects missing and wrong tokens, then locks the address out',
      () async {
    expect(await status({}), HttpStatus.unauthorized);
    expect(
      await status({'Authorization': 'Bearer nope'}),
      HttpStatus.unauthorized,
    );
    expect(
      await status({'Authorization': 'Bearer s3cret'}),
      HttpStatus.tooManyRequests,
    );
  });

  test('a WebSocket without a token is refused', () async {
    await expectLater(
      WebSocket.connect(url()),
      throwsA(isA<WebSocketException>()),
    );
  });

  test('a valid token without a WebSocket upgrade gets 426', () async {
    expect(
      await status({'Authorization': 'Bearer s3cret'}),
      HttpStatus.upgradeRequired,
    );
  });

  test('streams inbound and outbound messages, redacted', () async {
    final ws = await WebSocket.connect(
      url(),
      headers: {'Authorization': 'Bearer s3cret'},
    );
    final frames = StreamIterator<dynamic>(ws);
    await _until(() => server.clientCount == 1);

    inner.receive(_invite);
    await Future<void>.delayed(Duration.zero);
    await tap.send(
      utf8.encode('SIP/2.0 100 Trying\r\nCall-ID: call-one\r\n'
          'Content-Length: 0\r\n\r\n'),
      _peer,
    );
    expect(inner.sent, hasLength(1));

    final rx = await next(frames);
    expect(rx['direction'], 'in');
    expect(rx['transport'], 'UDP');
    expect(rx['remote'], '192.0.2.7:5062');
    expect(rx['firstLine'], 'INVITE sip:100@pbx SIP/2.0');
    expect(rx['callId'], 'call-one');
    final text = rx['message']! as String;
    expect(text, contains('inline:<redacted>'));
    expect(text, contains('response="<redacted>"'));
    expect(text, isNot(contains('c2VjcmV0')));
    expect(text, isNot(contains('0123456789abcdef')));

    final tx = await next(frames);
    expect(tx['direction'], 'out');
    expect(tx['firstLine'], 'SIP/2.0 100 Trying');
    await ws.close();
  });

  test('?token= and ?match= narrow the stream to one call', () async {
    final ws = await WebSocket.connect(url('?token=s3cret&match=CALL-TWO'));
    final frames = StreamIterator<dynamic>(ws);
    await _until(() => server.clientCount == 1);

    inner
      ..receive(_invite)
      ..receive(_options);
    expect((await next(frames))['callId'], 'call-two');
    await ws.close();
    await _until(() => server.clientCount == 0);
  });

  test('traces requests after MultiSipTransport rewrites the Via', () async {
    final tls = _FakeTransport(
      Endpoint(
        address: InternetAddress('198.51.100.1'),
        port: 5061,
        protocol: TransportProtocol.tls,
      ),
    );
    final multi =
        MultiSipTransport([trace.tap(_FakeTransport()), trace.tap(tls)]);
    await multi.start();
    final seen = <SipTraceEvent>[];
    final sub = trace.events.listen(seen.add);

    await multi.send(
      utf8.encode(_options.replaceFirst('192.0.2.7:5062', '0.0.0.0:1')),
      Endpoint(
        address: InternetAddress('52.114.132.46'),
        port: 5061,
        protocol: TransportProtocol.tls,
      ),
    );
    final out = seen.single.toJson();
    expect(out['local'], '198.51.100.1:5061');
    expect(out['message'], contains('Via: SIP/2.0/TLS 198.51.100.1:5061'));
    await sub.cancel();
  });

  test('?match= cannot find text hidden by redaction', () async {
    final ws = await WebSocket.connect(url('?token=s3cret&match=inline:c2Vj'));
    final frames = StreamIterator<dynamic>(ws);
    await _until(() => server.clientCount == 1);

    inner.receive(_invite);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(
      await frames.moveNext().timeout(
            const Duration(milliseconds: 200),
            onTimeout: () => false,
          ),
      isFalse,
    );
    await ws.close();
  });

  test('redactSip keeps the rest of the crypto line', () {
    expect(
      redactSip('a=crypto:2 AES_CM_128_HMAC_SHA1_32 inline:KEY|2^31|1:1\r\n'
          'a=rtpmap:0 PCMU/8000\r\n'),
      'a=crypto:2 AES_CM_128_HMAC_SHA1_32 inline:<redacted>|2^31|1:1\r\n'
      'a=rtpmap:0 PCMU/8000\r\n',
    );
  });
}

Future<void> _until(bool Function() ok) async {
  for (var i = 0; i < 200 && !ok(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  expect(ok(), isTrue);
}
