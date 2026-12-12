// SIP over QUIC against a real server (the SBC): a QUIC phone and a UDP
// phone register and call each other through it, both ways.
//
//   DOMAIN=sbc.example.com A_USER=ext100 A_PASS=... B_USER=ext101 \
//   B_PASS=... [A_NUMBER=100 B_NUMBER=101] \
//     dart test test/remote_quic_test.dart -t interop
//
// The server's certificate chain is validated against the OS root
// store, and its name against DOMAIN.
@Tags(['interop'])
@Timeout(Duration(seconds: 120))
library;

import 'dart:io';

import 'package:pabx_testkit/pabx_testkit.dart';
import 'package:sip_quic/sip_quic.dart';
import 'package:sip_transaction/sip_transaction.dart';
import 'package:sip_transport/sip_transport.dart';
import 'package:test/test.dart';

final _env = Platform.environment;
final _domain = _env['DOMAIN'] ?? '';
final _aUser = _env['A_USER'] ?? '';
final _aPass = _env['A_PASS'] ?? '';
final _aNumber = _env['A_NUMBER'] ?? '100';
final _bUser = _env['B_USER'] ?? '';
final _bPass = _env['B_PASS'] ?? '';
final _bNumber = _env['B_NUMBER'] ?? '101';
final _skip = _domain.isEmpty ? 'needs DOMAIN and credentials' : null;
const _wait = Duration(seconds: 20);

void main() {
  if (_skip != null) {
    test('remote SIP over QUIC', () {}, skip: _skip);
    return;
  }
  late QuicSipTransport aTransport;
  var registered = false;
  late UdpSipTransport bTransport;
  late VirtualPhone a;
  late VirtualPhone b;

  setUpAll(() async {
    final server = (await InternetAddress.lookup(_domain))
        .firstWhere((x) => x.type == InternetAddressType.IPv4);
    aTransport = QuicSipTransport(
      bindAddress: InternetAddress.anyIPv4,
      port: 0,
      serverNameFor: (_) => _domain,
    );
    await aTransport.start();
    bTransport = UdpSipTransport(
      bindAddress: InternetAddress.anyIPv4,
      bindPort: 0,
    );
    await bTransport.start();
    VirtualPhone phone(String user, String pass, Endpoint registrar) =>
        VirtualPhone(
          testbed: Testbed(),
          scheduler: const SystemScheduler(),
          user: user,
          domain: _domain,
          registrar: registrar,
          password: pass,
        );
    a = phone(
      _aUser,
      _aPass,
      Endpoint(address: server, port: 443, protocol: TransportProtocol.quic),
    );
    b = phone(
      _bUser,
      _bPass,
      Endpoint(address: server, port: 5060, protocol: TransportProtocol.udp),
    );
    await a.start(transport: aTransport);
    await b.start(transport: bTransport);
  });

  tearDownAll(() async {
    if (registered) {
      await a.unregister().timeout(_wait);
      await b.unregister().timeout(_wait);
    }
    await a.close();
    await b.close();
    await aTransport.close();
    await bTransport.close();
  });

  test('both register (A over QUIC, B over UDP)', () async {
    expect((await a.register().timeout(_wait)).statusCode, 200);
    expect((await b.register().timeout(_wait)).statusCode, 200);
    registered = true;
  });

  test('the QUIC phone calls the UDP phone', () async {
    final ringing = b.incomingCalls.first;
    final call = await a.call(_bNumber);
    final incoming = await ringing.timeout(_wait);
    incoming.answer();
    expect((await call.finalResponse.timeout(_wait)).statusCode, 200);
    await Future<void>.delayed(const Duration(seconds: 2));
    expect(await call.hangup().timeout(_wait), 200);
  });

  test('the UDP phone calls the QUIC phone; it hangs up', () async {
    final ringing = a.incomingCalls.first;
    final call = await b.call(_aNumber);
    final incoming = await ringing.timeout(_wait);
    incoming.answer();
    expect((await call.finalResponse.timeout(_wait)).statusCode, 200);
    await Future<void>.delayed(const Duration(seconds: 2));
    expect(await incoming.hangup().timeout(_wait), 200);
    await call.remoteHangup.timeout(_wait);
  });

  test('a call survives the QUIC phone changing address', () async {
    final ringing = a.incomingCalls.first;
    final call = await b.call(_aNumber);
    final incoming = await ringing.timeout(_wait);
    incoming.answer();
    expect((await call.finalResponse.timeout(_wait)).statusCode, 200);

    // As on a network switch: a new socket, so a new address and port.
    final before = aTransport.boundEndpoint.port;
    await aTransport.rebind();
    expect(aTransport.boundEndpoint.port, isNot(before));
    await Future<void>.delayed(const Duration(seconds: 2));

    // The server's BYE goes where A registered from: the connection
    // has moved, and takes it to A's new address.
    expect(await call.hangup().timeout(_wait), 200);
    await incoming.remoteHangup.timeout(_wait);
    expect(aTransport.activeConnections, 1);
  });

  test('after the move the QUIC phone still calls out', () async {
    final ringing = b.incomingCalls.first;
    final call = await a.call(_bNumber);
    final incoming = await ringing.timeout(_wait);
    incoming.answer();
    expect((await call.finalResponse.timeout(_wait)).statusCode, 200);
    expect(await call.hangup().timeout(_wait), 200);
  });
}
