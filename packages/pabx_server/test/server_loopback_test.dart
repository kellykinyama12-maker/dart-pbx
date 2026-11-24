@Tags(['loopback'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

/// Runs the real executable on a local UDP port and checks that it
/// answers SIP: an unauthenticated REGISTER must get a 401 challenge.
void main() {
  test('bin/pabx_server.dart answers REGISTER with a 401 challenge', () async {
    final probe = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = probe.port;
    probe.close();

    final dir = await Directory.systemTemp.createTemp('pabx_server');
    addTearDown(() => dir.delete(recursive: true));
    final config = File('${dir.path}/pabx.yaml')..writeAsStringSync('''
pbx:
  domain: pbx.test
  bindAddress: 127.0.0.1
  sipPort: $port
extensions:
  - {number: '100', sipUser: alice, password: pw}
''');

    final server = await Process.start(
      Platform.resolvedExecutable,
      ['run', 'bin/pabx_server.dart', '--config', config.path],
    );
    addTearDown(server.kill);
    final output = StringBuffer();
    final listening = Completer<void>();
    server.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen((line) {
      output.writeln(line);
      if (line.contains('listening on') && !listening.isCompleted) {
        listening.complete();
      }
    });
    server.stderr.transform(utf8.decoder).listen(output.write);
    await listening.future.timeout(
      const Duration(seconds: 90),
      onTimeout: () => fail('server did not start:\n$output'),
    );
    expect('$output', contains('plaintext password'));

    final client =
        await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(client.close);
    final response = Completer<String>();
    client.listen((event) {
      final dg = event == RawSocketEvent.read ? client.receive() : null;
      if (dg != null && !response.isCompleted) {
        response.complete(utf8.decode(dg.data));
      }
    });
    client.send(
      utf8.encode(
        'REGISTER sip:pbx.test SIP/2.0\r\n'
        'Via: SIP/2.0/UDP 127.0.0.1:${client.port};branch=z9hG4bK-smoke\r\n'
        'Max-Forwards: 70\r\n'
        'From: <sip:alice@pbx.test>;tag=s\r\n'
        'To: <sip:alice@pbx.test>\r\n'
        'Call-ID: smoke-1\r\n'
        'CSeq: 1 REGISTER\r\n'
        'Contact: <sip:alice@127.0.0.1:${client.port}>\r\n'
        'Content-Length: 0\r\n\r\n',
      ),
      InternetAddress.loopbackIPv4,
      port,
    );

    final reply = await response.future.timeout(const Duration(seconds: 10));
    expect(reply, startsWith('SIP/2.0 401'));
    expect(reply, contains('WWW-Authenticate: digest realm="pbx.test"'));
  });
}
