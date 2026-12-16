import 'package:pabx_core/pabx_core.dart';
import 'package:pabx_dialplan/pabx_dialplan.dart';
import 'package:pabx_server/pabx_server.dart';
import 'package:pabx_store/pabx_store.dart';
import 'package:pabx_testkit/pabx_testkit.dart';
import 'package:sip_auth/sip_auth.dart';
import 'package:test/test.dart';

const _domain = 'pbx.test';
const _zesco = 'pbx.zesco.test';
const _acme = 'acme.test';

/// Phones per tenant (docs/plans/MULTITENANCY.md, T2): tenants with the
/// same extension numbers and SIP users, each in its own domain and
/// realm, on one PBX.
void main() {
  late Testbed bed;
  late InMemoryPabxStore store;
  late PabxSipStack pbx;
  late List<PabxEvent> events;
  final phones = <VirtualPhone>[];
  final zesco = TenantId('zesco');
  final acme = TenantId('acme');

  Extension ext(String number, String user, String realm, String password) =>
      Extension(
        number: ExtensionNumber(number),
        sipUser: SipUser(user),
        ha1: computeHa1(
          algorithm: DigestAlgorithm.md5,
          username: user,
          realm: realm,
          password: password,
        ),
      );

  setUp(() async {
    bed = Testbed();
    store = InMemoryPabxStore();
    await store.extensions.put(ext('100', 'alice', _domain, 'pw-default'));
    for (final (id, domain) in [(zesco, _zesco), (acme, _acme)]) {
      await store.tenants.put(Tenant(id: id, domains: [domain]));
      final scope = store.tenant(id);
      await scope.extensions.put(ext('100', 'alice', domain, 'pw-$id'));
      await scope.extensions.put(ext('101', 'bob', domain, 'pw-$id'));
    }
    pbx = PabxSipStack(
      config: PabxConfig(domain: _domain),
      dialplanConfig: DialplanConfig(),
      store: store,
      transport: await bed.transport(),
      scheduler: bed.scheduler,
    );
    events = [];
    pbx.events.events.listen(events.add);
    await pbx.start();
  });

  tearDown(() async {
    for (final p in phones) {
      await p.close();
    }
    phones.clear();
    await pbx.stop();
    await bed.close();
  });

  Future<VirtualPhone> phone(
      String user, String domain, String password) async {
    final p = VirtualPhone(
      testbed: bed,
      user: user,
      domain: domain,
      registrar: pbx.transport.localEndpoint,
      password: password,
    );
    await p.start();
    phones.add(p);
    return p;
  }

  test('each tenant registers in its own domain, with its own passwords',
      () async {
    final defaultAlice = await phone('alice', _domain, 'pw-default');
    final zescoAlice = await phone('alice', _zesco, 'pw-zesco');
    final acmeAlice = await phone('alice', _acme, 'pw-acme');
    for (final p in [defaultAlice, zescoAlice, acmeAlice]) {
      expect((await bed.run(p.register())).statusCode, 200);
    }

    // Another tenant's password, or the default's, is refused.
    final wrong = await phone('alice', _zesco, 'pw-acme');
    expect((await bed.run(wrong.register())).statusCode, isNot(200));
    final crossed = await phone('alice', _acme, 'pw-default');
    expect((await bed.run(crossed.register())).statusCode, isNot(200));
    // An unknown domain is nobody's.
    final stranger = await phone('alice', 'other.test', 'pw-default');
    expect((await bed.run(stranger.register())).statusCode, 404);

    expect(
      events.whereType<DeviceRegistered>().map(
            (e) => '${e.tenant}/${e.extension}',
          ),
      unorderedEquals(['default/100', 'zesco/100', 'acme/100']),
    );
    expect(await pbx.locations.get('sip:alice@$_zesco'), hasLength(1));
    expect(await pbx.locations.get('sip:alice@$_acme'), hasLength(1));
  });
}
