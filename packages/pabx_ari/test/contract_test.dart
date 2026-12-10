import 'dart:convert';
import 'dart:io';

import 'package:pabx_ari/pabx_ari.dart';
import 'package:pabx_call/pabx_call.dart';
import 'package:pabx_cdr/pabx_cdr.dart';
import 'package:pabx_core/pabx_core.dart';
import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

/// The API as documented (docs/api/openapi.yaml) against what the server
/// sends. Fails when either changes without the other.
void main() {
  final spec = loadYaml(
    File('../../docs/api/openapi.yaml').readAsStringSync(),
  ) as YamlMap;
  final schemas = (spec['components'] as YamlMap)['schemas'] as YamlMap;

  YamlMap schema(String name) => schemas[name] as YamlMap;

  /// Problems with [value] against [s]: missing required fields, wrong
  /// JSON types, and fields the schema doesn't list.
  List<String> check(Map<String, Object?> value, YamlMap s, String where) {
    final props = (s['properties'] as YamlMap?) ?? YamlMap();
    final required =
        ((s['required'] as YamlList?) ?? YamlList()).cast<String>();
    return [
      for (final r in required)
        if (!value.containsKey(r)) '$where: missing required "$r"',
      for (final MapEntry(:key, :value) in value.entries)
        if (!props.containsKey(key))
          '$where: "$key" is not documented'
        else if (!_typeMatches((props[key] as YamlMap)['type'], value))
          '$where: "$key" is ${value.runtimeType}, documented as '
              '${(props[key] as YamlMap)['type']}',
    ];
  }

  test('paths and methods', () {
    final paths = spec['paths'] as YamlMap;
    for (final p in ['/health', '/system', '/metrics', '/events']) {
      expect(paths.containsKey(p), isTrue, reason: p);
      expect((paths[p] as YamlMap).containsKey('get'), isTrue, reason: p);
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
      AriEvent.cdr(CdrRecord(
        callId: 'c',
        startedAt: at,
        endedAt: at,
        from: 'sip:a@b',
        dialled: '101',
        disposition: CallDisposition.answered,
      )),
      AriEvent.trunk(
        TrunkHostChange(TrunkId('t'), 'h', up: false, reason: 'timeout'),
        at: at,
      ),
      AriEvent.guard(
          kind: 'scan', address: '192.0.2.7', port: 5060, detail: 'x', at: at),
    ];
    final log = AriEventLog(capacity: 1, server: 'b');
    final documented = {
      for (final r in (schema('Event')['oneOf'] as YamlList))
        ((r as YamlMap)[r'$ref'] as String).split('/').last,
    };
    final problems = <String>[];
    final sent = <String>{};
    for (final e in samples) {
      log.add(e);
      final json = e.toJson(log.lastSequence, log.server);
      sent.add(e.type);
      expect(documented, contains(e.type));
      final envelope = schema('Event');
      final envelopeFields = (envelope['properties'] as YamlMap).keys.toSet();
      problems
        ..addAll(check(
          {for (final k in envelopeFields) k as String: json[k]},
          envelope,
          '${e.type} envelope',
        ))
        ..addAll(check(
          {
            for (final MapEntry(:key, :value) in json.entries)
              if (!envelopeFields.contains(key)) key: value,
          },
          schema(e.type),
          e.type,
        ));
      final category = json['category'];
      expect(
        ((envelope['properties'] as YamlMap)['category'] as YamlMap)['enum'],
        contains(category),
      );
    }
    // EventsLost, as replay makes it.
    log
      ..add(samples.first)
      ..add(samples.first);
    final lost = jsonDecode(log.replay(since: 1, from: 'b').first.json)
        as Map<String, Object?>;
    expect(lost['type'], 'EventsLost');
    sent.add('EventsLost');
    problems.addAll(check(
      {
        for (final k in ['first_lost', 'last_lost']) k: lost[k]
      },
      schema('EventsLost'),
      'EventsLost',
    ));
    expect(problems, isEmpty);
    expect(sent, documented, reason: 'every documented event is produced');
  });
}

bool _typeMatches(Object? type, Object? value) => switch (type) {
      'string' => value is String,
      'integer' => value is int,
      'boolean' => value is bool,
      'object' => value is Map,
      'array' => value is List,
      _ => true,
    };
