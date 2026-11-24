import 'dart:async';

import 'package:pabx_testkit/pabx_testkit.dart';
import 'package:sip_auth/sip_auth.dart';
import 'package:sip_registrar/sip_registrar.dart';
import 'package:test/test.dart';

const _domain = 'pbx.test';

void main() {
  late Testbed bed;
  late InMemoryLocationService locations;
  late RegistrarRunner runner;

  Future<RegistrarRunner> startRegistrar({DigestChallenger? auth}) async {
    final transport = await bed.transport();
    final r = RegistrarRunner(
      transport: transport,
      registrar: Registrar(
        locationService: locations,
        servedDomains: const {_domain},
        authenticator: auth,
      ),
    );
    await r.start();
    return r;
  }

  VirtualPhone phone(String user, {String? password}) => VirtualPhone(
        testbed: bed,
        user: user,
        domain: _domain,
        registrar: runner.transport.localEndpoint,
        password: password,
      );

  setUp(() {
    bed = Testbed();
    locations = InMemoryLocationService();
  });

  tearDown(() async {
    await runner.stop();
    await bed.close();
  });

  group('open registrar', () {
    setUp(() async => runner = await startRegistrar());

    test('REGISTER binds the phone contact', () async {
      final alice = phone('alice');
      await alice.start();

      final result = await bed.run(alice.register());

      expect(result.statusCode, 200);
      expect(result.challenged, isFalse);
      expect(result.contacts.single.uri.toString(), alice.contactUri);
      expect(await locations.get(alice.aor), hasLength(1));
      await alice.close();
    });

    test('unregister removes the binding', () async {
      final alice = phone('alice');
      await alice.start();
      await bed.run(alice.register());

      final result = await bed.run(alice.unregister());

      expect(result.statusCode, 200);
      expect(await locations.get(alice.aor), isEmpty);
      await alice.close();
    });
  });

  group('digest-protected registrar', () {
    setUp(() async {
      runner = await startRegistrar(
        auth: DigestChallenger(
          realm: _domain,
          passwordLookup: (user, realm) async =>
              user == 'bob' ? const Credentials.password('s3cret') : null,
        ),
      );
    });

    test('answers the 401 challenge and registers', () async {
      final bob = phone('bob', password: 's3cret');
      await bob.start();

      final result = await bed.run(bob.register());

      expect(result.challenged, isTrue);
      expect(result.statusCode, 200);
      expect(await locations.get(bob.aor), hasLength(1));
      await bob.close();
    });

    test('wrong password ends with 401 and no binding', () async {
      final bob = phone('bob', password: 'wrong');
      await bob.start();

      final result = await bed.run(bob.register());

      expect(result.challenged, isTrue);
      expect(result.statusCode, 401);
      expect(await locations.get(bob.aor), isEmpty);
      await bob.close();
    });
  });

  test('Testbed.run times out when nothing answers', () async {
    runner = await startRegistrar();
    final ghost = VirtualPhone(
      testbed: bed,
      user: 'ghost',
      domain: _domain,
      registrar: bed.allocateEndpoint(),
    );
    await ghost.start();

    await expectLater(
      bed.run(
        ghost.register(),
        maxVirtualTime: const Duration(seconds: 1),
      ),
      throwsA(isA<TimeoutException>()),
    );
    await ghost.close();
  });
}
