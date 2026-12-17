import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:pabx_ari/pabx_ari.dart';
import 'package:pabx_ari_client/pabx_ari_client.dart';
import 'package:pabx_core/pabx_core.dart';
import 'package:test/test.dart';

const _readKey = 'read-key-0123456789';
const _eventsKey = 'events-key-0123456789';
const _adminKey = 'admin-key-0123456789';
const _nexusKey = 'nexus-key-0123456789';

AriEvent _registered(String ext) => AriEvent.of(
      DeviceRegistered(
        DateTime.utc(2026, 12, 10),
        extension: ExtensionNumber(ext),
        contact: 'sip:$ext@192.0.2.1',
        expires: const Duration(seconds: 60),
      ),
    );

AriEvent _ended(String id, {TenantId tenant = TenantId.defaultTenant}) =>
    AriEvent.of(
      CallEnded(
        DateTime.utc(2026, 12, 10),
        tenant: tenant,
        callId: id,
        disposition: CallDisposition.answered,
      ),
    );

void main() {
  late AriEventLog log;
  late AriServer server;
  late List<String> logs;
  var now = DateTime.utc(2026, 12, 10, 12);

  AriServer newServer({int maxClients = 16, double rate = 1000}) => AriServer(
        keys: AriKeyring([
          AriKey(
            name: 'wallboard',
            sha256: hashAriKey(_readKey),
            roles: {AriRoles.read},
          ),
          AriKey(
            name: 'tail',
            sha256: hashAriKey(_eventsKey),
            roles: {AriRoles.events},
          ),
          AriKey(
            name: 'ops',
            sha256: hashAriKey(_adminKey),
            roles: {AriRoles.admin},
          ),
          AriKey(
            name: 'nexus-crm',
            sha256: hashAriKey(_nexusKey),
            roles: {AriRoles.admin},
            tenant: TenantId('nexus'),
          ),
        ]),
        events: log,
        system: () => {
          'name': 'dart_pabx',
          'version': 'test',
          'started_at': '2026-12-10T12:00:00.000Z',
          'uptime_seconds': 5,
          'domain': 'pbx.test',
        },
        metrics: (out) => out.gauge('pabx_calls_active', 'Answered calls.', 3),
        maxClients: maxClients,
        rate: rate,
        burst: 5,
        onLog: (level, m) => logs.add('$level $m'),
        clock: () => now,
      );

  setUp(() async {
    logs = [];
    now = DateTime.utc(2026, 12, 10, 12);
    log = AriEventLog(capacity: 4, server: 'boot1');
    server = newServer();
    await server.start(address: InternetAddress.loopbackIPv4, port: 0);
  });

  tearDown(() => server.close());

  Uri url(String path) =>
      Uri.parse('http://127.0.0.1:${server.port}/ari/$path');

  AriClient client(String key) => AriClient(url(''), apiKey: key);

  Future<(int, Map<String, Object?>, HttpHeaders)> get(
    String path, {
    String? key,
    String method = 'GET',
  }) async {
    final http = HttpClient();
    try {
      final req = await http.openUrl(method, url(path));
      if (key != null) {
        req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $key');
      }
      final res = await req.close();
      final body = await utf8.decodeStream(res);
      return (
        res.statusCode,
        body.startsWith('{')
            ? jsonDecode(body) as Map<String, Object?>
            : <String, Object?>{},
        res.headers,
      );
    } finally {
      http.close();
    }
  }

  group('REST', () {
    test('health needs no key; system needs read', () async {
      expect(await client('wrong').health(), {'status': 'ok'});
      final system = await client(_readKey).system();
      expect(system['domain'], 'pbx.test');
      expect(system['server'], 'boot1');
      expect(system['event_clients'], 0);
    });

    test('bad keys: 401 problem, logged for fail2ban, then lockout', () async {
      final (status, problem, headers) = await get('system', key: 'nope');
      expect(status, 401);
      expect(problem,
          {'type': 'about:blank', 'title': 'Unauthorized', 'status': 401});
      expect(headers.value(HttpHeaders.wwwAuthenticateHeader), 'Bearer');
      expect(
        headers.contentType?.mimeType,
        'application/problem+json',
      );
      expect(
          logs, contains('warn ari: rejected 127.0.0.1 (bad or missing key)'));
      // Matches deploy/fail2ban/pabx-ari.conf.
      final filter = File('../../deploy/fail2ban/pabx-ari.conf')
          .readAsLinesSync()
          .firstWhere((l) => l.startsWith('failregex'));
      final regex = RegExp(
        filter
            .substring(filter.indexOf('=') + 1)
            .trim()
            .replaceAll('<HOST>', r'(\S+)'),
      );
      expect(regex.firstMatch(logs.last)?.group(1), '127.0.0.1');

      for (var i = 0; i < 4; i++) {
        expect((await get('system')).$1, 401);
      }
      expect((await get('system', key: _readKey)).$1, 429,
          reason: 'locked out, even with a good key');
      now = now.add(const Duration(minutes: 11));
      expect((await get('system', key: _readKey)).$1, 200);
    });

    test('roles: 403 with the role needed; admin has all', () async {
      final (status, problem, _) = await get('system', key: _eventsKey);
      expect(status, 403);
      expect(problem['detail'], 'needs role read');
      expect((await get('system', key: _adminKey)).$1, 200);
      await expectLater(
        client(_readKey).events().first,
        throwsA(isA<AriException>()
            .having((e) => e.status, 'status', 403)
            .having((e) => e.isPermanent, 'permanent', isTrue)),
      );
    });

    test('unknown paths 404, other methods 405', () async {
      expect((await get('nothing', key: _adminKey)).$1, 404);
      final (status, _, headers) =
          await get('system', key: _adminKey, method: 'POST');
      expect(status, 405);
      expect(headers.value(HttpHeaders.allowHeader), 'GET');
    });

    test('rate limit per key', () async {
      await server.close();
      server = newServer(rate: 0.001);
      await server.start(address: InternetAddress.loopbackIPv4, port: 0);
      for (var i = 0; i < 5; i++) {
        expect((await get('system', key: _readKey)).$1, 200);
      }
      final (status, problem, _) = await get('system', key: _readKey);
      expect(status, 429);
      expect(problem['detail'], 'rate limit');
      expect((await get('system', key: _adminKey)).$1, 200,
          reason: 'other keys have their own budget');
    });

    test('metrics: Prometheus text, the PBX\'s and the API\'s', () async {
      log.add(_ended('c1'));
      final text = await client(_readKey).metrics();
      expect(text,
          contains('# TYPE pabx_calls_active gauge\npabx_calls_active 3'));
      expect(text, contains('pabx_ari_events_total 1'));
      expect(text, contains('pabx_ari_event_clients 0'));
    });
  });

  group('events', () {
    test('live events, filtered by category; system always', () async {
      final got = <AriEventMessage>[];
      final sub = client(_eventsKey)
          .events(subscribe: {AriCategories.calls}).listen(got.add);
      await _until(() => server.clientCount == 1);

      log
        ..add(_registered('100'))
        ..add(_ended('c1'));

      await _until(() => got.isNotEmpty);
      expect(got.single.type, 'CallEnded');
      expect(got.single.sequence, 2);
      expect(got.single['call_id'], 'c1');
      expect(got.single.server, 'boot1');
      await sub.cancel();
      await _until(() => server.clientCount == 0);
    });

    test("a tenant's key gets only its tenant's events; others all of them",
        () async {
      final mine = <AriEventMessage>[];
      final all = <AriEventMessage>[];
      final subs = [
        client(_nexusKey).events().listen(mine.add),
        client(_adminKey).events().listen(all.add),
      ];
      await _until(() => server.clientCount == 2);

      log
        ..add(_registered('100'))
        ..add(_ended('d1'))
        ..add(_ended('z1', tenant: TenantId('nexus')))
        ..add(_ended('a1', tenant: TenantId('acme')));

      await _until(() => all.length == 4 && mine.isNotEmpty);
      expect(mine.map((e) => e['call_id']), ['z1']);
      expect(mine.single['tenant'], 'nexus');
      expect(all.map((e) => e['tenant']), [null, null, 'nexus', 'acme']);
      // Its REST is scoped too: no system, metrics or endpoints.
      final (status, problem, _) = await get('system', key: _nexusKey);
      expect(status, 403);
      expect(problem['detail'], 'not available to tenant keys');
      for (final s in subs) {
        await s.cancel();
      }
      await _until(() => server.clientCount == 0);
    });

    test('since: replays what was missed, then EventsLost when it is gone',
        () async {
      for (var i = 1; i <= 3; i++) {
        log.add(_ended('c$i'));
      }
      final replayed = await client(_eventsKey)
          .events(since: 1, server: 'boot1')
          .take(2)
          .toList();
      expect([for (final e in replayed) e.sequence], [2, 3]);

      for (var i = 4; i <= 7; i++) {
        log.add(_ended('c$i'));
      }
      // The buffer (4) now holds 4..7; 2 and 3 are gone.
      final lost = await client(_eventsKey)
          .events(since: 1, server: 'boot1')
          .take(5)
          .toList();
      expect(lost.first.type, 'EventsLost');
      expect(lost.first['first_lost'], 2);
      expect(lost.first['last_lost'], 3);
      expect([for (final e in lost.skip(1)) e.sequence], [4, 5, 6, 7]);
    });

    test('a client from another boot gets EventsLost and the buffer', () async {
      log.add(_ended('c1'));
      final got = await client(_eventsKey)
          .events(since: 99, server: 'old-boot')
          .take(2)
          .toList();
      expect(got.first.type, 'EventsLost');
      expect(got.first['first_lost'], isNull);
      expect(got[1].sequence, 1);
    });

    test('bad parameters, no upgrade and too many clients', () async {
      await expectLater(
        client(_eventsKey).events(subscribe: {'nonsense'}).first,
        throwsA(isA<AriException>().having((e) => e.status, 's', 400)),
      );
      expect((await get('events', key: _eventsKey)).$1, 426);

      await server.close();
      server = newServer(maxClients: 1);
      await server.start(address: InternetAddress.loopbackIPv4, port: 0);
      final first = client(_eventsKey).events().listen((_) {});
      await _until(() => server.clientCount == 1);
      final (status, problem) = await _upgrade(url('events'), _eventsKey);
      expect(status, 503);
      expect(problem['detail'], 'too many event clients');
      await first.cancel();
    });

    test('the client reconnects and loses nothing across a PBX outage',
        () async {
      final port = server.port;
      final got = <int>[];
      final sub = AriClient(
        Uri.parse('http://127.0.0.1:$port/ari'),
        apiKey: _eventsKey,
      )
          .events(retry: const Duration(milliseconds: 50))
          .listen((e) => got.add(e.sequence));
      await _until(() => server.clientCount == 1);
      log
        ..add(_ended('a'))
        ..add(_ended('b'));
      await _until(() => got.length == 2);

      await server.close();
      log
        ..add(_ended('c'))
        ..add(_ended('d'));
      server = newServer();
      await server.start(address: InternetAddress.loopbackIPv4, port: port);
      await _until(() => got.length == 4);
      log.add(_ended('e'));
      await _until(() => got.length == 5);

      expect(got, [1, 2, 3, 4, 5]);
      await sub.cancel();
    });
  });
}

/// A WebSocket upgrade request; the refusal's status and problem.
Future<(int, Map<String, Object?>)> _upgrade(Uri url, String key) async {
  final http = HttpClient();
  try {
    final req = await http.getUrl(url);
    req.headers
      ..set(HttpHeaders.authorizationHeader, 'Bearer $key')
      ..set(HttpHeaders.connectionHeader, 'Upgrade')
      ..set(HttpHeaders.upgradeHeader, 'websocket')
      ..set('Sec-WebSocket-Key', base64.encode(List.filled(16, 1)))
      ..set('Sec-WebSocket-Version', '13');
    final res = await req.close();
    final body = await utf8.decodeStream(res);
    return (res.statusCode, jsonDecode(body) as Map<String, Object?>);
  } finally {
    http.close(force: true);
  }
}

Future<void> _until(bool Function() done) async {
  final deadline = DateTime.now().add(const Duration(seconds: 10));
  while (!done()) {
    if (DateTime.now().isAfter(deadline)) fail('timed out');
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}
