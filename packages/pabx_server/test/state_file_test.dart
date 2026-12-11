import 'dart:io';

import 'package:pabx_call/pabx_call.dart';
import 'package:pabx_core/pabx_core.dart';
import 'package:pabx_server/pabx_server.dart';
import 'package:pabx_store/pabx_store.dart';
import 'package:test/test.dart';

Extension _ext(String n, String user) => Extension(
      number: ExtensionNumber(n),
      sipUser: SipUser(user),
      ha1: 'a' * 32,
    );

void main() {
  late Directory dir;
  setUp(() async => dir = await Directory.systemTemp.createTemp('state'));
  tearDown(() => dir.delete(recursive: true));

  test('features set at run time come back over the config', () async {
    final path = '${dir.path}/sub/state.json';
    final first = PabxStateFile(File(path));
    await first.load();
    await first.record(_ext('100', 'alice').copyWith(
      dnd: true,
      callWaiting: false,
      forward: CallForwarding(busy: '101', noAnswer: '102'),
    ));
    await first.record(_ext('999', 'gone').copyWith(dnd: true));

    // A restart: the config seeds the store, then the state applies.
    final store = InMemoryPabxStore();
    await store.extensions.put(_ext('100', 'alice'));
    final again = PabxStateFile(File(path));
    await again.load();
    expect(await again.applyTo(store), ['100'], reason: '999 is gone');
    final alice = (await store.extensions.byNumber(ExtensionNumber('100')))!;
    expect(alice.dnd, isTrue);
    expect(alice.callWaiting, isFalse);
    expect(alice.forward.busy, '101');
    expect(alice.forward.noAnswer, '102');
    expect(alice.ha1, 'a' * 32, reason: 'other fields stay the config\'s');
  });

  test('custom lamps come back too', () async {
    final path = '${dir.path}/state.json';
    final first = PabxStateFile(File(path));
    await first.load();
    await first.recordLamps({'night': LampState.inUse});
    await first.record(_ext('100', 'alice').copyWith(dnd: true));
    final again = PabxStateFile(File(path));
    await again.load();
    expect(again.lamps, {'night': LampState.inUse});
    File(path).writeAsStringSync(
      '{"version": 1, "lamps": {"night": "GLOWING"}}',
    );
    await expectLater(PabxStateFile(File(path)).load(), throwsFormatException);
  });

  test('a missing file is empty; a broken one is an error', () async {
    final missing = PabxStateFile(File('${dir.path}/none.json'));
    await missing.load();
    expect(await missing.applyTo(InMemoryPabxStore()), isEmpty);
    final broken = File('${dir.path}/broken.json')
      ..writeAsStringSync('{"version": 7}');
    await expectLater(PabxStateFile(broken).load(), throwsFormatException);
  });

  test('store.state in the config', () {
    final config = PabxServerConfig.parseYaml('''
pbx: {domain: pbx.test}
store: {state: data/state.json}
''');
    expect(config.statePath, 'data/state.json');
    expect(
      () => PabxServerConfig.parseYaml('''
pbx: {domain: pbx.test}
store: {state: 5}
'''),
      throwsFormatException,
    );
  });
}
