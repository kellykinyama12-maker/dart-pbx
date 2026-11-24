import 'dart:async';
import 'dart:convert';

import 'package:pabx_call/pabx_call.dart';
import 'package:pabx_core/pabx_core.dart';
import 'package:pabx_store/pabx_store.dart';
import 'package:pabx_testkit/pabx_testkit.dart';
import 'package:sip_auth/sip_auth.dart';
import 'package:sip_registrar/sip_registrar.dart';
import 'package:sip_transport/sip_transport.dart';
import 'package:test/test.dart';

const _domain = 'pbx.test';

Extension _ext(
  String number,
  String user,
  String password, {
  int maxDevices = 3,
  bool enabled = true,
}) =>
    Extension(
      number: ExtensionNumber(number),
      sipUser: SipUser(user),
      ha1: computeHa1(
        algorithm: DigestAlgorithm.md5,
        username: user,
        realm: _domain,
        password: password,
      ),
      maxDevices: maxDevices,
      enabled: enabled,
    );

void main() {
  late Testbed bed;
  late InMemoryPabxStore store;
  late EventBus bus;
  late List<PabxEvent> events;
  late SipTransport pbx;
  late SipTransportDemux<PabxLane> demux;
  late RegistrarRunner runner;

  setUp(() async {
    bed = Testbed();
    store = InMemoryPabxStore();
    await store.extensions.put(_ext('100', 'alice', 'pw-a', maxDevices: 1));
    await store.extensions.put(_ext('101', 'bob', 'pw-b', maxDevices: 2));
    await store.extensions.put(_ext('102', 'carol', 'pw-c', enabled: false));
    bus = EventBus();
    events = [];
    bus.events.listen(events.add);

    pbx = await bed.transport();
    demux = SipTransportDemux<PabxLane>(inner: pbx, router: routePabxLane);
    runner = RegistrarRunner(
      transport: demux.lane(PabxLane.registrar),
      registrar: Registrar(
        locationService: EventingLocationService(
          inner: InMemoryLocationService(),
          extensions: store.extensions,
          events: bus,
        ),
        servedDomains: const {_domain},
        authenticator: DigestChallenger(
          realm: _domain,
          passwordLookup: extensionPasswordLookup(
            store.extensions,
            realm: _domain,
          ),
        ),
        policy: extensionRegistrationPolicy(store.extensions),
      ),
    );
    await runner.start();
    demux.start();
  });

  tearDown(() async {
    await runner.stop();
    await demux.stop();
    await bus.close();
    await bed.close();
  });

  Future<VirtualPhone> phone(
    String user,
    String password, {
    String? authUsername,
  }) async {
    final p = VirtualPhone(
      testbed: bed,
      user: user,
      domain: _domain,
      registrar: pbx.localEndpoint,
      password: password,
      authUsername: authUsername,
    );
    await p.start();
    addTearDown(p.close);
    return p;
  }

  test('an extension device registers and a DeviceRegistered is published',
      () async {
    final alice = await phone('alice', 'pw-a');

    final result = await bed.run(alice.register());

    expect(result.statusCode, 200);
    final registered = events.whereType<DeviceRegistered>().single;
    expect(registered.extension, ExtensionNumber('100'));
    expect(registered.contact, alice.contactUri);
  });

  test('unregistering publishes DeviceUnregistered', () async {
    final alice = await phone('alice', 'pw-a');
    await bed.run(alice.register());

    await bed.run(alice.unregister());

    expect(
      events.whereType<DeviceUnregistered>().single.extension,
      ExtensionNumber('100'),
    );
  });

  test('a refresh does not publish another DeviceRegistered', () async {
    final alice = await phone('alice', 'pw-a');
    await bed.run(alice.register());

    await bed.run(alice.register());

    expect(events.whereType<DeviceRegistered>(), hasLength(1));
  });

  test('devices beyond maxDevices are refused with 403', () async {
    final first = await phone('alice', 'pw-a');
    final second = await phone('alice', 'pw-a');
    await bed.run(first.register());

    final result = await bed.run(second.register());

    expect(result.statusCode, 403);
    expect(result.reasonPhrase, 'Device Limit Reached');
  });

  test('an extension with maxDevices 2 accepts two devices', () async {
    final first = await phone('bob', 'pw-b');
    final second = await phone('bob', 'pw-b');

    expect((await bed.run(first.register())).statusCode, 200);
    expect((await bed.run(second.register())).statusCode, 200);
  });

  test("one extension's credentials cannot register another's AOR", () async {
    final impostor = await phone('alice', 'pw-b', authUsername: 'bob');

    final result = await bed.run(impostor.register());

    expect(result.statusCode, 403);
    expect(events, isEmpty);
  });

  test('a disabled extension cannot authenticate', () async {
    final carol = await phone('carol', 'pw-c');

    final result = await bed.run(carol.register());

    expect(result.statusCode, 401);
    expect(result.challenged, isTrue);
  });

  test('non-REGISTER traffic on the same socket reaches the calls lane',
      () async {
    final calls = <String>[];
    demux.lane(PabxLane.calls).incoming.listen(
          (m) => calls.add(m.message.callId ?? ''),
        );
    final caller = await bed.transport();
    final answered = <InboundSipMessage>[];
    caller.incoming.listen(answered.add);
    final host = caller.localEndpoint.address.address;

    await caller.send(
      utf8.encode(
        'INVITE sip:101@$_domain SIP/2.0\r\n'
        'Via: SIP/2.0/UDP $host:5060;branch=z9hG4bK-lane\r\n'
        'Max-Forwards: 70\r\n'
        'From: <sip:alice@$_domain>;tag=a\r\n'
        'To: <sip:101@$_domain>\r\n'
        'Call-ID: lane-test\r\n'
        'CSeq: 1 INVITE\r\n'
        'Content-Length: 0\r\n\r\n',
      ),
      pbx.localEndpoint,
    );
    await bed.settle();

    expect(calls, ['lane-test']);
    expect(answered, isEmpty, reason: 'the registrar must not answer 405');
  });
}
