import 'dart:convert';
import 'dart:io';

import 'package:pabx_ari/pabx_ari.dart';
import 'package:pabx_ari_client/pabx_ari_client.dart';
import 'package:pabx_core/pabx_core.dart';
import 'package:test/test.dart';

import 'fake_pbx.dart';
import 'openapi.dart';

const _calls = 'calls-key-0123456789';
const _read = 'read-key-0123456789';

/// Call control (stage A2) over HTTP, against docs/api/openapi.yaml.
void main() {
  final api = OpenApi();
  late AriServer server;
  late FakePbx pbx;
  late AriCalls calls;
  late List<String> log;

  setUp(() async {
    pbx = FakePbx();
    calls = AriCalls();
    log = [];
    // Each origination's CallStarted reaches AriCalls at once.
    pbx.onOriginate = (id) => calls.onEvent(
          CallStarted(at,
              callId: id,
              from: 'sip:100@pbx.test',
              to: pbx.originated.last.$2,
              callerExtension: pbx.originated.last.$1),
        );
    server = AriServer(
      keys: AriKeyring([
        AriKey(
            name: 'crm', sha256: hashAriKey(_calls), roles: {AriRoles.calls}),
        AriKey(name: 'wall', sha256: hashAriKey(_read), roles: {AriRoles.read}),
      ]),
      events: AriEventLog(),
      system: () => {},
      metrics: (_) {},
      resources: AriResources(pbx, calls),
      onLog: (level, m) => log.add(m),
    );
    await server.start(address: InternetAddress.loopbackIPv4, port: 0);
  });

  tearDown(() => server.close());

  Future<(int, Object?, HttpHeaders)> send(
    String method,
    String path, {
    Object? json,
    String key = _calls,
    String? raw,
  }) async {
    final http = HttpClient();
    try {
      final req = await http.openUrl(
        method,
        Uri.parse('http://127.0.0.1:${server.port}/ari/$path'),
      );
      req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $key');
      if (json != null || raw != null) {
        req.headers.contentType = ContentType.json;
        req.write(raw ?? jsonEncode(json));
      }
      final res = await req.close();
      final text = await utf8.decodeStream(res);
      return (
        res.statusCode,
        text.isEmpty ? null : jsonDecode(text),
        res.headers,
      );
    } finally {
      http.close();
    }
  }

  test('originate returns the caller channel, as documented', () async {
    final (status, body, _) = await send(
      'POST',
      'channels',
      json: {'endpoint': 'extension/100', 'extension': '0977123456'},
    );
    expect(status, 201);
    expect(
      api.validate(body, api.responseSchema('/channels', 'post', '201'), 'r'),
      isEmpty,
    );
    final ch = body! as Map<String, Object?>;
    expect(ch['call_id'], 'orig-1');
    expect(ch['endpoint'], 'extension/100');
    expect(ch['state'], 'Ring');
    expect(pbx.originated.single, (n('100'), '0977123456'));
    expect(
        log.single,
        'ari: key "crm" from 127.0.0.1: '
        'originate extension/100 to 0977123456: orig-1');

    // Query parameters work too (as in Asterisk).
    final (s2, _, _) =
        await send('POST', 'channels?endpoint=extension/100&extension=102');
    expect(s2, 201);
  });

  test('a channel not listed yet: 202 with the Call-ID', () async {
    pbx.onOriginate = null;
    final (status, body, _) = await send(
      'POST',
      'channels',
      json: {'endpoint': 'extension/100', 'extension': '102'},
    );
    expect(status, 202);
    expect((body! as Map)['call_id'], 'orig-1');
    expect(
      api.validate(body, api.responseSchema('/channels', 'post', '202'), 'r'),
      isEmpty,
    );
  });

  test('refusals map to documented problems', () async {
    for (final (json, status) in [
      ({'endpoint': 'extension/999', 'extension': '102'}, 404),
      ({'endpoint': 'extension/101', 'extension': '102'}, 409),
      ({'endpoint': 'extension/100', 'extension': '555'}, 404),
      ({'endpoint': 'trunk/carrier', 'extension': '102'}, 400),
      ({'endpoint': 'extension/100', 'extension': 'sip:x@y'}, 400),
      ({'endpoint': 'extension/100'}, 400),
    ]) {
      final (s, body, _) = await send('POST', 'channels', json: json);
      expect(s, status, reason: '$json');
      expect(api.documents('/channels', 'post', s), isTrue, reason: '$s');
      expect((body! as Map)['status'], status);
    }
    expect((await send('POST', 'channels', raw: '[1]')).$1, 400);
    expect((await send('POST', 'channels', raw: '{')).$1, 400);
    expect(pbx.originated, isEmpty);
    expect(log.where((l) => l.contains('refused')), hasLength(3));
  });

  test('hang up by channel ID', () async {
    await send(
      'POST',
      'channels',
      json: {'endpoint': 'extension/100', 'extension': '102'},
    );
    final (status, body, _) = await send('DELETE', 'channels/ch1a');
    expect(status, 204);
    expect(body, isNull);
    expect(pbx.hungUp, ['orig-1']);
    expect(log.last, 'ari: key "crm" from 127.0.0.1: hang up ch1a (orig-1)');
    expect((await send('DELETE', 'channels/ch9a')).$1, 404);
  });

  test('writes need the calls role; wrong methods get 405 with Allow',
      () async {
    final (s, _, _) = await send(
      'POST',
      'channels',
      key: _read,
      json: {'endpoint': 'extension/100', 'extension': '102'},
    );
    expect(s, 403);
    expect((await send('DELETE', 'channels/ch1a', key: _read)).$1, 403);
    expect(pbx.originated, isEmpty);

    final (put, _, headers) = await send('PUT', 'channels');
    expect(put, 405);
    expect(headers.value(HttpHeaders.allowHeader), 'GET, POST');
    final (del, _, h2) = await send('DELETE', 'bridges');
    expect(del, 405);
    expect(h2.value(HttpHeaders.allowHeader), 'GET');
    expect((await send('POST', 'nothing')).$1, 404);
  });

  test('the typed client', () async {
    final client = AriClient(
      Uri.parse('http://127.0.0.1:${server.port}/ari'),
      apiKey: _calls,
    );
    addTearDown(client.close);
    expect(await client.originate(from: '100', dial: '102'), 'orig-1');
    await client.hangup('ch1a');
    expect(pbx.hungUp, ['orig-1']);
    await expectLater(
      client.originate(from: '101', dial: '102'),
      throwsA(isA<AriException>().having((e) => e.status, 'status', 409)),
    );
  });
}
