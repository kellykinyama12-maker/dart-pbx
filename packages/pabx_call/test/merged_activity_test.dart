import 'dart:io';

import 'package:pabx_call/pabx_call.dart';
import 'package:pabx_core/pabx_core.dart';
import 'package:sip_b2bua/sip_b2bua.dart';
import 'package:sip_core/sip_core.dart';
import 'package:sip_transport/sip_transport.dart';
import 'package:test/test.dart';

ExtensionNumber _n(String v) => ExtensionNumber(v);

NameAddr _id(String user) => NameAddr.parse('<sip:$user@pbx.test>');

CallSnapshot _ringing(String from, List<String> at) =>
    CallSnapshot(caller: _n(from), ringingAt: [for (final a in at) _n(a)]);

CallSnapshot _answered(String from, String by, {String? parkedIn}) =>
    CallSnapshot(
      caller: _n(from),
      answered: true,
      answeredBy: _n(by),
      callerIdentity: _id(from),
      calleeIdentity: _id(by),
      parkedIn: parkedIn,
      parkedIdentity: parkedIn == null ? null : _id(from),
    );

void main() {
  group('ExtensionActivity change tracking', () {
    test('collects changed calls with their state; ended is null', () {
      final a = ExtensionActivity(trackChanges: true);
      final route = B2buaRoute(
        destination: Endpoint(
          address: InternetAddress.loopbackIPv4,
          port: 5060,
          protocol: TransportProtocol.udp,
        ),
        requestUri: SipUri.parse('sip:bob@127.0.0.1'),
        to: _id('101'),
      );
      a.routed('c1', caller: _n('100'), targets: {route: _n('101')});
      final routed = a.takeChanges().single;
      expect(routed.$1, 'c1');
      expect(routed.$2!.ringingAt, [_n('101')]);
      expect(a.takeChanges(), isEmpty);

      a.answered('c1', route);
      expect(a.takeChanges().single.$2!.answeredBy, _n('101'));
      a.ended('c1');
      expect(a.takeChanges(), [('c1', null)]);
    });

    test('off by default; busy elsewhere counts as in a call', () {
      final a = ExtensionActivity();
      a.routed('c1', caller: _n('100'));
      expect(a.takeChanges(), isEmpty);
      expect(a.isInCall(_n('102')), isFalse);
      a.setBusyElsewhere(_n('102'), busy: true);
      expect(a.isInCall(_n('102')), isTrue);
      a.setBusyElsewhere(_n('102'), busy: false);
      expect(a.isInCall(_n('102')), isFalse);
    });
  });

  group('MergedActivity', () {
    test('busy goes to the other workers only, once per change', () {
      final m = MergedActivity(3);
      expect(m.apply(0, 'c1', _ringing('100', ['101'])), isEmpty);

      final answered = m.apply(0, 'c1', _answered('100', '101'));
      expect(
          answered,
          unorderedEquals([
            (worker: 1, number: _n('100'), busy: true),
            (worker: 2, number: _n('100'), busy: true),
            (worker: 1, number: _n('101'), busy: true),
            (worker: 2, number: _n('101'), busy: true),
          ]));
      expect(m.isInCall(_n('101')), isTrue);

      // A second call of 101 on worker 1: worker 0 now sees it elsewhere.
      expect(
          m.apply(1, 'c2', _answered('102', '101')),
          unorderedEquals([
            (worker: 0, number: _n('101'), busy: true),
            (worker: 0, number: _n('102'), busy: true),
            (worker: 2, number: _n('102'), busy: true),
          ]));

      // 101 is still in c2 on worker 1: only worker 1 stops seeing it
      // elsewhere.
      expect(
          m.apply(0, 'c1', null),
          unorderedEquals([
            (worker: 1, number: _n('100'), busy: false),
            (worker: 2, number: _n('100'), busy: false),
            (worker: 1, number: _n('101'), busy: false),
          ]));
      expect(m.isInCall(_n('100')), isFalse);
      expect(m.isInCall(_n('101')), isTrue);
    });

    test('affinity: an extension\'s latest call', () {
      final m = MergedActivity(2);
      expect(m.workerOf(_n('101')), isNull);
      m.apply(1, 'c1', _answered('100', '101'));
      m.apply(0, 'c2', _ringing('101', ['102']));
      expect(m.workerOf(_n('101')), 0);
      m.apply(0, 'c2', null);
      expect(m.workerOf(_n('101')), 1);
      expect(m.workerOf(_n('102')), isNull, reason: 'only rung');
    });

    test('pickup finds the oldest ringing call and its worker', () {
      final m = MergedActivity(2);
      m.apply(1, 'old', _ringing('100', ['101']));
      m.apply(0, 'new', _ringing('102', ['101']));
      bool at(ExtensionNumber n) => n == _n('101');
      expect(m.ringingCall(at), (callId: 'old', worker: 1));
      expect(m.ringingCall(at, notFrom: _n('100')), (callId: 'new', worker: 0));
      m.apply(1, 'old', _answered('100', '101'));
      expect(m.ringingCall(at), (callId: 'new', worker: 0));
    });

    test('park slots, lamps and a dead worker', () async {
      final m = MergedActivity(2);
      var changes = 0;
      m.changes.listen((_) => changes++);
      m.apply(1, 'c1', _answered('100', '101', parkedIn: '701'));
      expect(m.parkedAt('701'), 'c1');
      expect(m.workerOfParked('701'), 1);
      expect('${m.parkedIdentity('c1')}', '${_id('100')}');
      expect(m.dialogsOf(_n('100')).single.answered, isTrue);
      await Future<void>.delayed(Duration.zero);
      expect(changes, 1);

      expect(
          m.dropWorker(1),
          unorderedEquals([
            (worker: 0, number: _n('100'), busy: false),
            (worker: 0, number: _n('101'), busy: false),
          ]));
      expect(m.parkedAt('701'), isNull);
      expect(m.dialogsOf(_n('100')), isEmpty);
      expect(m.callCount, 0);
      await m.close();
    });
  });
}
