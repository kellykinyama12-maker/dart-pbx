import 'package:pabx_call/pabx_call.dart';
import 'package:pabx_core/pabx_core.dart';
import 'package:pabx_dialplan/pabx_dialplan.dart';
import 'package:pabx_server/pabx_server.dart';
import 'package:test/test.dart';

void main() {
  final at = DateTime.utc(2026);
  final calls = <String, CallState>{};
  final done = <String>[];
  late InCallFeatures features;

  void press(String keys, {String callId = 'c1', bool fromCaller = true}) {
    for (final k in keys.split('')) {
      features.onEvent(DtmfReceived(at,
          callId: callId,
          fromCaller: fromCaller,
          digit: k,
          duration: const Duration(milliseconds: 100)));
    }
  }

  setUp(() {
    calls
      ..clear()
      ..['c1'] = CallSnapshot(
        caller: ExtensionNumber('100'),
        answered: true,
        answeredBy: ExtensionNumber('101'),
      )
      ..['trunk'] = CallSnapshot(
        answered: true,
        answeredBy: ExtensionNumber('101'),
      )
      ..['ringing'] = CallSnapshot(caller: ExtensionNumber('100'));
    done.clear();
    features = InCallFeatures(
      codes: FeatureCodes(
        inCallTransfer: '##',
        inCallPark: '#72',
        inCallDigitTimeout: const Duration(milliseconds: 100),
      ),
      callState: (id) => calls[id],
      transfer: (id, {required callerStays, required dial}) async =>
          done.add('$id transfer ${callerStays ? 'caller' : 'callee'} $dial'),
      park: (id, {required parkCaller}) async {
        done.add('$id park ${parkCaller ? 'caller' : 'callee'}');
        return '701';
      },
    );
  });
  tearDown(() => features.close());

  test('transfer: the other party is sent to the number ended with #',
      () async {
    press('5##102#');
    press('##103#', fromCaller: false);
    await pumpEventQueue();
    expect(done, ['c1 transfer callee 102', 'c1 transfer caller 103']);
    expect(features.pending, 0);
  });

  test('transfer: the number is dialled after the digit timeout', () async {
    press('##104');
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(done, ['c1 transfer callee 104']);
  });

  test('park: the other party; codes found inside other keys', () async {
    press('1#7#72');
    await pumpEventQueue();
    expect(done, ['c1 park callee']);
  });

  test('not for a trunk party, an unanswered call or slow keys', () async {
    press('##102#', callId: 'trunk');
    press('##102#', callId: 'ringing');
    press('#7');
    await Future<void>.delayed(const Duration(milliseconds: 200));
    press('2');
    await pumpEventQueue();
    expect(done, isEmpty);

    press('#72', callId: 'trunk', fromCaller: false); // 101's side
    await pumpEventQueue();
    expect(done, ['trunk park caller']);
  });

  test('a call that ends forgets its keys', () async {
    press('##10');
    features.onEvent(
        CallEnded(at, callId: 'c1', disposition: CallDisposition.answered));
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(done, isEmpty);
    expect(features.pending, 0);
  });
}
