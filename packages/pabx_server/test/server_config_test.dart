import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:pabx_admin/pabx_admin.dart';
import 'package:pabx_ari/pabx_ari.dart';
import 'package:pabx_core/pabx_core.dart';
import 'package:pabx_media_engine/pabx_media_engine.dart';
import 'package:pabx_server/pabx_server.dart';
import 'package:pabx_store/pabx_store.dart';
import 'package:sip_auth/sip_auth.dart';
import 'package:sip_b2bua/sip_b2bua.dart';
import 'package:sip_media/sip_media.dart';
import 'package:test/test.dart';

void main() {
  group('PabxServerConfig', () {
    test('parses the shipped example config', () async {
      final config = PabxServerConfig.parseYaml(
        await File('example/pabx.yaml').readAsString(),
      );

      expect(config.pbx.domain, 'pbx.lan');
      expect(config.pbx.ringTimeout, const Duration(seconds: 30));
      expect(config.advertiseAddress, '192.168.1.10');
      expect(config.pbx.listeners.map((l) => l.transport), [
        SipTransportKind.udp,
        SipTransportKind.tcp,
        SipTransportKind.ws,
      ]);
      expect(config.snapshotPath, 'data/pbx.json');
      expect(config.cdr.csvPath, 'data/cdr.csv');
      expect(config.extensions.map((e) => e.number.value), ['100', '101']);
      expect(config.extensions[1].maxDevices, 2);
      expect(config.trunks.single.callerId, E164Number('+260211000000'));
      expect(config.inboundRoutes.single.target, ExtensionNumber('100'));
      expect(config.dialplan.outboundRules.map((r) => r.name),
          ['national', 'e164']);
      expect(config.dialplan.emergencyTrunk, TrunkId('carrier'));
    });

    test('tenants: each with its own realm, dial plan and numbers', () async {
      const yaml = '''
pbx: {domain: pbx.example.com}
extensions:
  - {number: '100', sipUser: alice, password: secret1}
inboundRoutes:
  - {number: '+260211000100', target: '100'}
tenants:
  - id: nexus
    name: Nexus
    domains: [pbx.nexus.example]
    dialplan: {emergencyNumbers: ['999']}
    extensions:
      - {number: '100', sipUser: alice, password: secret1}
    trunks:
      - {id: carrier, host: 203.0.113.5}
    inboundRoutes:
      - {number: '+260211000200', target: '100'}
  - {id: teams-only}
''';
      final config = PabxServerConfig.parseYaml(yaml);
      expect(config.tenants.map((t) => t.tenant.id.value),
          ['nexus', 'teams-only']);
      final z = config.tenants.first;
      expect(z.tenant.name, 'Nexus');
      expect(z.dialplan.emergencyNumbers, {'999'});
      expect(config.tenants.last.dialplan.emergencyNumbers,
          isNot(contains('999')));
      // The same password hashes differently in each realm.
      expect(z.extensions.single.ha1, isNot(config.extensions.single.ha1));
      expect(
          z.extensions.single.ha1,
          computeHa1(
              algorithm: DigestAlgorithm.md5,
              username: 'alice',
              realm: 'pbx.nexus.example',
              password: 'secret1'));

      final store = InMemoryPabxStore();
      await config.seed(store);
      expect((await store.tenants.all()).map((t) => t.id.value),
          ['nexus', 'teams-only']);
      final scope = store.tenant(TenantId('nexus'));
      expect(await scope.extensions.all(), hasLength(1));
      expect(await scope.trunks.byId(TrunkId('carrier')), isNotNull);
      expect(await store.trunks.all(), isEmpty, reason: 'not the default');
      expect(
          await store.didOwner(E164Number('+260211000200')), TenantId('nexus'));
      expect(await store.didOwner(E164Number('+260211000100')),
          TenantId.defaultTenant);
    });

    test('tenants: conflicts are refused', () {
      String with_(String tenants) => 'pbx: {domain: pbx.example.com}\n'
          'inboundRoutes: [{number: "+260211000100", target: "100"}]\n'
          'tenants:\n$tenants';
      for (final (bad, why) in [
        ('  - {id: default}\n', 'default is the top level'),
        ('  - {id: a}\n  - {id: a}\n', 'id twice'),
        ('  - {id: a, domains: [pbx.example.com]}\n', 'the PBX domain'),
        (
          '  - {id: a, domains: [x.com]}\n  - {id: b, domains: [X.com]}\n',
          'a domain twice'
        ),
        (
          '  - {id: a, inboundRoutes: [{number: "+260211000100", target: "1"}]}\n',
          "another tenant's DID"
        ),
        (
          '  - {id: a, extensions: [{number: "100", sipUser: a, ha1: '
              '"0123456789abcdef0123456789abcdef"}]}\n',
          'extensions without a domain'
        ),
        ('  - {id: Bad}\n', 'id not a host label'),
      ]) {
        expect(
            () => PabxServerConfig.parseYaml(with_(bad)), throwsFormatException,
            reason: why);
      }
    });

    test('tenants: their own CDR sinks and ARI keys', () {
      const key = '0123456789abcdef0123456789abcdef'
          '0123456789abcdef0123456789abcdef';
      String yaml(String tenantOfKey) => '''
pbx: {domain: pbx.example.com}
ari:
  keys:
    - {name: ops, tokenSha256: '$key', roles: [admin]}
    - {name: crm, tokenSha256: '${key.replaceFirst('0', '1')}', roles: [read], tenant: $tenantOfKey}
tenants:
  - id: nexus
    cdr: {csv: data/nexus.csv, webhook: 'https://crm.nexus.test/cdr'}
''';
      final config = PabxServerConfig.parseYaml(yaml('nexus'));
      expect(config.tenants.single.cdr.csvPath, 'data/nexus.csv');
      expect(config.tenants.single.cdr.webhook?.host, 'crm.nexus.test');
      expect(config.ari!.keys.map((k) => k.tenant?.value), [null, 'nexus']);
      expect(
          () => PabxServerConfig.parseYaml(yaml('acme')), throwsFormatException,
          reason: 'a key of a tenant that is not configured');
    });

    test('per-tenant metrics, only when there are tenants', () {
      String text(Map<TenantId, int> started) {
        final out = PrometheusText();
        ariPbxMetrics(out,
            startedAt: DateTime.utc(2026),
            activeCalls: 0,
            ringingCalls: 0,
            tenantCalls: {TenantId('nexus'): 2},
            tenantCallsStarted: started);
        return '$out';
      }

      final t = text({TenantId.defaultTenant: 5, TenantId('nexus'): 3});
      expect(t, contains('pabx_tenant_calls{tenant="nexus"} 2'));
      expect(t, contains('pabx_tenant_calls{tenant="default"} 0'));
      expect(t, contains('pabx_tenant_calls_started_total{tenant="nexus"} 3'));
      expect(
          t, contains('pabx_tenant_calls_started_total{tenant="default"} 5'));
      final out = PrometheusText();
      ariPbxMetrics(out,
          startedAt: DateTime.utc(2026),
          activeCalls: 0,
          ringingCalls: 0,
          tenantCallsStarted: {TenantId.defaultTenant: 5});
      expect('$out', isNot(contains('pabx_tenant')));
    });

    test('reads the cdr section and rejects bad values', () {
      final config = PabxServerConfig.parseYaml('''
pbx: {domain: pbx.test}
cdr:
  csv: data/cdr.csv
  webhook: https://billing.example.com/cdr
  webhookHeaders: {Authorization: Bearer x}
''');
      expect(config.cdr.csvPath, 'data/cdr.csv');
      expect(config.cdr.webhook, Uri.parse('https://billing.example.com/cdr'));
      expect(config.cdr.webhookHeaders, {'Authorization': 'Bearer x'});
      expect(
        PabxServerConfig.parseYaml('pbx: {domain: pbx.test}').cdr.enabled,
        isFalse,
      );
      for (final bad in [
        'cdr: {webhook: ftp://x/cdr}',
        'cdr: {csv: 5}',
        'cdr: {webhook: http://x, webhookHeaders: {a: 1}}',
      ]) {
        expect(
          () => PabxServerConfig.parseYaml('pbx: {domain: pbx.test}\n$bad'),
          throwsFormatException,
          reason: bad,
        );
      }
    });

    test('reads the sipTrace section, hashing a plaintext token', () {
      final hash = 'AB' * 32;
      final config = PabxServerConfig.parseYaml('''
pbx: {domain: pbx.test}
sipTrace:
  port: 8089
  tokenSha256: [$hash]
  token: a-long-enough-token
  redact: false
''');
      final t = config.sipTrace!;
      expect(t.port, 8089);
      expect(t.tokenHashes, {
        hash.toLowerCase(),
        hashTraceToken('a-long-enough-token'),
      });
      expect(t.tls, isTrue);
      expect(t.redact, isFalse);
      expect(config.warnings.single, contains('plaintext token'));
      expect(
        PabxServerConfig.parseYaml('pbx: {domain: pbx.test}').sipTrace,
        isNull,
      );
      for (final bad in [
        'sipTrace: {port: 8089}',
        'sipTrace: {port: 0, token: a-long-enough-token}',
        'sipTrace: {port: 8089, token: short}',
        'sipTrace: {port: 8089, tokenSha256: [abc]}',
        'sipTrace: {port: 8089, token: a-long-enough-token, tls: yes-please}',
      ]) {
        expect(
          () => PabxServerConfig.parseYaml('pbx: {domain: pbx.test}\n$bad'),
          throwsFormatException,
          reason: bad,
        );
      }
    });

    test('reads the ari section: keys, roles, defaults', () {
      final config = PabxServerConfig.parseYaml('''
pbx: {domain: pbx.test}
ari:
  keys:
    - {name: wallboard, tokenSha256: ${'a' * 64}, roles: [read, events]}
    - {name: ivr, token: a-long-enough-token, roles: ['apps:main-ivr']}
''');
      final a = config.ari!;
      expect(a.port, 8088);
      expect(a.tls, isTrue);
      expect(a.replayBuffer, 10000);
      expect(a.keys.map((k) => k.name), ['wallboard', 'ivr']);
      expect(a.keys.first.roles, {'read', 'events'});
      expect(a.keys.last.sha256, hashAriKey('a-long-enough-token'));
      expect(config.warnings.single, contains('plaintext token for key "ivr"'));
      expect(
        PabxServerConfig.parseYaml('pbx: {domain: pbx.test}').ari,
        isNull,
      );
      for (final bad in [
        'ari: {port: 8088}',
        'ari: {keys: []}',
        'ari: {keys: [{name: a, token: short, roles: [read]}]}',
        'ari: {keys: [{name: a, token: a-long-enough-token, roles: [root]}]}',
        'ari: {keys: [{name: a, token: a-long-enough-token}]}',
        'ari: {keys: [{name: a, roles: [read]}]}',
        'ari: {keys: [{name: a, token: a-long-enough-token, roles: [read]}, '
            '{name: a, token: another-long-token, roles: [read]}]}',
        'ari: {port: 0, keys: [{name: a, token: a-long-enough-token, '
            'roles: [read]}]}',
      ]) {
        expect(
          () => PabxServerConfig.parseYaml('pbx: {domain: pbx.test}\n$bad'),
          throwsFormatException,
          reason: bad,
        );
      }
    });

    test('parses the cloud deployment example', () async {
      final config = PabxServerConfig.parseYaml(
        await File('../../deploy/pabx.cloud.example.yaml').readAsString(),
      );
      expect(config.pbx.media, MediaMode.inprocess);
      expect(config.advertiseAddress, '203.0.113.10');
      expect(config.pbx.listeners.map((l) => l.transport), [
        SipTransportKind.udp,
        SipTransportKind.tls,
        SipTransportKind.wss,
      ]);
      expect(config.warnings, isEmpty);
    });

    test('turns a plaintext password into the HA1 and warns', () {
      final config = PabxServerConfig.parseYaml('''
pbx: {domain: pbx.test}
extensions:
  - {number: '100', sipUser: alice, password: s3cret}
''');

      final ha1 = computeHa1(
        algorithm: DigestAlgorithm.md5,
        username: 'alice',
        realm: 'pbx.test',
        password: 's3cret',
      );
      expect(config.extensions.single.ha1, ha1);
      expect(config.warnings.single, contains('ha1: $ha1'));
    });

    test('seeds a store, keeping entries the config does not mention',
        () async {
      final store = InMemoryPabxStore();
      await store.trunks.put(Trunk(id: TrunkId('legacy'), host: 'old.example'));
      final config = PabxServerConfig.parseYaml('''
pbx: {domain: pbx.test}
trunks:
  - {id: carrier, host: 203.0.113.5}
''');

      await config.seed(store);

      expect((await store.trunks.all()).map((t) => t.id.value),
          ['carrier', 'legacy']);
    });

    test('reports bad configs clearly', () {
      Matcher fails(String text) => throwsA(
            isA<FormatException>()
                .having((e) => e.message, 'message', contains(text)),
          );
      expect(() => PabxServerConfig.parseYaml('- a list'), fails('mapping'));
      expect(() => PabxServerConfig.parseYaml('store: {}'), fails('"pbx"'));
      expect(
        () => PabxServerConfig.parseYaml('pbx: {domain: x}\ntrunks: {a: 1}'),
        fails('"trunks"'),
      );
      expect(
        () => PabxServerConfig.parseYaml('''
pbx: {domain: pbx.test}
extensions:
  - {number: '100', sipUser: a, password: p, ha1: 0123456789abcdef0123456789abcdef}
'''),
        fails('either password or ha1'),
      );
      expect(() => PabxServerConfig.parseYaml('pbx: [unclosed'),
          fails('invalid YAML'));
    });
  });

  test('the in-process engine needs a concrete media address', () async {
    final wildcard = PabxConfig(domain: 'pbx.test', media: MediaMode.inprocess);
    expect(() => inProcessMediaEngine(wildcard), throwsFormatException);
    expect(
      () => inProcessMediaEngine(wildcard, advertiseAddress: 'pbx.lan'),
      throwsFormatException,
      reason: 'SDP needs an IP, not a name',
    );

    final engine = inProcessMediaEngine(
      PabxConfig(
        domain: 'pbx.test',
        media: MediaMode.inprocess,
        rtpPortMin: 30000,
        rtpPortMax: 30099,
      ),
      advertiseAddress: '192.0.2.10',
    );
    addTearDown(engine.close);
    expect(engine.advertisedAddress.address, '192.0.2.10');
    expect((engine.pool.minPort, engine.pool.maxPort), (30000, 30099));
  });

  test('mediaWorkers picks the engine: workers, or the main isolate', () async {
    PabxConfig pbx(int? workers, {int max = 30099}) => PabxConfig(
          domain: 'pbx.test',
          media: MediaMode.inprocess,
          rtpPortMin: 30000,
          rtpPortMax: max,
          mediaWorkers: workers,
        );
    expect(mediaWorkersFor(pbx(null), cores: 1), 1);
    expect(mediaWorkersFor(pbx(null), cores: 4), 3);
    expect(mediaWorkersFor(pbx(0), cores: 4), 0);

    final single =
        await startMediaEngine(pbx(0), advertiseAddress: '192.0.2.10');
    addTearDown(single.close);
    expect(single, isA<InProcessMediaEngine>());

    final pool = await startMediaEngine(pbx(2), advertiseAddress: '192.0.2.10');
    addTearDown(pool.close);
    expect(pool, isA<MediaWorkerPool>());
    expect((pool as MediaWorkerPool).workerCount, 2);

    expect(
      () =>
          startMediaEngine(pbx(8, max: 30010), advertiseAddress: '192.0.2.10'),
      throwsA(isA<FormatException>()
          .having((e) => e.message, 'message', contains('widen rtpPorts'))),
    );
  });

  test('anchorBodyRewriter offers the caller leg and answers the callee leg',
      () async {
    final engine = FakeRtpengine();
    final transport = FakeRtpengineTransport(engine.handle);
    final rewrite = anchorBodyRewriter(
      MediaAnchor(
        client: RtpengineClient(transport: transport),
        defaultFlags: sipPhoneFlags,
      ),
    );
    final sdp = Uint8List.fromList(utf8.encode('v=0\r\n'));

    await rewrite(sdp, 'application/sdp', 'call-1', B2buaBodyPhase.aOfferToB);
    await rewrite(sdp, 'application/sdp', 'call-1', B2buaBodyPhase.bAnswerToA);
    final untouched = await rewrite(
      sdp,
      'text/plain',
      'call-1',
      B2buaBodyPhase.aOfferToB,
    );

    expect(
      transport.requests.map((r) => '${r.method} ${r.path}'),
      [
        allOf(startsWith('POST'), contains('call-1'), contains('offer')),
        allOf(startsWith('POST'), contains('call-1'), contains('answer')),
      ],
    );
    expect(untouched, same(sdp));
  });
}
