@Tags(['loopback'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:pabx_ari_client/pabx_ari_client.dart';
import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

const _key = 'loopback-ari-key-0123';

/// The real executable with an `ari:` section: a scanner's probe on SIP
/// reaches an ARI client as a `GuardDetection` event, and `/system`
/// carries what docs/api/openapi.yaml requires.
void main() {
  test('bin/pabx_server.dart serves ARI events, system and metrics', () async {
    Future<int> freePort() async {
      final s = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final p = s.port;
      await s.close();
      return p;
    }

    final probe = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
    final sipPort = probe.port;
    probe.close();
    final ariPort = await freePort();

    final dir = await Directory.systemTemp.createTemp('pabx_ari');
    addTearDown(() => dir.delete(recursive: true));
    final config = File('${dir.path}/pabx.yaml')..writeAsStringSync('''
pbx:
  domain: pbx.test
  bindAddress: 127.0.0.1
  sipPort: $sipPort
ari:
  port: $ariPort
  tls: false
  keys:
    - {name: test, token: $_key, roles: [read, events]}
''');
    final server = await Process.start(
      Platform.resolvedExecutable,
      ['run', 'bin/pabx_server.dart', '--config', config.path],
    );
    addTearDown(server.kill);
    final output = StringBuffer();
    final ready = Completer<void>();
    server.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen((line) {
      output.writeln(line);
      if (line.contains('listening on') && !ready.isCompleted) {
        ready.complete();
      }
    });
    server.stderr.transform(utf8.decoder).listen(output.write);
    await ready.future.timeout(
      const Duration(seconds: 90),
      onTimeout: () => fail('server did not start:\n$output'),
    );
    expect('$output', contains('ARI on http://127.0.0.1:$ariPort/ari/'));

    final client = AriClient(
      Uri.parse('http://127.0.0.1:$ariPort/ari'),
      apiKey: _key,
    );
    addTearDown(client.close);

    final system = await client.system();
    final spec = loadYaml(
      File('../../docs/api/openapi.yaml').readAsStringSync(),
    ) as YamlMap;
    final required = ((((spec['components'] as YamlMap)['schemas']
            as YamlMap)['System'] as YamlMap)['required'] as YamlList)
        .cast<String>();
    expect(system.keys, containsAll(required));
    expect(system['domain'], 'pbx.test');
    expect(system['listeners'], [
      {'transport': 'udp', 'port': sipPort},
    ]);

    final detection = client
        .events(subscribe: {'security'})
        .firstWhere((e) => e.type == 'GuardDetection')
        .timeout(const Duration(seconds: 10));
    // Let the event stream connect before the probe.
    await Future<void>.delayed(const Duration(milliseconds: 300));
    final scanner =
        await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(scanner.close);
    scanner.send(
      utf8.encode(
        'OPTIONS sip:1@1.1.1.1 SIP/2.0\r\n'
        'Via: SIP/2.0/UDP 127.0.0.1:${scanner.port};branch=z9hG4bK-scan\r\n'
        'Max-Forwards: 70\r\n'
        'From: <sip:100@1.1.1.1>;tag=s\r\n'
        'To: <sip:1@1.1.1.1>\r\n'
        'Call-ID: scan-1\r\n'
        'CSeq: 1 OPTIONS\r\n'
        'Content-Length: 0\r\n\r\n',
      ),
      InternetAddress.loopbackIPv4,
      sipPort,
    );
    final e = await detection;
    expect(e['kind'], 'scan');
    expect(e['address'], '127.0.0.1');
    expect(e['port'], scanner.port);
    expect(e.server, system['server']);

    final metrics = await client.metrics();
    expect(metrics, contains('pabx_calls_active 0'));
    expect(metrics, contains('pabx_ari_event_clients'));
  });
}
