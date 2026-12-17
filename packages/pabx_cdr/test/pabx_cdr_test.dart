import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:pabx_cdr/pabx_cdr.dart';
import 'package:pabx_core/pabx_core.dart';
import 'package:test/test.dart';

final _t0 = DateTime.utc(2026, 11, 26, 8);
DateTime _at(int seconds) => _t0.add(Duration(milliseconds: seconds * 1000));
ExtensionNumber _ext(String n) => ExtensionNumber(n);

CdrRecord _record({String callId = 'c1', String from = 'sip:100@pbx'}) =>
    CdrRecord(
      callId: callId,
      startedAt: _at(0),
      answeredAt: _at(3),
      endedAt: _at(63),
      from: from,
      dialled: '101',
      callerExtension: _ext('100'),
      answeredBy: _ext('101'),
      disposition: CallDisposition.answered,
    );

void main() {
  group('CdrRecorder', () {
    late EventBus bus;
    late CdrRecorder recorder;
    late List<CdrRecord> written;

    setUp(() {
      bus = EventBus();
      written = [];
      recorder = CdrRecorder(bus, sinks: [CallbackCdrSink(written.add)]);
    });

    tearDown(() async {
      await recorder.close();
      await bus.close();
    });

    test('records an answered call with its durations', () async {
      bus
        ..emit(CallStarted(_at(0),
            callId: 'c1',
            from: 'sip:100@pbx',
            to: '101',
            callerExtension: _ext('100')))
        ..emit(CallAnswered(_at(4), callId: 'c1', answeredBy: _ext('101')));
      expect(recorder.inProgress, 1);
      bus.emit(CallEnded(_at(64),
          callId: 'c1', disposition: CallDisposition.answered));
      await pumpEventQueue();

      final r = written.single;
      expect(r.ringDuration, const Duration(seconds: 4));
      expect(r.talkDuration, const Duration(seconds: 60));
      expect(r.answeredBy, _ext('101'));
      expect(r.finalParties, (caller: _ext('100'), callee: _ext('101')));
      expect(recorder.inProgress, 0);
    });

    test('an unanswered call has no talk time and keeps its status', () async {
      bus
        ..emit(CallStarted(_at(0),
            callId: 'c1',
            from: 'sip:+260977@carrier',
            to: '+260211000100',
            fromTrunk: TrunkId('carrier')))
        ..emit(CallEnded(_at(2),
            callId: 'c1', disposition: CallDisposition.busy, sipStatus: 486));
      await pumpEventQueue();

      final r = written.single;
      expect(r.answered, isFalse);
      expect(r.ringDuration, const Duration(seconds: 2));
      expect(r.talkDuration, Duration.zero);
      expect(r.toJson(), containsPair('sipStatus', 486));
      expect(r.toJson(), containsPair('fromTrunk', 'carrier'));
    });

    test('carries the tenant; JSON names it only beside the default', () async {
      bus
        ..emit(CallStarted(_at(0),
            tenant: TenantId('nexus'), callId: 'c1', from: 'a', to: '101'))
        ..emit(CallStarted(_at(0), callId: 'c2', from: 'a', to: '101'))
        ..emit(CallEnded(_at(1),
            callId: 'c1', disposition: CallDisposition.cancelled))
        ..emit(CallEnded(_at(1),
            callId: 'c2', disposition: CallDisposition.cancelled));
      await pumpEventQueue();

      expect(written.map((r) => r.tenant.value), ['nexus', 'default']);
      expect(written.first.toJson(), containsPair('tenant', 'nexus'));
      expect(written.last.toJson(), isNot(contains('tenant')));
      expect(written.first.toCsvRow(), hasLength(CdrRecord.csvHeader.length));
    });

    test('ignores calls that never started', () async {
      bus.emit(CallEnded(_at(1),
          callId: 'x', disposition: CallDisposition.rejected, sipStatus: 407));
      await pumpEventQueue();
      expect(written, isEmpty);
    });

    test('follows transfers and marks a merged consultation call', () async {
      bus
        // alice (100) -> bob (101)
        ..emit(CallStarted(_at(0),
            callId: 'c1', from: 'a', to: '101', callerExtension: _ext('100')))
        ..emit(CallAnswered(_at(2), callId: 'c1', answeredBy: _ext('101')))
        // bob consults carol (102)
        ..emit(CallStarted(_at(10),
            callId: 'c2', from: 'b', to: '102', callerExtension: _ext('101')))
        ..emit(CallAnswered(_at(12), callId: 'c2', answeredBy: _ext('102')))
        ..emit(CallTransferred(_at(20),
            callId: 'c1',
            callerReplaced: false,
            connectedTo: _ext('102'),
            joinedCallId: 'c2'))
        ..emit(CallEnded(_at(20),
            callId: 'c2', disposition: CallDisposition.answered))
        ..emit(CallEnded(_at(80),
            callId: 'c1', disposition: CallDisposition.answered));
      await pumpEventQueue();

      final [consult, call] = written;
      expect(consult.mergedInto, 'c1');
      expect(call.transfers.single.joinedCallId, 'c2');
      expect(call.answeredBy, _ext('101'), reason: 'who answered first');
      expect(call.finalParties, (caller: _ext('100'), callee: _ext('102')));
      expect(call.talkDuration, const Duration(seconds: 78));
    });

    test('records a pickup, and a park then a retrieve', () async {
      bus
        ..emit(CallStarted(_at(0),
            callId: 'c1', from: 'a', to: '101', callerExtension: _ext('100')))
        ..emit(CallAnswered(_at(5),
            callId: 'c1', answeredBy: _ext('102'), pickedUp: true))
        ..emit(CallParked(_at(10),
            callId: 'c1',
            slot: '701',
            callerParked: true,
            parkedBy: _ext('102')))
        ..emit(CallTransferred(_at(30),
            callId: 'c1', callerReplaced: false, connectedTo: _ext('103')))
        ..emit(CallEnded(_at(40),
            callId: 'c1', disposition: CallDisposition.answered));
      await pumpEventQueue();

      final r = written.single;
      expect(r.pickedUp, isTrue);
      expect(r.answeredBy, _ext('102'));
      expect(r.transfers.first.parkSlot, '701');
      expect(r.transfers.first.callerReplaced, isFalse,
          reason: 'the callee parked the caller');
      expect(r.finalParties, (caller: _ext('100'), callee: _ext('103')));
      expect(r.toCsvRow()[CdrRecord.csvHeader.indexOf('picked_up')], 'yes');
    });

    test('a failing sink does not stop the others', () async {
      final errors = <Object>[];
      final good = <CdrRecord>[];
      final r = CdrRecorder(
        bus,
        sinks: [
          CallbackCdrSink((_) => throw StateError('disk full')),
          CallbackCdrSink(good.add),
        ],
        onError: (e, _) => errors.add(e),
      );
      addTearDown(r.close);
      bus
        ..emit(CallStarted(_at(0), callId: 'c1', from: 'a', to: '101'))
        ..emit(CallEnded(_at(1),
            callId: 'c1', disposition: CallDisposition.cancelled));
      await pumpEventQueue();

      expect(good, hasLength(1));
      expect(errors.single, isA<StateError>());
    });
  });

  test("TenantCdrSink passes on only its tenant's records", () async {
    final got = <String>[];
    final sink = TenantCdrSink(
        TenantId('nexus'), CallbackCdrSink((r) => got.add(r.callId)));
    CdrRecord rec(String id, TenantId t) => CdrRecord(
          tenant: t,
          callId: id,
          startedAt: _at(0),
          endedAt: _at(1),
          from: 'a',
          dialled: '101',
          disposition: CallDisposition.answered,
        );
    await sink.write(rec('d', TenantId.defaultTenant));
    await sink.write(rec('z', TenantId('nexus')));
    await sink.write(rec('a', TenantId('acme')));
    expect(got, ['z']);
    await sink.close();
  });

  group('CsvCdrSink', () {
    late Directory dir;
    setUp(() async => dir = await Directory.systemTemp.createTemp('cdr'));
    tearDown(() => dir.delete(recursive: true));

    test('writes the header once, then one row per record', () async {
      final file = File('${dir.path}/sub/cdr.csv');
      final sink = CsvCdrSink(file);
      await Future.wait([
        sink.write(_record(callId: 'c1')),
        sink.write(_record(callId: 'c2')),
      ]);
      await sink.close();
      // A restart appends to the same file without a second header.
      final again = CsvCdrSink(file);
      await again.write(_record(callId: 'c3'));

      final lines = (await file.readAsString()).split('\r\n')..removeLast();
      expect(lines.first, CdrRecord.csvHeader.join(','));
      expect(lines.skip(1).map((l) => l.split(',').first), ['c1', 'c2', 'c3']);
      expect(lines[1].split(',').length, CdrRecord.csvHeader.length);
      expect(lines[1], contains(',100,,,101,,answered,,3,60,0,100,101,'));
    });

    test('quotes cells with commas, quotes and line breaks', () {
      expect(
        CsvCdrSink.csvLine(['a', 'b,c', 'say "hi"', 'x\ny']),
        'a,"b,c","say ""hi""","x\ny"\r\n',
      );
    });
  });

  group('WebhookCdrSink', () {
    late HttpServer server;
    late List<int> statuses;
    late List<Map<String, Object?>> received;
    late List<String?> auth;

    setUp(() async {
      statuses = [];
      received = [];
      auth = [];
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        final body = await utf8.decoder.bind(req).join();
        received.add(jsonDecode(body) as Map<String, Object?>);
        auth.add(req.headers.value('authorization'));
        req.response.statusCode = statuses.isEmpty ? 200 : statuses.removeAt(0);
        await req.response.close();
      });
    });

    tearDown(() => server.close(force: true));

    WebhookCdrSink sink({int maxAttempts = 5}) => WebhookCdrSink(
          Uri.parse('http://127.0.0.1:${server.port}/cdr'),
          headers: {'Authorization': 'Bearer t0k'},
          maxAttempts: maxAttempts,
          initialBackoff: const Duration(milliseconds: 10),
        );

    test('posts each record as JSON, in order', () async {
      final s = sink();
      await Future.wait([
        s.write(_record(callId: 'c1')),
        s.write(_record(callId: 'c2')),
      ]);
      await s.close();

      expect(received.map((r) => r['callId']), ['c1', 'c2']);
      expect(received.first, containsPair('talkSeconds', 60));
      expect(auth, everyElement('Bearer t0k'));
    });

    test('retries 5xx and 429, then delivers', () async {
      statuses = [503, 429];
      final s = sink();
      await s.write(_record());
      await s.close();
      expect(received, hasLength(3));
    });

    test('gives up on a 4xx at once, and after maxAttempts', () async {
      final s = sink(maxAttempts: 2);
      statuses = [400];
      await expectLater(
          s.write(_record(callId: 'c1')), throwsA(isA<CdrWebhookException>()));
      statuses = [500, 500];
      await expectLater(
          s.write(_record(callId: 'c2')), throwsA(isA<CdrWebhookException>()));
      await s.write(_record(callId: 'c3'));
      await s.close();
      expect(received.map((r) => r['callId']), ['c1', 'c2', 'c2', 'c3']);
    });

    test('retries while the server is down', () async {
      final port = server.port;
      await server.close(force: true);
      final s = WebhookCdrSink(
        Uri.parse('http://127.0.0.1:$port/cdr'),
        maxAttempts: 2,
        initialBackoff: const Duration(milliseconds: 10),
      );
      await expectLater(
          s.write(_record()), throwsA(isA<CdrWebhookException>()));
      await s.close();
    });
  });
}
