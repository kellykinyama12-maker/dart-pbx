@Tags(['interop'])
library;

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_sip_ua/sip/sip_user_agent.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pabx_interop_flutter_sip_ua/pbx_process.dart';
import 'package:pabx_interop_flutter_sip_ua/softphone.dart';

const _domain = 'pbx.test';

/// P5.3 with real flutter_sip_ua phones: each call leaves one CSV call
/// detail record with the right disposition, parties and durations.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(
        const MethodChannel('com.llfbandit.record/messages'),
        (call) async => call.method == 'hasPermission' ? false : null,
      );

  late PbxProcess pbx;
  final phones = <Softphone>[];
  late int since;

  setUpAll(() async {
    pbx = await PbxProcess.start(
      workspace: Directory('../..').absolute.path,
      domain: _domain,
      configBody: '''
cdr: {csv: cdr/calls.csv}
extensions:
  - {number: '100', sipUser: alice, password: pw-alice}
  - {number: '101', sipUser: bob, password: pw-bob}
  - {number: '102', sipUser: carol, password: pw-carol}
''',
    );
  });

  tearDownAll(() => pbx.stop());

  setUp(() => since = pbx.mark());

  tearDown(() async {
    printOnFailure('--- pabx_server ---\n${pbx.output.skip(since).join('\n')}');
    try {
      // A call left ringing would leak into the next test.
      await pbx.expectNoOpenCalls(since: since);
    } finally {
      for (final p in phones) {
        await p.stop();
      }
      phones.clear();
      await Future<void>.delayed(const Duration(milliseconds: 300));
    }
  });

  Future<Softphone> registered(String user) async {
    final p = Softphone(user, password: 'pw-$user');
    phones.add(p);
    p.ua.logStream.listen((l) => printOnFailure('[$user] $l'));
    await p.start(domain: _domain, pbxPort: pbx.port);
    expect(await p.registered(), RegistrationState.registered);
    return p;
  }

  /// The CSV row for [callId], once written.
  Future<Map<String, String>> cdrRow(String callId) async {
    final file = File('${pbx.dir.path}/cdr/calls.csv');
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (true) {
      if (file.existsSync()) {
        final lines = file.readAsLinesSync();
        final header = lines.first.split(',');
        final rows = [
          for (final l in lines.skip(1))
            if (l.startsWith('$callId,'))
              Map.fromIterables(header, l.split(',')),
        ];
        if (rows.isNotEmpty) {
          expect(rows, hasLength(1), reason: 'one record per call');
          return rows.single;
        }
      }
      if (DateTime.now().isAfter(deadline)) {
        fail('no CDR for $callId in ${file.path}');
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }

  test('an answered call: parties, disposition and talk time', () async {
    final alice = await registered('alice');
    final bob = await registered('bob');
    final out = await alice.call('101');
    final inc = await bob.incoming();
    await bob.ua.answer(inc.id);
    await alice.expectState(out, CallState.active);
    await Future<void>.delayed(const Duration(seconds: 1));
    bob.ua.hangup(inc.id);
    await alice.expectState(out, CallState.ended);

    final row = await cdrRow(out.id);
    expect(row['dialled'], '101');
    expect(row['caller_extension'], '100');
    expect(row['answered_by'], '101');
    expect(row['disposition'], 'answered');
    expect(double.parse(row['talk_seconds']!), greaterThanOrEqualTo(1));
    expect(row['answered_at'], isNotEmpty);
    await pbx.waitForLine(
      (l) =>
          RegExp(' cdr +${out.id}: ').hasMatch(l) &&
          l.contains('answered by 101'),
      since: since,
    );
  });

  test('declined and cancelled calls keep their status', () async {
    final alice = await registered('alice');
    final bob = await registered('bob');

    final declined = await alice.call('101');
    bob.ua.hangup((await bob.incoming()).id);
    await alice.expectState(declined, CallState.ended);
    final cancelled = await alice.call('101');
    await bob.incoming();
    alice.ua.hangup(cancelled.id);
    await alice.expectState(cancelled, CallState.ended);

    final d = await cdrRow(declined.id);
    expect((d['disposition'], d['sip_status']), ('rejected', '603'));
    expect((d['answered_at'], d['talk_seconds']), ('', '0'));
    final c = await cdrRow(cancelled.id);
    expect(c['disposition'], 'cancelled');
  });

  test('a call to nobody is one rejected record', () async {
    final alice = await registered('alice');
    final out = await alice.call('555');
    await alice.expectState(out, CallState.ended);

    final row = await cdrRow(out.id);
    expect((row['disposition'], row['sip_status']), ('rejected', '404'));
  });

  test('a blind transfer ends with carol as the callee', () async {
    final alice = await registered('alice');
    final bob = await registered('bob');
    final carol = await registered('carol');
    final out = await alice.call('101');
    final atBob = await bob.incoming();
    await bob.ua.answer(atBob.id);
    await alice.expectState(out, CallState.active);

    bob.ua.transfer(atBob.id, '102');
    final atCarol = await carol.incoming();
    await carol.ua.answer(atCarol.id);
    await bob.expectState(atBob, CallState.ended);
    await pbx.waitForEvent('transferred', since: since);
    alice.ua.hangup(out.id);
    await carol.expectState(atCarol, CallState.ended);

    final row = await cdrRow(out.id);
    expect(row['answered_by'], '101');
    expect(row['transfers'], '1');
    expect((row['final_caller'], row['final_callee']), ('100', '102'));
  });
}
