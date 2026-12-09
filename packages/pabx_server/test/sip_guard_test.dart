import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:pabx_server/pabx_server.dart';
import 'package:sip_core/sip_core.dart';
import 'package:sip_transport/sip_transport.dart';
import 'package:test/test.dart';

final _local = Endpoint(
  address: InternetAddress('198.51.100.1'),
  port: 5060,
  protocol: TransportProtocol.udp,
);
final _scanner = Endpoint(
  address: InternetAddress('192.0.2.7'),
  port: 44395,
  protocol: TransportProtocol.udp,
);
final _trunk = InternetAddress('203.0.113.5');

final class _Fake implements SipTransport {
  final _in = StreamController<InboundSipMessage>();

  void receive(String text, [Endpoint? from]) => _in.add(
        InboundSipMessage(
          message: const SipParser().parse(
            Uint8List.fromList(utf8.encode(text)),
          ),
          source: from ?? _scanner,
          local: _local,
          receivedAt: DateTime.now(),
        ),
      );

  @override
  Stream<InboundSipMessage> get incoming => _in.stream;
  @override
  Stream<TransportEvent> get events => const Stream.empty();
  @override
  Endpoint get localEndpoint => _local;
  @override
  Future<void> send(List<int> bytes, Endpoint destination) async {}
  @override
  Future<void> start() async {}
  @override
  Future<void> close() => _in.close();
}

String _request(
  String method,
  String uri, {
  String to = '<sip:100@pbx.test>',
  String extra = '',
}) =>
    '$method $uri SIP/2.0\r\n'
    'Via: SIP/2.0/UDP 192.0.2.7:44395;branch=z9hG4bK1\r\n'
    'From: <sip:100@pbx.test>;tag=a\r\n'
    'To: $to\r\n'
    'Call-ID: c1\r\n'
    'CSeq: 2 $method\r\n'
    '$extra'
    'Content-Length: 0\r\n\r\n';

String _response(int code, String method, {String extra = ''}) =>
    'SIP/2.0 $code X\r\n'
    'Via: SIP/2.0/UDP 192.0.2.7:44395;branch=z9hG4bK1\r\n'
    'From: <sip:100@pbx.test>;tag=a\r\n'
    'To: <sip:100@pbx.test>;tag=b\r\n'
    'Call-ID: c1\r\n'
    'CSeq: 2 $method\r\n'
    '$extra'
    'Content-Length: 0\r\n\r\n';

const _auth = 'Authorization: Digest username="ext100", realm="pbx.test", '
    'nonce="n", uri="sip:pbx.test", response="00"\r\n';

void main() {
  late _Fake inner;
  late SipTransport watched;
  late List<String> seen;

  setUp(() {
    final guard = SipGuard(
      domains: {'PBX.test'},
      addresses: {'203.0.113.10'},
      isTrusted: (a) => a == _trunk,
    );
    seen = [];
    guard.events.listen((e) => seen.add('$e'));
    inner = _Fake();
    watched = guard.watch(inner);
    watched.incoming.listen((_) {});
  });

  Future<void> settle() => Future<void>.delayed(Duration.zero);

  test('reports requests for a host that is not the PBX', () async {
    inner
      ..receive(_request('OPTIONS', 'sip:1@1'))
      ..receive(_request('OPTIONS', 'sip:pbx.test'))
      ..receive(_request('REGISTER', 'sip:203.0.113.10:5060'))
      ..receive(_request('OPTIONS', 'sip:100@198.51.100.1'));
    await settle();
    expect(seen, [
      'sip scan from 192.0.2.7 port 44395 UDP: OPTIONS sip:1@1',
    ]);
  });

  test('reports scanner user agents, but not in-dialog or trunk requests',
      () async {
    inner
      ..receive(
        _request('OPTIONS', 'sip:pbx.test',
            extra: 'User-Agent: friendly-scanner\r\n'),
      )
      ..receive(_request('BYE', 'sip:1@1', to: '<sip:1@1>;tag=x'))
      ..receive(
        _request('OPTIONS', 'sip:1@1'),
        Endpoint(address: _trunk, port: 5061, protocol: TransportProtocol.tls),
      );
    await settle();
    expect(seen, hasLength(1));
    expect(seen.single, contains('(User-Agent "friendly-scanner")'));
  });

  test('reports rejected credentials, not challenges or stale nonces',
      () async {
    // A first REGISTER without credentials is challenged: normal.
    inner.receive(_request('REGISTER', 'sip:pbx.test'));
    await settle();
    await watched.send(utf8.encode(_response(401, 'REGISTER')), _scanner);
    expect(seen, isEmpty);

    // Credentials, but the nonce expired: the phone just retries.
    inner.receive(_request('REGISTER', 'sip:pbx.test', extra: _auth));
    await settle();
    await watched.send(
      utf8.encode(_response(401, 'REGISTER',
          extra: 'WWW-Authenticate: Digest realm="pbx.test", '
              'nonce="m", stale=true\r\n')),
      _scanner,
    );
    expect(seen, isEmpty);

    // Credentials rejected: a wrong password.
    inner.receive(_request('REGISTER', 'sip:pbx.test', extra: _auth));
    await settle();
    await watched.send(utf8.encode(_response(401, 'REGISTER')), _scanner);
    expect(seen, [
      'sip auth-failure from 192.0.2.7 port 44395 UDP: '
          'REGISTER user "ext100" -> 401',
    ]);

    // Accepted credentials are not reported.
    inner.receive(_request('REGISTER', 'sip:pbx.test', extra: _auth));
    await settle();
    await watched.send(utf8.encode(_response(200, 'REGISTER')), _scanner);
    expect(seen, hasLength(1));
  });

  test('requestUriHost', () {
    expect(SipGuard.requestUriHost('sip:1@1'), '1');
    expect(
        SipGuard.requestUriHost('SIP:Pbx.Test:5061;transport=tls'), 'pbx.test');
    expect(SipGuard.requestUriHost('sips:alice@[2001:db8::1]:5061'),
        '2001:db8::1');
    expect(SipGuard.requestUriHost('tel:+260211000100'), isNull);
  });
}
