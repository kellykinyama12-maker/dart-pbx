import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:pabx_core/pabx_core.dart';
import 'package:pabx_dialplan/pabx_dialplan.dart';
import 'package:pabx_server/pabx_server.dart';
import 'package:pabx_store/pabx_store.dart';
import 'package:sip_auth/sip_auth.dart';
import 'package:sip_core/sip_core.dart';
import 'package:sip_quic/sip_quic.dart';
import 'package:sip_transport/sip_transport.dart';
import 'package:test/test.dart';

const _domain = 'pbx.test';

Future<int> _freePort() async {
  final s = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final port = s.port;
  await s.close();
  return port;
}

Future<int> _freeUdpPort() async {
  final s = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
  final port = s.port;
  s.close();
  return port;
}

String _register(String token, int localPort) =>
    'REGISTER sip:$_domain SIP/2.0\r\n'
    'Via: SIP/2.0/$token 127.0.0.1:$localPort;branch=z9hG4bK-$token\r\n'
    'Max-Forwards: 70\r\n'
    'From: <sip:alice@$_domain>;tag=t\r\n'
    'To: <sip:alice@$_domain>\r\n'
    'Call-ID: listeners-$token\r\n'
    'CSeq: 1 REGISTER\r\n'
    'Contact: <sip:alice@127.0.0.1:$localPort>\r\n'
    'Content-Length: 0\r\n\r\n';

Future<String> _overStream(Socket socket, String token) async {
  final reply = Completer<String>();
  final buffer = StringBuffer();
  socket.listen((data) {
    buffer.write(utf8.decode(data));
    if ('$buffer'.contains('\r\n\r\n') && !reply.isCompleted) {
      reply.complete('$buffer');
    }
  });
  socket.write(_register(token, socket.port));
  try {
    return await reply.future.timeout(const Duration(seconds: 10));
  } finally {
    await socket.close();
  }
}

Future<String> _overWebSocket(WebSocket ws, String token) async {
  final reply = ws.first.timeout(const Duration(seconds: 10));
  ws.add(_register(token, 1));
  try {
    final data = await reply;
    return data is String ? data : utf8.decode(data as List<int>);
  } finally {
    await ws.close();
  }
}

void main() {
  late InMemoryPabxStore store;
  late MultiSipTransport transport;
  late PabxSipStack pbx;
  late Map<SipTransportKind, int> ports;

  setUp(() async {
    store = InMemoryPabxStore();
    await store.extensions.put(
      Extension(
        number: ExtensionNumber('100'),
        sipUser: SipUser('alice'),
        ha1: computeHa1(
          algorithm: DigestAlgorithm.md5,
          username: 'alice',
          realm: _domain,
          password: 'pw',
        ),
      ),
    );
    ports = {
      SipTransportKind.udp: await _freeUdpPort(),
      for (final k in SipTransportKind.values.skip(1))
        k: k == SipTransportKind.quic
            ? await _freeUdpPort()
            : await _freePort(),
    };
    final config = PabxConfig(
      domain: _domain,
      bindAddress: '127.0.0.1',
      listeners: [
        for (final MapEntry(key: kind, value: port) in ports.entries)
          SipListener(
            transport: kind,
            port: port,
            certificate: kind.secure ? 'server_cert.pem' : null,
            privateKey: kind.secure ? 'server_key.pem' : null,
          ),
      ],
    );
    transport = await openSipTransports(config, baseDir: 'test/fixtures');
    pbx = PabxSipStack(
      config: config,
      dialplanConfig: DialplanConfig(),
      store: store,
      transport: transport,
    );
    await pbx.start();
  });

  tearDown(() async {
    await pbx.stop();
    await transport.close();
  });

  test('the router knows every listener protocol', () {
    expect(pbx.router.transports, {
      TransportProtocol.udp,
      TransportProtocol.tcp,
      TransportProtocol.tls,
      TransportProtocol.ws,
      TransportProtocol.wss,
      TransportProtocol.quic,
    });
  });

  final clients = <SipTransportKind, (String, Future<String> Function(int))>{
    SipTransportKind.udp: (
      'UDP',
      (port) async {
        final socket =
            await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
        final reply = Completer<String>();
        socket.listen((event) {
          final dg = event == RawSocketEvent.read ? socket.receive() : null;
          if (dg != null && !reply.isCompleted) {
            reply.complete(utf8.decode(dg.data));
          }
        });
        socket.send(
          utf8.encode(_register('UDP', socket.port)),
          InternetAddress.loopbackIPv4,
          port,
        );
        try {
          return await reply.future.timeout(const Duration(seconds: 10));
        } finally {
          socket.close();
        }
      },
    ),
    SipTransportKind.tcp: (
      'TCP',
      (port) async => _overStream(
            await Socket.connect(InternetAddress.loopbackIPv4, port),
            'TCP',
          ),
    ),
    SipTransportKind.tls: (
      'TLS',
      (port) async => _overStream(
            await SecureSocket.connect(
              InternetAddress.loopbackIPv4,
              port,
              onBadCertificate: (_) => true,
            ),
            'TLS',
          ),
    ),
    SipTransportKind.ws: (
      'WS',
      (port) async => _overWebSocket(
            await WebSocket.connect('ws://127.0.0.1:$port',
                protocols: const ['sip']),
            'WS',
          ),
    ),
    SipTransportKind.wss: (
      'WSS',
      (port) async => _overWebSocket(
            await WebSocket.connect(
              'wss://127.0.0.1:$port',
              protocols: const ['sip'],
              customClient: HttpClient()
                ..badCertificateCallback = (_, __, ___) => true,
            ),
            'WSS',
          ),
    ),
    SipTransportKind.quic: (
      'QUIC',
      (port) async {
        final phone = QuicSipTransport(
          bindAddress: InternetAddress.loopbackIPv4,
          port: 0,
          verifyPeer: false,
        );
        await phone.start();
        try {
          final reply = phone.incoming.first;
          await phone.send(
            utf8.encode(_register('QUIC', phone.localEndpoint.port)),
            Endpoint(
              address: InternetAddress.loopbackIPv4,
              port: port,
              protocol: TransportProtocol.quic,
            ),
          );
          final m = await reply.timeout(const Duration(seconds: 10));
          return utf8.decode((m.message as SipResponse).buffer);
        } finally {
          await phone.close();
        }
      },
    ),
  };

  for (final MapEntry(key: kind, value: (token, exchange)) in clients.entries) {
    test('answer REGISTER over $token on its own flow', () async {
      final reply = await exchange(ports[kind]!);

      expect(reply, startsWith('SIP/2.0 401'));
      expect(reply, contains('SIP/2.0/$token 127.0.0.1'));
      expect(reply, contains('realm="$_domain"'));
    });
  }
}
