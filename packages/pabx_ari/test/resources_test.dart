import 'package:pabx_ari/pabx_ari.dart';
import 'package:pabx_call/pabx_call.dart';
import 'package:pabx_core/pabx_core.dart';
import 'package:test/test.dart';

import 'fake_pbx.dart';

void main() {
  group('AriCalls', () {
    test('a call: caller ringing, answered into a bridge, ended', () {
      final calls = AriCalls();
      final [started, answered] = answeredTrunkCall('c1');

      calls.onEvent(started);
      final ringing = calls.channels().single;
      expect(ringing['id'], 'ch1a');
      expect(ringing['state'], 'Ring');
      expect(ringing['role'], 'caller');
      expect(ringing['endpoint'], 'extension/100');
      expect(ringing['caller'], {'number': '100'});
      expect(ringing['connected'], {'number': '0977123456'});
      expect(ringing.containsKey('bridge_id'), isFalse);
      expect(calls.bridges(), isEmpty);

      calls.onEvent(answered);
      final [caller, callee] = calls.channels();
      expect(caller['state'], 'Up');
      expect(callee['id'], 'ch1b');
      expect(callee['endpoint'], 'trunk/carrier');
      expect(callee['bridge_id'], 'br1');
      expect(calls.bridge('br1'), {
        'id': 'br1',
        'technology': 'b2bua',
        'bridge_type': 'mixing',
        'bridge_class': 'call',
        'call_id': 'c1',
        'channels': ['ch1a', 'ch1b'],
        'creationtime': '2026-12-10T12:00:03.000Z',
      });
      expect(calls.channelIdsAt('trunk/carrier'), ['ch1b']);
      expect(calls.channels(callId: 'other'), isEmpty);

      calls.onEvent(
          CallEnded(at, callId: 'c1', disposition: CallDisposition.answered));
      expect(calls.channels(), isEmpty);
      expect(calls.channel('ch1a'), isNull);
    });

    test('park: a holding bridge with the waiting party; retrieve', () {
      final calls = AriCalls();
      calls
        ..onEvent(CallStarted(at,
            callId: 'c1', from: 'sip:+260977000001@carrier', to: '+2602110100'))
        ..onEvent(CallAnswered(at, callId: 'c1', answeredBy: n('100')))
        ..onEvent(CallParked(at,
            callId: 'c1',
            slot: '701',
            callerParked: false,
            parkedBy: n('100')));
      final waiting = calls.channels().single;
      expect(waiting['role'], 'caller');
      expect(waiting['caller'], {'number': '+260977000001'});
      expect(waiting.containsKey('endpoint'), isFalse, reason: 'outside');
      final bridge = calls.bridges().single;
      expect(bridge['bridge_type'], 'holding');
      expect(bridge['bridge_class'], 'park');
      expect(bridge['name'], '701');

      calls.onEvent(CallTransferred(at,
          callId: 'c1', callerReplaced: false, connectedTo: n('101')));
      expect(calls.bridges().single['bridge_type'], 'mixing');
      expect(calls.channels().last['endpoint'], 'extension/101');
    });
  });

  test('AriCdrLog: newest first, by time and number, bounded', () {
    final log = AriCdrLog(capacity: 3);
    for (var i = 1; i <= 4; i++) {
      log.add(cdr('c$i',
          caller: i.isEven ? '100' : null,
          ended: at.add(Duration(minutes: i))));
    }
    expect(log.length, 3);
    expect(log.query().map((r) => r.callId), ['c4', 'c3', 'c2']);
    expect(log.query(number: '100').map((r) => r.callId), ['c4', 'c2']);
    expect(
      log
          .query(
            since: at.add(const Duration(minutes: 3)),
            until: at.add(const Duration(minutes: 3)),
          )
          .map((r) => r.callId),
      ['c3'],
    );
    expect(log.query(limit: 1).single.callId, 'c4');
  });

  group('AriResources', () {
    late FakePbx pbx;
    late AriResources res;

    setUp(() {
      pbx = FakePbx();
      res = AriResources(pbx, AriCalls());
    });

    test('extension endpoints: state from devices, no secrets', () async {
      final eps = await res.endpoints(technology: 'extension');
      expect([
        for (final e in eps) (e['resource'], e['state'])
      ], [
        ('100', 'online'),
        ('101', 'offline'),
        ('102', 'disabled'),
      ]);
      final bob = eps[1];
      expect(
          bob['forward'], {'no_answer': '102', 'no_answer_after_seconds': 20});
      expect(bob['call_waiting'], isFalse);
      expect('$eps', isNot(contains('aaaa')), reason: 'HA1 never shown');
      expect((eps.first['devices']! as List).single, {
        'contact': 'sip:alice@198.51.100.7:5060',
        'expires': '2026-12-10T12:01:00.000Z',
        'transport': 'udp',
        'address': '198.51.100.7',
        'port': 5060,
      });
      expect(await res.endpoint('extension', '999'), isNull);
    });

    test('trunk endpoints: hosts and their states', () async {
      final trunk = (await res.endpoint('trunk', 'carrier'))!;
      expect(trunk['state'], 'online');
      expect(trunk['hosts'], [
        {'host': '192.0.2.1', 'state': 'up'},
        {'host': '192.0.2.2', 'state': 'down', 'reason': 'timeout'},
      ]);
    });

    test('device states from devices, calls and park slots', () async {
      Future<String?> state(String name) async =>
          (await res.deviceState(name))?['state'] as String?;
      expect(await state('extension:100'), 'NOT_INUSE');
      expect(await state('extension:101'), 'UNAVAILABLE', reason: 'no device');
      expect(await state('extension:102'), 'UNAVAILABLE', reason: 'disabled');

      const ringing =
          ExtensionDialog(callId: 'c1', outgoing: false, answered: false);
      const talking =
          ExtensionDialog(callId: 'c2', outgoing: false, answered: true);
      pbx.view.dialogs[n('100')] = [ringing];
      expect(await state('extension:100'), 'RINGING');
      pbx.view.dialogs[n('100')] = [talking, ringing];
      expect(await state('extension:100'), 'RINGINUSE');
      pbx.view.dialogs[n('100')] = [talking];
      expect(await state('extension:100'), 'INUSE');

      pbx.view.parked['701'] = 'c3';
      expect(await state('park:701'), 'INUSE');
      expect(await state('park:702'), 'NOT_INUSE');
      expect(await state('park:799'), isNull);
      expect(await state('nonsense'), isNull);
      expect((await res.deviceStates()).map((s) => s['name']), [
        'extension:100',
        'extension:101',
        'extension:102',
        'park:701',
        'park:702',
      ]);
    });
  });
}
