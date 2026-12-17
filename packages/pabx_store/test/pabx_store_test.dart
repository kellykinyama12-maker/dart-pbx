import 'dart:io';

import 'package:pabx_core/pabx_core.dart';
import 'package:pabx_store/pabx_store.dart';
import 'package:test/test.dart';

import 'store_contract.dart';

void main() {
  runStoreContract('InMemoryPabxStore', () async => InMemoryPabxStore());

  late Directory dir;
  setUp(() async => dir = await Directory.systemTemp.createTemp('pabx_store'));
  tearDown(() async => dir.delete(recursive: true));

  // A store saved and loaded again must still satisfy the contract.
  runStoreContract('JsonSnapshot-loaded store', () async {
    final snapshot = JsonSnapshot(File('${dir.path}/empty.json'));
    await snapshot.save(InMemoryPabxStore());
    return snapshot.load();
  });

  group('JsonSnapshot', () {
    test('a missing file loads as an empty store', () async {
      final store = await JsonSnapshot(File('${dir.path}/none.json')).load();
      expect(await store.extensions.all(), isEmpty);
    });

    test('save then load preserves every entity', () async {
      final original = InMemoryPabxStore();
      await original.extensions.put(ext('100', 'alice'));
      await original.trunks.put(
        Trunk(
          id: TrunkId('carrier'),
          host: 'sip.carrier.example',
          credentials: const TrunkCredentials(username: 'acct', password: 'pw'),
          register: true,
        ),
      );
      await original.inboundRoutes.put(did('+260211000100', '100'));
      final snapshot = JsonSnapshot(File('${dir.path}/nested/pbx.json'));

      await snapshot.save(original);
      final loaded = await snapshot.load();

      expect((await loaded.extensions.all()).map((e) => e.toJson()),
          (await original.extensions.all()).map((e) => e.toJson()));
      expect((await loaded.trunks.all()).map((t) => t.toJson()),
          (await original.trunks.all()).map((t) => t.toJson()));
      expect((await loaded.inboundRoutes.all()).map((r) => r.toJson()),
          (await original.inboundRoutes.all()).map((r) => r.toJson()));
      expect(File('${snapshot.file.path}.tmp').existsSync(), isFalse);
    });

    test('save then load keeps tenants and their data apart', () async {
      final nexus = TenantId('nexus');
      final original = InMemoryPabxStore();
      await original.extensions.put(ext('100', 'alice'));
      await original.tenants.put(
          Tenant(id: nexus, name: 'Nexus', domains: ['pbx.nexus.example']));
      await original.tenant(nexus).extensions.put(ext('100', 'zalice'));
      await original.tenant(nexus).trunks.put(trunk('carrier', 'z.example'));
      await original
          .tenant(nexus)
          .inboundRoutes
          .put(did('+260211000100', '100'));
      final snapshot = JsonSnapshot(File('${dir.path}/tenants.json'));

      await snapshot.save(original);
      final loaded = await snapshot.load();

      expect((await loaded.extensions.all()).single.sipUser, SipUser('alice'));
      expect((await loaded.tenants.byId(nexus))?.toJson(),
          (await original.tenants.byId(nexus))?.toJson());
      final z = loaded.tenant(nexus);
      expect((await z.extensions.all()).single.sipUser, SipUser('zalice'));
      expect(await z.trunks.byId(TrunkId('carrier')), isNotNull);
      expect(await loaded.didOwner(E164Number('+260211000100')), nexus);
      expect(await loaded.inboundRoutes.all(), isEmpty);
    });

    test('a store without tenants is saved as before', () async {
      final snapshot = JsonSnapshot(File('${dir.path}/plain.json'));
      await snapshot.save(InMemoryPabxStore());
      expect(await snapshot.file.readAsString(), isNot(contains('tenants')));
    });

    test('rejects an unknown snapshot version', () async {
      final file = File('${dir.path}/v9.json')
        ..writeAsStringSync('{"version": 9}');
      await expectLater(JsonSnapshot(file).load(), throwsFormatException);
    });

    test('rejects a snapshot that breaks store invariants', () async {
      final file = File('${dir.path}/dup.json')..writeAsStringSync('''
{"version": 1, "extensions": [
  {"number": "100", "sipUser": "alice", "ha1": "$ha1"},
  {"number": "101", "sipUser": "alice", "ha1": "$ha1"}
]}''');
      await expectLater(
        JsonSnapshot(file).load(),
        throwsA(isA<StoreConflict>()),
      );
    });
  });
}
