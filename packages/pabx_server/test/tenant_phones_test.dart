import 'dart:math';

import 'package:pabx_core/pabx_core.dart';
import 'package:pabx_dialplan/pabx_dialplan.dart';
import 'package:pabx_server/pabx_server.dart';
import 'package:pabx_store/pabx_store.dart';
import 'package:pabx_testkit/pabx_testkit.dart';
import 'package:sip_auth/sip_auth.dart';
import 'package:test/test.dart';

const _domain = 'pbx.test';
const _nexus = 'pbx.nexus.test';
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
  final nexus = TenantId('nexus');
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
    for (final (id, domain) in [(nexus, _nexus), (acme, _acme)]) {
      await store.tenants.put(Tenant(id: id, domains: [domain]));
      final scope = store.tenant(id);
      await scope.extensions.put(ext('100', 'alice', domain, 'pw-$id'));
      // bob can't take a second call: busy when in one.
      await scope.extensions.put(
        ext('101', 'bob', domain, 'pw-$id').copyWith(callWaiting: false),
      );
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
    String user,
    String domain,
    String password, {
    int? seed,
  }) async {
    final p = VirtualPhone(
      testbed: bed,
      user: user,
      domain: domain,
      registrar: pbx.transport.localEndpoint,
      password: password,
      random: seed == null ? null : Random(seed),
    );
    await p.start();
    phones.add(p);
    return p;
  }

  test('each tenant registers in its own domain, with its own passwords',
      () async {
    final defaultAlice = await phone('alice', _domain, 'pw-default');
    final nexusAlice = await phone('alice', _nexus, 'pw-nexus');
    final acmeAlice = await phone('alice', _acme, 'pw-acme');
    for (final p in [defaultAlice, nexusAlice, acmeAlice]) {
      expect((await bed.run(p.register())).statusCode, 200);
    }

    // Another tenant's password, or the default's, is refused.
    final wrong = await phone('alice', _nexus, 'pw-acme');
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
      unorderedEquals(['default/100', 'nexus/100', 'acme/100']),
    );
    expect(await pbx.locations.get('sip:alice@$_nexus'), hasLength(1));
    expect(await pbx.locations.get('sip:alice@$_acme'), hasLength(1));
  });

  /// [user] of [tenant]'s domain, registered.
  Future<VirtualPhone> registered(
    String user,
    TenantId tenant, {
    int? seed,
  }) async {
    final domain = tenant == nexus ? _nexus : _acme;
    final p = await phone(user, domain, 'pw-$tenant', seed: seed);
    expect((await bed.run(p.register())).statusCode, 200);
    return p;
  }

  test("calls stay in their tenant: each alice reaches her own bob", () async {
    final zAlice = await registered('alice', nexus);
    final zBob = await registered('bob', nexus);
    final aAlice = await registered('alice', acme);
    final aBob = await registered('bob', acme);
    var aRang = false;
    aBob.incomingCalls.listen((_) => aRang = true);

    var ringing = zBob.incomingCalls.first;
    final zCall = await zAlice.call('101');
    final zIn = await bed.run(ringing);
    expect(zIn.from.uri.toString(), 'sip:100@$_nexus');
    expect(aRang, isFalse, reason: "acme's bob has the same number");
    zIn.answer();
    expect((await bed.run(zCall.finalResponse)).statusCode, 200);
    await bed.run(zIn.established);

    // nexus's bob is busy; acme's bob, same number, is not.
    ringing = aBob.incomingCalls.first;
    final aCall = await aAlice.call('101');
    final aIn = await bed.run(ringing);
    expect(aIn.from.uri.toString(), 'sip:100@$_acme');
    aIn.answer();
    expect((await bed.run(aCall.finalResponse)).statusCode, 200);
    await bed.run(aIn.established);

    // A second call to nexus's bob is busy (only nexus's call counts).
    final zAgain =
        await (await registered('alice', nexus, seed: 2)).call('101');
    expect((await bed.run(zAgain.finalResponse)).statusCode, 486);

    expect(await bed.run(zCall.hangup()), 200);
    expect(await bed.run(aCall.hangup()), 200);
    await bed.run(zIn.remoteHangup);
    await bed.run(aIn.remoteHangup);
    String tenants<T extends PabxEvent>() => [
          for (final e in events.whereType<T>()) e.tenant.value,
        ].join(' ');
    expect(tenants<CallStarted>(), 'nexus acme nexus');
    expect(tenants<CallAnswered>(), 'nexus acme');
    // The busy call (486) ends first, then the two hangups.
    expect(tenants<CallEnded>(), 'nexus nexus acme');
  });
}
