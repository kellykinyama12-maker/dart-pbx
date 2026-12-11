import 'dart:convert';
import 'dart:io';

import 'package:pabx_ari/pabx_ari.dart';
import 'package:pabx_ari_client/pabx_ari_client.dart';
import 'package:pabx_call/pabx_call.dart';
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

  test('originate options: ring time and caller ID', () async {
    for (final (body, name, number) in [
      ({'caller_id': '"Sales Desk" <0211123456>'}, 'Sales Desk', '0211123456'),
      ({'caller_id': 'CRM <5000>'}, 'CRM', '5000'),
      ({'caller_id': '+260977000001'}, null, '+260977000001'),
    ]) {
      final (s, _, _) = await send('POST', 'channels', json: {
        'endpoint': 'extension/100',
        'extension': '102',
        'timeout': 15,
        ...body,
      });
      expect(s, 201, reason: '$body');
      final o = pbx.originateOptions.last;
      expect(o.ringTime, const Duration(seconds: 15));
      expect((o.callerName, o.callerNumber), (name, number));
    }
    // From the query too.
    await send(
        'POST', 'channels?endpoint=extension/100&extension=102&timeout=20');
    expect(pbx.originateOptions.last.ringTime, const Duration(seconds: 20));
    for (final bad in [
      {'timeout': 2},
      {'timeout': 'soon'},
      {'caller_id': '"Bob" <sip:bob@x>'},
      {'caller_id': 7},
    ]) {
      final (s, _, _) = await send('POST', 'channels', json: {
        'endpoint': 'extension/100',
        'extension': '102',
        ...bad,
      });
      expect(s, 400, reason: '$bad');
    }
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

  group('extension features', () {
    Future<(int, Map<String, Object?>)> patch(Object body,
        {String key = _calls, String ext = '101'}) async {
      final (s, b, _) =
          await send('PATCH', 'endpoints/extension/$ext', json: body, key: key);
      return (s, (b ?? const {}) as Map<String, Object?>);
    }

    test('DND, call waiting and forwarding, as documented', () async {
      final events = <String>[];
      server.events.live.listen((f) => events.add(f.json));
      final (s, ep) = await patch({
        'dnd': true,
        'forward': {'busy': '102', 'no_answer_after_seconds': 15},
      });
      expect(s, 200);
      expect(
        api.validate(
            ep,
            api.responseSchema(
                '/endpoints/{technology}/{resource}', 'patch', '200'),
            'r'),
        isEmpty,
      );
      expect(ep['dnd'], isTrue);
      // 101 had no_answer 102 (fake_pbx); kept, busy added.
      expect(ep['forward'], {
        'busy': '102',
        'no_answer': '102',
        'no_answer_after_seconds': 15,
      });
      expect(log.single, contains('set extension/101: dnd true'));
      final event = jsonDecode(events.single) as Map<String, Object?>;
      expect(event['type'], 'EndpointChanged');
      expect(event['category'], 'endpoints');
      expect(
        api.validate(event, api.schema('Event'), 'event'),
        isEmpty,
      );

      // null clears one forward; forward: null clears all. (The no-answer
      // time shows only with a no-answer target.)
      final (_, one) = await patch({
        'forward': {'no_answer': null},
      });
      expect(one['forward'], {'busy': '102'});
      final (_, cleared) =
          await patch({'forward': null, 'call_waiting': false});
      expect(cleared['forward'], isEmpty);
      expect(cleared['call_waiting'], isFalse);
      expect(cleared['dnd'], isTrue, reason: 'unchanged');
    });

    test('bad changes are 400; unknown extensions 404; role calls', () async {
      for (final body in [
        <String, Object?>{},
        {'dnd': 'yes'},
        {'volume': 3},
        {
          'forward': {'busy': 'sip:x@y'}
        },
        {
          'forward': {'sideways': '1'}
        },
        {
          'forward': {'no_answer_after_seconds': 0}
        },
        {'forward': 5},
      ]) {
        expect((await patch(body)).$1, 400, reason: '$body');
      }
      expect((await patch({'dnd': true}, ext: '999')).$1, 404);
      expect((await patch({'dnd': true}, key: _read)).$1, 403);
      final (s, _, h) =
          await send('PATCH', 'endpoints/trunk/carrier', json: {'dnd': true});
      expect(s, 405);
      expect(h.value(HttpHeaders.allowHeader), 'GET');
      final (_, _, h2) =
          await send('PUT', 'endpoints/extension/100', json: {'dnd': true});
      expect(h2.value(HttpHeaders.allowHeader), 'GET, PATCH');
    });

    test('the typed client', () async {
      final client = AriClient(
        Uri.parse('http://127.0.0.1:${server.port}/ari'),
        apiKey: _calls,
      );
      addTearDown(client.close);
      final ep = await client.setExtensionFeatures('100',
          dnd: true, forward: {'always': '0977123456'});
      expect(ep.dnd, isTrue);
      expect(ep.forward['always'], '0977123456');
      expect(
        (await client.setExtensionFeatures('100', clearForward: true))
            .forward
            .containsKey('always'),
        isFalse,
      );
    });
  });

  group('redirect and park', () {
    /// alice (100) talks to 0977123456 via the carrier: ch1a, ch1b.
    void answered() => answeredTrunkCall('c1').forEach(calls.onEvent);

    test('redirect keeps the channel\'s party, as documented', () async {
      answered();
      final (s, body, _) = await send('POST', 'channels/ch1b/redirect',
          json: {'extension': '102'});
      expect(s, 202);
      expect(
        api.validate(
            body,
            api.responseSchema('/channels/{channelId}/redirect', 'post', '202'),
            'r'),
        isEmpty,
      );
      // ch1b is the callee (the carrier side): it stays.
      expect(pbx.redirected.single, ('c1', false, '102'));
      expect(log.last, contains('redirect ch1b (c1) to 102'));
      expect(
        (await send('POST', 'channels/ch1a/redirect',
                json: {'endpoint': 'extension/101'}))
            .$1,
        202,
      );
      expect(pbx.redirected.last, ('c1', true, '101'));
    });

    test('park, as documented', () async {
      answered();
      final (s, body, _) =
          await send('POST', 'channels/ch1a/park', json: {'slot': '702'});
      expect(s, 200);
      expect(body, {'call_id': 'c1', 'slot': '702'});
      expect(
        api.validate(
            body,
            api.responseSchema('/channels/{channelId}/park', 'post', '200'),
            'r'),
        isEmpty,
      );
      expect(pbx.parked.single, ('c1', true, '702'));
      expect((await send('POST', 'channels/ch1b/park')).$2,
          {'call_id': 'c1', 'slot': '701'});
    });

    test('refusals', () async {
      expect(
          (await send('POST', 'channels/ch9a/redirect',
                  json: {'extension': '102'}))
              .$1,
          404);
      // A call still ringing is not answered.
      calls.onEvent(CallStarted(at,
          callId: 'r',
          from: 'sip:100@pbx.test',
          to: '101',
          callerExtension: n('100')));
      expect((await send('POST', 'channels/ch1a/park')).$1, 409);
      answered();
      for (final (path, json, status) in [
        ('channels/ch2b/redirect', <String, Object?>{}, 400),
        ('channels/ch2b/redirect', {'extension': 'sip:x@y'}, 400),
        ('channels/ch2b/redirect', {'endpoint': 'trunk/carrier'}, 400),
        ('channels/ch2b/redirect', {'extension': '555'}, 404),
        ('channels/ch2b/park', {'slot': 7}, 400),
        ('channels/ch2b/park', {'slot': '709'}, 404),
      ]) {
        final (s, body, _) = await send('POST', path, json: json);
        expect(s, status, reason: '$path $json');
        expect((body! as Map)['status'], status);
      }
      expect((await send('POST', 'channels/ch2b/park', key: _read)).$1, 403);
    });

    test('the typed client', () async {
      answered();
      final client = AriClient(
        Uri.parse('http://127.0.0.1:${server.port}/ari'),
        apiKey: _calls,
      );
      addTearDown(client.close);
      expect(await client.redirect('ch1a', dial: '102'), 'c1');
      expect(await client.park('ch1a'), '701');
    });
  });

  group('custom lamps', () {
    test('set, read, remove, as documented', () async {
      final events = <String>[];
      server.events.live.listen((f) => events.add(f.json));
      final (s, body, _) = await send('PUT', 'deviceStates/custom%3Anight',
          json: {'state': 'INUSE'});
      expect(s, 200);
      expect(body, {'name': 'custom:night', 'state': 'INUSE'});
      expect(
        api.validate(body,
            api.responseSchema('/deviceStates/{name}', 'put', '200'), 'r'),
        isEmpty,
      );
      expect(pbx.lamps['night'], LampState.inUse);
      expect(log.last, contains('set custom:night to INUSE'));

      final (_, all, _) = await send('GET', 'deviceStates', key: _read);
      expect(all, contains(equals({'name': 'custom:night', 'state': 'INUSE'})));
      expect((await send('GET', 'deviceStates/custom%3Anight', key: _read)).$2,
          {'name': 'custom:night', 'state': 'INUSE'});

      expect((await send('DELETE', 'deviceStates/custom%3Anight')).$1, 204);
      expect(pbx.lamps['night'], isNull);
      expect((await send('GET', 'deviceStates/custom%3Anight', key: _read)).$1,
          404);
      expect((await send('DELETE', 'deviceStates/custom%3Anight')).$1, 404);

      final sent = [for (final e in events) jsonDecode(e) as Map];
      expect(sent.map((e) => (e['type'], e['state'], e['removed'])), [
        ('DeviceStateChanged', 'INUSE', null),
        ('DeviceStateChanged', 'NOT_INUSE', true),
      ]);
      for (final e in sent) {
        expect(api.validate(e, api.schema('Event'), 'event'), isEmpty);
      }
    });

    test('refusals', () async {
      for (final (name, json, status) in [
        ('extension%3A100', {'state': 'INUSE'}, 400),
        ('custom%3A9lives', {'state': 'INUSE'}, 400),
        ('custom%3Anight', {'state': 'GLOWING'}, 400),
        ('custom%3Anight', <String, Object?>{}, 400),
      ]) {
        final (s, _, _) = await send('PUT', 'deviceStates/$name', json: json);
        expect(s, status, reason: '$name $json');
      }
      expect(
        (await send('PUT', 'deviceStates/custom%3Anight',
                json: {'state': 'INUSE'}, key: _read))
            .$1,
        403,
      );
      expect(pbx.lamps.all, isEmpty);
    });

    test('the typed client', () async {
      final client = AriClient(
        Uri.parse('http://127.0.0.1:${server.port}/ari'),
        apiKey: _calls,
      );
      addTearDown(client.close);
      expect((await client.setLamp('queue-full', 'RINGING')).state, 'RINGING');
      await client.removeLamp('queue-full');
      expect(pbx.lamps.all, isEmpty);
    });
  });
}
