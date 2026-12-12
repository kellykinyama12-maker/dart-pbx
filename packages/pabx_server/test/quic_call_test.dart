// Calls through the PBX between a phone on SIP over QUIC and one on UDP:
// registration with digest auth, INVITE, answer, ACK and BYE both ways,
// so the PBX also sends requests over the phone's QUIC connection.
@Tags(['loopback'])
@Timeout(Duration(seconds: 90))
library;

import 'dart:async';
import 'dart:io';

import 'package:pabx_core/pabx_core.dart';
import 'package:pabx_dialplan/pabx_dialplan.dart';
import 'package:pabx_server/pabx_server.dart';
import 'package:pabx_store/pabx_store.dart';
import 'package:pabx_testkit/pabx_testkit.dart';
import 'package:sip_auth/sip_auth.dart';
import 'package:sip_quic/sip_quic.dart';
import 'package:sip_transaction/sip_transaction.dart';
import 'package:sip_transport/sip_transport.dart';
import 'package:test/test.dart';

const _domain = 'pbx.test';
final _lo = InternetAddress.loopbackIPv4;
const _wait = Duration(seconds: 15);

Future<int> _freeUdpPort() async {
  final s = await RawDatagramSocket.bind(_lo, 0);
  final port = s.port;
  s.close();
  return port;
}

void main() {
  late MultiSipTransport transport;
  late PabxSipStack pbx;
  late VirtualPhone alice;
  late VirtualPhone bob;
  late QuicSipTransport aliceTransport;
  late UdpSipTransport bobTransport;

  setUp(() async {
    final store = InMemoryPabxStore();
    for (final (number, user) in [('100', 'alice'), ('101', 'bob')]) {
      await store.extensions.put(
        Extension(
          number: ExtensionNumber(number),
          sipUser: SipUser(user),
          ha1: computeHa1(
            algorithm: DigestAlgorithm.md5,
            username: user,
            realm: _domain,
            password: 'pw-$user',
          ),
        ),
      );
    }
    final udpPort = await _freeUdpPort();
    final quicPort = await _freeUdpPort();
    final config = PabxConfig(
      domain: _domain,
      bindAddress: '127.0.0.1',
      listeners: [
        SipListener(transport: SipTransportKind.udp, port: udpPort),
        SipListener(
          transport: SipTransportKind.quic,
          port: quicPort,
          certificate: 'server_cert.pem',
          privateKey: 'server_key.pem',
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

    aliceTransport =
        QuicSipTransport(bindAddress: _lo, port: 0, verifyPeer: false);
    await aliceTransport.start();
    bobTransport = UdpSipTransport(bindAddress: _lo, bindPort: 0);
    await bobTransport.start();
    VirtualPhone phone(String user, Endpoint registrar) => VirtualPhone(
          testbed: Testbed(),
          scheduler: const SystemScheduler(),
          user: user,
          domain: _domain,
          registrar: registrar,
          password: 'pw-$user',
        );
    alice = phone(
      'alice',
      Endpoint(address: _lo, port: quicPort, protocol: TransportProtocol.quic),
    );
    bob = phone(
      'bob',
      Endpoint(address: _lo, port: udpPort, protocol: TransportProtocol.udp),
    );
    await alice.start(transport: aliceTransport);
    await bob.start(transport: bobTransport);
    expect((await alice.register().timeout(_wait)).statusCode, 200);
    expect((await bob.register().timeout(_wait)).statusCode, 200);
  });

  tearDown(() async {
    await alice.close();
    await bob.close();
    await aliceTransport.close();
    await bobTransport.close();
    await pbx.stop();
    await transport.close();
  });

  test('the QUIC phone calls the UDP phone, which hangs up', () async {
    final ringing = bob.incomingCalls.first;
    final call = await alice.call('101');
    final incoming = await ringing.timeout(_wait);
    expect(incoming.invite.method, 'INVITE');
    incoming.answer();
    expect((await call.finalResponse.timeout(_wait)).statusCode, 200);
    await incoming.established.timeout(_wait);

    // The BYE reaches alice over her QUIC connection.
    expect(await incoming.hangup().timeout(_wait), 200);
    await call.remoteHangup.timeout(_wait);
    expect(aliceTransport.activeConnections, 1);
  });

  test('the UDP phone calls the QUIC phone, which hangs up', () async {
    final ringing = alice.incomingCalls.first;
    final call = await bob.call('100');
    // The INVITE reaches alice on a stream the PBX opened.
    final incoming = await ringing.timeout(_wait);
    incoming.answer();
    expect((await call.finalResponse.timeout(_wait)).statusCode, 200);
    await incoming.established.timeout(_wait);

    expect(await incoming.hangup().timeout(_wait), 200);
    await call.remoteHangup.timeout(_wait);
  });

  test('after a network change the QUIC phone still registers', () async {
    await aliceTransport.rebind();
    final again = await alice.register().timeout(_wait);
    expect(again.statusCode, 200);
    // Its Contact didn't change with the socket: still one binding, not a
    // second one the PBX would fork calls to.
    expect(again.contacts, hasLength(1));
    expect((await alice.unregister().timeout(_wait)).statusCode, 200);
  });
}
