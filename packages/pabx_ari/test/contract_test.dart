import 'dart:convert';

import 'package:pabx_ari/pabx_ari.dart';
import 'package:pabx_call/pabx_call.dart';
import 'package:pabx_cdr/pabx_cdr.dart';
import 'package:pabx_core/pabx_core.dart';
import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

import 'openapi.dart';

/// Events as documented (docs/api/openapi.yaml) against what the server
/// sends. Fails when either changes without the other. Resources are
/// checked the same way in read_api_test.dart.
void main() {
  final api = OpenApi();

  test('paths and methods', () {
    for (final p in [
      '/health',
      '/system',
      '/metrics',
      '/events',
      '/endpoints',
      '/endpoints/{technology}',
      '/endpoints/{technology}/{resource}',
      '/deviceStates',
      '/deviceStates/{name}',
      '/channels',
      '/channels/{channelId}',
      '/bridges',
      '/bridges/{bridgeId}',
      '/cdrs',
    ]) {
      expect(api.paths.containsKey(p), isTrue, reason: p);
      expect((api.paths[p] as YamlMap).containsKey('get'), isTrue, reason: p);
    }
  });

  test('every event the server can send matches its schema', () {
    final at = DateTime.utc(2026, 12, 10);
    final ext = ExtensionNumber('100');
    final samples = [
      AriEvent.of(DeviceRegistered(at,
          extension: ext, contact: 'sip:a@b', expires: Duration.zero)),
      AriEvent.of(DeviceUnregistered(at, extension: ext, contact: 'sip:a@b')),
      AriEvent.of(CallStarted(at,
          callId: 'c',
          from: 'sip:a@b',
          to: '101',
          callerExtension: ext,
          fromTrunk: TrunkId('t'),
          toTrunk: TrunkId('u'))),
      AriEvent.of(CallAnswered(at, callId: 'c', answeredBy: ext)),
      AriEvent.of(CallTransferred(at,
          callId: 'c',
          callerReplaced: true,
          connectedTo: ext,
          joinedCallId: 'd')),
      AriEvent.of(CallParked(at,
          callId: 'c', slot: '701', callerParked: false, parkedBy: ext)),
      AriEvent.of(CallEnded(at,
          callId: 'c', disposition: CallDisposition.busy, sipStatus: 486)),
      AriEvent.of(DtmfReceived(at,
          callId: 'c',
          fromCaller: true,
          digit: '#',
          duration: const Duration(milliseconds: 120))),
      AriEvent.cdr(CdrRecord(
        callId: 'c',
        startedAt: at,
        answeredAt: at,
        endedAt: at,
        from: 'sip:a@b',
        dialled: '101',
        callerExtension: ext,
        answeredBy: ext,
        pickedUp: true,
        sipStatus: 200,
        disposition: CallDisposition.answered,
        transfers: [
          CdrTransfer(at: at, callerReplaced: false, connectedTo: ext),
        ],
      )),
      AriEvent.trunk(
        TrunkHostChange(TrunkId('t'), 'h', up: false, reason: 'timeout'),
        at: at,
      ),
      AriEvent.guard(
          kind: 'scan', address: '192.0.2.7', port: 5060, detail: 'x', at: at),
      AriEvent.endpoint(
        Extension(
          number: ext,
          sipUser: SipUser('alice'),
          ha1: 'a' * 32,
          dnd: true,
        ),
        forward: {'busy': '101'},
        at: at,
      ),
      AriEvent.deviceState('custom:night', 'INUSE', at: at),
    ];
    final log = AriEventLog(capacity: 1, server: 'b');
    final documented = {
      for (final r in (api.schema('Event')['oneOf'] as YamlList))
        ((r as YamlMap)[r'$ref'] as String).split('/').last,
    };
    final problems = <String>[];
    final sent = <String>{};
    for (final e in samples) {
      log.add(e);
      sent.add(e.type);
      problems.addAll(api.validate(
        e.toJson(log.lastSequence, log.server),
        api.schema('Event'),
        e.type,
      ));
    }
    // EventsLost, as replay makes it.
    log
      ..add(samples.first)
      ..add(samples.first);
    final lost = jsonDecode(log.replay(since: 1, from: 'b').first.json);
    sent.add('EventsLost');
    problems.addAll(api.validate(lost, api.schema('Event'), 'EventsLost'));
    expect(problems, isEmpty);
    expect(sent, documented, reason: 'every documented event is produced');
  });

  test('a DTMF digit names the channel of the party that pressed it', () {
    final at = DateTime.utc(2026, 12, 14);
    final calls = AriCalls()
      ..onEvent(CallStarted(at,
          callId: 'c1',
          from: 'sip:100@pbx',
          to: '101',
          callerExtension: ExtensionNumber('100')))
      ..onEvent(
          CallAnswered(at, callId: 'c1', answeredBy: ExtensionNumber('101')));
    AriEvent dtmf({required bool caller}) => AriEvent.of(
        DtmfReceived(at,
            callId: 'c1',
            fromCaller: caller,
            digit: '7',
            duration: const Duration(milliseconds: 80)),
        calls: calls);
    final byCaller = dtmf(caller: true);
    final byCallee = dtmf(caller: false);
    final channels = calls.channels(callId: 'c1');
    expect(byCaller.fields['channel'],
        channels.firstWhere((c) => c['role'] == 'caller')['id']);
    expect(byCallee.fields['channel'],
        channels.firstWhere((c) => c['role'] == 'callee')['id']);
    expect(byCaller.fields, containsPair('duration_ms', 80));
    expect(byCaller.type, 'ChannelDtmfReceived');
  });

  test('the validator catches drift', () {
    final ok = AriEvent.of(CallEnded(DateTime.utc(2026),
            callId: 'c', disposition: CallDisposition.busy))
        .toJson(1, 'b');
    expect(api.validate(ok, api.schema('Event'), 'e'), isEmpty);
    expect(api.validate({...ok, 'extra': 1}, api.schema('Event'), 'e'),
        ['e: "extra" is not documented']);
    expect(
        api.validate({...ok, 'disposition': 'gone'}, api.schema('Event'), 'e'),
        [contains('not in')]);
    expect(api.validate({...ok}..remove('call_id'), api.schema('Event'), 'e'),
        ['e: missing required "call_id"']);
    expect(api.validate({...ok, 'type': 'Nope'}, api.schema('Event'), 'e'),
        ['e: no schema for type "Nope"']);
  });
}
