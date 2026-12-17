import 'dart:convert';
import 'dart:io';

import 'package:pabx_ari/pabx_ari.dart';
import 'package:pabx_ari_client/pabx_ari_client.dart';
import 'package:pabx_call/pabx_call.dart';
import 'package:pabx_cdr/pabx_cdr.dart';
import 'package:pabx_core/pabx_core.dart';
import 'package:test/test.dart';

import 'fake_pbx.dart';
import 'openapi.dart';

const _key = 'read-key-0123456789';
const _zescoKey = 'zesco-key-0123456789';

/// The read-only resources (stage A1) over HTTP: every response checked
/// against docs/api/openapi.yaml, and through the typed client.
void main() {
  final api = OpenApi();
  late AriServer server;
  late FakePbx pbx;
  late AriCalls calls;
  late AriCdrLog cdrs;
  late AriClient client;

  setUp(() async {
    pbx = FakePbx();
    calls = AriCalls();
    cdrs = AriCdrLog();
    // An answered trunk call, a parked call and two records.
    answeredTrunkCall('c1').forEach(calls.onEvent);
    calls
      ..onEvent(CallStarted(at,
          callId: 'c2',
          from: 'sip:+260977000001@carrier',
          to: '+2602110100',
          fromTrunk: TrunkId('carrier')))
      ..onEvent(CallAnswered(at, callId: 'c2', answeredBy: n('100')))
      ..onEvent(CallParked(at,
          callId: 'c2', slot: '701', callerParked: true, parkedBy: n('100')));
    pbx.view.parked['701'] = 'c2';
    cdrs
      ..add(cdr('old', caller: '100'))
      ..add(cdr('new', ended: at.add(const Duration(minutes: 5))));
    server = AriServer(
      keys: AriKeyring([
        AriKey(name: 't', sha256: hashAriKey(_key), roles: {AriRoles.read}),
        AriKey(
          name: 'z',
          sha256: hashAriKey(_zescoKey),
          roles: {AriRoles.read, AriRoles.calls},
          tenant: TenantId('zesco'),
        ),
      ]),
      events: AriEventLog(),
      system: () => {},
      metrics: (_) {},
      resources: AriResources(pbx, calls),
      cdrs: cdrs,
    );
    await server.start(address: InternetAddress.loopbackIPv4, port: 0);
    client = AriClient(
      Uri.parse('http://127.0.0.1:${server.port}/ari'),
      apiKey: _key,
    );
  });

  tearDown(() async {
    client.close();
    await server.close();
  });

  Future<(int, Object?)> get(
    String path, {
    String key = _key,
    String method = 'GET',
  }) async {
    final http = HttpClient();
    try {
      final req = await http.openUrl(
        method,
        Uri.parse('http://127.0.0.1:${server.port}/ari/$path'),
      );
      req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $key');
      final res = await req.close();
      return (res.statusCode, jsonDecode(await utf8.decodeStream(res)));
    } finally {
      http.close();
    }
  }

  test('every resource matches its documented schema', () async {
    final problems = <String>[];
    for (final (path, specPath) in [
      ('endpoints', '/endpoints'),
      ('endpoints/extension', '/endpoints/{technology}'),
      ('endpoints/trunk/carrier', '/endpoints/{technology}/{resource}'),
      ('endpoints/extension/100', '/endpoints/{technology}/{resource}'),
      ('deviceStates', '/deviceStates'),
      ('deviceStates/park%3A701', '/deviceStates/{name}'),
      ('channels', '/channels'),
      ('channels/ch1b', '/channels/{channelId}'),
      ('bridges', '/bridges'),
      ('bridges/br2', '/bridges/{bridgeId}'),
      ('cdrs', '/cdrs'),
    ]) {
      final (status, body) = await get(path);
      expect(status, 200, reason: path);
      problems.addAll(api.validate(body, api.okSchema(specPath), path));
    }
    expect(problems, isEmpty);
  });

  test("a tenant's key: its channels and records only, each documented",
      () async {
    // A call and a record of tenant zesco.
    final zesco = TenantId('zesco');
    calls.onEvent(CallStarted(at,
        tenant: zesco,
        callId: 'z1',
        from: 'sip:+260977000009@carrier',
        to: '+260211000500',
        fromTrunk: TrunkId('carrier'),
        toTrunk: TrunkId('teams')));
    cdrs.add(CdrRecord(
      tenant: zesco,
      callId: 'z1-old',
      startedAt: at,
      endedAt: at,
      from: 'sip:+260977000009@carrier',
      dialled: '+260211000500',
      disposition: CallDisposition.answered,
    ));
    final problems = <String>[];
    final (status, channels) = await get('channels', key: _zescoKey);
    expect(status, 200);
    expect([for (final c in channels! as List) (c as Map)['call_id']], ['z1']);
    expect(((channels as List).single as Map)['tenant'], 'zesco');
    problems.addAll(api.validate(channels, api.okSchema('/channels'), 'ch'));
    final (_, records) = await get('cdrs', key: _zescoKey);
    expect(
        [for (final r in records! as List) (r as Map)['callId']], ['z1-old']);
    problems.addAll(api.validate(records, api.okSchema('/cdrs'), 'cdrs'));
    expect(problems, isEmpty);

    // Others' channels don't exist for it; platform resources are refused.
    expect((await get('channels/ch1a', key: _zescoKey)).$1, 404);
    expect(
        (await get('channels/ch1a', key: _zescoKey, method: 'DELETE')).$1, 404);
    for (final path in ['endpoints', 'deviceStates', 'metrics']) {
      expect((await get(path, key: _zescoKey)).$1, 403, reason: path);
    }
    expect((await get('channels', key: _zescoKey, method: 'POST')).$1, 403,
        reason: 'originate is the platform\'s');
    // The platform key sees the tenant's call, marked.
    final (_, every) = await get('channels');
    expect([for (final c in every! as List) (c as Map)['tenant']],
        contains('zesco'));
  });

  test('the typed client', () async {
    final eps = await client.endpoints();
    expect(eps.map((e) => '$e'), [
      'extension/100 (online)',
      'extension/101 (offline)',
      'extension/102 (disabled)',
      'trunk/carrier (online)',
    ]);
    expect(eps.first.devices.single['transport'], 'udp');
    // alice's side of c2 left when she parked it.
    expect(eps.first.channelIds, ['ch1a']);
    expect(
      (await client.endpoint('trunk', 'carrier')).channelIds,
      ['ch1b', 'ch2a'],
    );

    final channels = await client.channels();
    expect(channels.map((c) => c.id), ['ch1a', 'ch1b', 'ch2a']);
    expect(channels.first.callId, 'c1');
    expect(channels.first.endpoint, 'extension/100');
    expect(channels.first.dialled, '0977123456');
    expect((await client.channels(callId: 'c2')).single.callerNumber,
        '+260977000001');
    expect((await client.channel('ch1b')).bridgeId, 'br1');

    final parked = await client.bridge('br2');
    expect(parked.bridgeType, 'holding');
    expect(parked.name, '701');
    expect(parked.channelIds, ['ch2a']);
    expect((await client.bridges()).map((b) => b.id), ['br1', 'br2']);

    expect((await client.deviceState('park:701')).state, 'INUSE');
    expect((await client.deviceStates()).length, 5);

    expect((await client.cdrs()).map((r) => r['callId']), ['new', 'old']);
    expect((await client.cdrs(number: '100')).single['callId'], 'old');
    expect(
      (await client.cdrs(since: at.add(const Duration(minutes: 1))))
          .single['callId'],
      'new',
    );
  });

  test('the wallboard, from the client alone', () async {
    pbx.view.dialogs[n('100')] = [
      const ExtensionDialog(callId: 'c1', outgoing: true, answered: true),
    ];
    final board = await renderWallboard(
      client,
      now: at.add(const Duration(minutes: 2, seconds: 5)),
    );
    final lines = board.split('\n').map((l) => l.trimRight()).toList();
    expect(
        lines,
        containsAllInOrder([
          'EXTENSIONS',
          '  100    Alice          busy         udp 198.51.100.7',
          '  101    Bob            unavailable  offline',
          '  102    Carol          unavailable  disabled',
          'TRUNKS',
          '  carrier      online   192.0.2.1 up, 192.0.2.2 down (timeout)',
          'CALLS (2)',
        ]));
    expect(
      lines.where((l) => l.contains('->')).map((l) => l.trim()),
      [
        startsWith('100 -> 0977123456'),
        // alice parked it: the caller waits on the number it dialled.
        startsWith('+260977000001 -> +2602110100'),
      ],
    );
    expect(board, contains('talking, 2:02'));
    expect(board, contains('parked in 701, 2:05'));
  });

  test('missing things are 404 problems; bad queries 400', () async {
    for (final path in [
      'endpoints/phone',
      'endpoints/extension/999',
      'deviceStates/extension%3A999',
      'channels/ch9a',
      'bridges/br9',
      'nothing/here',
    ]) {
      final (status, body) = await get(path);
      expect(status, 404, reason: path);
      expect((body! as Map)['title'], 'Not Found');
    }
    for (final q in ['since=yesterday', 'limit=0', 'limit=5000']) {
      expect((await get('cdrs?$q')).$1, 400, reason: q);
    }
    await expectLater(
      client.channel('nope'),
      throwsA(isA<AriException>().having((e) => e.status, 'status', 404)),
    );
  });
}
