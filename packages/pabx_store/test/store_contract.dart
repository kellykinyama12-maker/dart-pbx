import 'package:pabx_core/pabx_core.dart';
import 'package:pabx_store/pabx_store.dart';
import 'package:test/test.dart';

const ha1 = '0123456789abcdef0123456789abcdef';

Extension ext(String number, String user, {bool enabled = true}) => Extension(
      number: ExtensionNumber(number),
      sipUser: SipUser(user),
      ha1: ha1,
      enabled: enabled,
    );

Trunk trunk(String id, String host) => Trunk(id: TrunkId(id), host: host);

InboundRoute did(String number, String target) => InboundRoute(
      number: E164Number(number),
      target: ExtensionNumber(target),
    );

/// Behaviour every [PabxStore] implementation must have. Call from a
/// test file with a factory for a fresh, empty store.
void runStoreContract(String name, Future<PabxStore> Function() create) {
  group('$name contract', () {
    late PabxStore store;
    setUp(() async => store = await create());

    test('extensions: put, look up by number and SIP user, list in order',
        () async {
      await store.extensions.put(ext('200', 'bob'));
      await store.extensions.put(ext('100', 'alice'));

      expect((await store.extensions.byNumber(ExtensionNumber('100')))?.sipUser,
          SipUser('alice'));
      expect((await store.extensions.bySipUser(SipUser('bob')))?.number,
          ExtensionNumber('200'));
      expect(await store.extensions.byNumber(ExtensionNumber('300')), isNull);
      expect((await store.extensions.all()).map((e) => e.number.value),
          ['100', '200']);
    });

    test('extensions: put replaces by number', () async {
      await store.extensions.put(ext('100', 'alice'));
      await store.extensions.put(ext('100', 'alice', enabled: false));

      final all = await store.extensions.all();
      expect(all, hasLength(1));
      expect(all.single.enabled, isFalse);
    });

    test('extensions: a SIP user belongs to one extension only', () async {
      await store.extensions.put(ext('100', 'alice'));

      await expectLater(
        store.extensions.put(ext('101', 'alice')),
        throwsA(isA<StoreConflict>()),
      );
      expect(await store.extensions.byNumber(ExtensionNumber('101')), isNull);
    });

    test('extensions: remove', () async {
      await store.extensions.put(ext('100', 'alice'));

      expect(await store.extensions.remove(ExtensionNumber('100')), isTrue);
      expect(await store.extensions.remove(ExtensionNumber('100')), isFalse);
      expect(await store.extensions.bySipUser(SipUser('alice')), isNull);
    });

    test('trunks: put, look up by id and host, remove', () async {
      await store.trunks.put(trunk('b', 'sip.carrier.example'));
      await store.trunks.put(trunk('a', 'SIP.Carrier.example'));
      await store.trunks.put(trunk('c', 'other.example'));

      expect((await store.trunks.byId(TrunkId('c')))?.host, 'other.example');
      expect(
        (await store.trunks.byHost('sip.carrier.EXAMPLE'))
            .map((t) => t.id.value),
        ['a', 'b'],
      );
      expect(await store.trunks.remove(TrunkId('c')), isTrue);
      expect((await store.trunks.all()).map((t) => t.id.value), ['a', 'b']);
    });

    test('inbound routes: put replaces by number, remove', () async {
      await store.inboundRoutes.put(did('+260211000100', '100'));
      await store.inboundRoutes.put(did('+260211000100', '200'));

      final route =
          await store.inboundRoutes.byNumber(E164Number('+260211000100'));
      expect(route?.target, ExtensionNumber('200'));
      expect(await store.inboundRoutes.remove(E164Number('+260211000100')),
          isTrue);
      expect(await store.inboundRoutes.all(), isEmpty);
    });

    final nexus = TenantId('nexus');
    final acme = TenantId('acme');

    test('tenants: the store itself is the default tenant', () async {
      expect(store.id, TenantId.defaultTenant);
      expect(identical(store.tenant(TenantId.defaultTenant), store), isTrue);
      expect(await store.tenants.all(), isEmpty);
    });

    test('tenants: same numbers and SIP users, never seen across', () async {
      await store.extensions.put(ext('100', 'alice'));
      await store.tenant(nexus).extensions.put(ext('100', 'alice'));
      await store.tenant(nexus).trunks.put(trunk('carrier', 'nexus.example'));

      final z = store.tenant(nexus);
      expect((await z.extensions.all()).single.number, ExtensionNumber('100'));
      expect(await store.tenant(acme).extensions.bySipUser(SipUser('alice')),
          isNull);
      expect(await store.trunks.byId(TrunkId('carrier')), isNull);
      expect(await z.trunks.byHost('nexus.example'), hasLength(1));
      expect(z.id, nexus);
    });

    test('tenants: a DID belongs to one tenant', () async {
      await store.tenant(nexus).inboundRoutes.put(did('+260211000100', '100'));
      expect(await store.didOwner(E164Number('+260211000100')), nexus);
      await expectLater(
        store.tenant(acme).inboundRoutes.put(did('+260211000100', '100')),
        throwsA(isA<StoreConflict>()),
      );
      await expectLater(store.inboundRoutes.put(did('+260211000100', '100')),
          throwsA(isA<StoreConflict>()));
      expect(
          await store
              .tenant(acme)
              .inboundRoutes
              .byNumber(E164Number('+260211000100')),
          isNull);

      await store
          .tenant(nexus)
          .inboundRoutes
          .remove(E164Number('+260211000100'));
      expect(await store.didOwner(E164Number('+260211000100')), isNull);
      await store.tenant(acme).inboundRoutes.put(did('+260211000100', '100'));
      expect(await store.didOwner(E164Number('+260211000100')), acme);
    });

    test('tenants: by id and domain; a domain belongs to one tenant', () async {
      await store.tenants
          .put(Tenant(id: nexus, domains: ['pbx.nexus.example']));
      await store.tenants.put(Tenant(id: acme, domains: ['acme.example']));
      expect((await store.tenants.byDomain('PBX.nexus.example'))?.id, nexus);
      expect(await store.tenants.byDomain('other.example'), isNull);
      expect((await store.tenants.all()).map((t) => t.id), [acme, nexus]);
      await expectLater(
        store.tenants.put(Tenant(id: acme, domains: ['pbx.nexus.example'])),
        throwsA(isA<StoreConflict>()),
      );
    });

    test('tenants: removing one removes its data and frees its DIDs', () async {
      await store.tenants.put(Tenant(id: nexus));
      await store.tenant(nexus).extensions.put(ext('100', 'alice'));
      await store.tenant(nexus).inboundRoutes.put(did('+260211000100', '100'));
      expect(await store.tenants.remove(nexus), isTrue);
      expect(await store.tenants.byId(nexus), isNull);
      expect(await store.tenant(nexus).extensions.all(), isEmpty);
      expect(await store.didOwner(E164Number('+260211000100')), isNull);
    });
  });
}
