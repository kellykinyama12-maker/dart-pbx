import 'dart:async';
import 'dart:convert';

import 'package:pabx_core/pabx_core.dart';
import 'package:pabx_dialplan/pabx_dialplan.dart';
import 'package:pabx_server/pabx_server.dart';
import 'package:pabx_store/pabx_store.dart';
import 'package:pabx_testkit/pabx_testkit.dart';
import 'package:sip_auth/sip_auth.dart';
import 'package:sip_core/sip_core.dart';
import 'package:sip_testnet/sip_testnet.dart';
import 'package:sip_transport/sip_transport.dart';
import 'package:test/test.dart';

const _domain = 'pbx.test';

/// End-to-end call scenarios for P1 (docs/phases/P1.md, P1.8): virtual
/// phones and a virtual carrier talk to a full [PabxSipStack] over the
/// test bed's simulated network.
void main() {
  late Testbed bed;
  late InMemoryPabxStore store;
  late PabxSipStack pbx;
  late Endpoint carrierEndpoint;
  late List<PabxEvent> pbxEvents;
  final phones = <VirtualPhone>[];

  /// Call events published so far, compactly.
  List<String> callLog() => [
        for (final e in pbxEvents)
          switch (e) {
            CallStarted() => 'started',
            CallAnswered() => 'answered',
            CallEnded(:final disposition, :final sipStatus) =>
              'ended:${disposition.name}${sipStatus == null ? '' : ' $sipStatus'}',
            _ => null,
          },
      ].nonNulls.toList();

  Extension ext(String number, String user, {int maxDevices = 3}) => Extension(
        number: ExtensionNumber(number),
        sipUser: SipUser(user),
        ha1: computeHa1(
          algorithm: DigestAlgorithm.md5,
          username: user,
          realm: _domain,
          password: 'pw-$user',
        ),
        displayName: user[0].toUpperCase() + user.substring(1),
        maxDevices: maxDevices,
      );

  Future<void> startPbx({NetworkPolicy policy = NetworkPolicy.ideal}) async {
    bed = Testbed(policy: policy);
    store = InMemoryPabxStore();
    await store.extensions.put(ext('100', 'alice'));
    await store.extensions.put(ext('101', 'bob'));
    await store.extensions.put(ext('102', 'carol'));
    carrierEndpoint = bed.allocateEndpoint();
    await store.trunks.put(
      Trunk(
        id: TrunkId('carrier'),
        host: carrierEndpoint.address.address,
        callerId: E164Number('+260211000000'),
      ),
    );
    await store.inboundRoutes.put(
      InboundRoute(
        number: E164Number('+260211000100'),
        target: ExtensionNumber('100'),
      ),
    );
    pbx = PabxSipStack(
      config: PabxConfig(
        domain: _domain,
        ringTimeout: const Duration(seconds: 20),
      ),
      dialplanConfig: DialplanConfig(
        emergencyNumbers: {'112'},
        emergencyTrunk: TrunkId('carrier'),
        features: FeatureCodes(
          inCallTransfer: '##',
          inCallPark: '#72',
          parkSlots: ['701'],
        ),
        outboundRules: [
          OutboundRule(
            pattern: DialPattern('_0Z.'),
            trunk: TrunkId('carrier'),
            strip: 1,
            prepend: '+260',
          ),
        ],
      ),
      store: store,
      transport: await bed.transport(),
      scheduler: bed.scheduler,
    );
    pbxEvents = [];
    pbx.events.events.listen(pbxEvents.add);
    await pbx.start();
  }

  setUp(startPbx);

  tearDown(() async {
    for (final p in phones) {
      await p.close();
    }
    phones.clear();
    await pbx.stop();
    await bed.close();
  });

  /// A started phone. [register] binds it to the PBX first.
  Future<VirtualPhone> phone(
    String user, {
    String? password,
    bool register = true,
    Endpoint? endpoint,
  }) async {
    final p = VirtualPhone(
      testbed: bed,
      user: user,
      domain: _domain,
      registrar: pbx.transport.localEndpoint,
      password: password ?? 'pw-$user',
    );
    await p.start(endpoint: endpoint);
    phones.add(p);
    if (register) {
      final result = await bed.run(p.register());
      expect(result.statusCode, 200, reason: '$user should register');
    }
    return p;
  }

  /// The carrier: an unauthenticated UA at the trunk's address.
  Future<VirtualPhone> carrier() => phone(
        'carrier',
        password: null,
        register: false,
        endpoint: carrierEndpoint,
      );

  /// [caller] dials [target]; returns the call and the ringing side once
  /// it is ringing at [callee].
  Future<(OutgoingCall, IncomingCall)> ring(
    VirtualPhone caller,
    String target,
    VirtualPhone callee,
  ) async {
    final ringing = callee.incomingCalls.first;
    final call = await caller.call(target);
    final incoming = await bed.run(ringing);
    return (call, incoming);
  }

  test('1. extension to extension, answered, caller hangs up', () async {
    final alice = await phone('alice');
    final bob = await phone('bob');

    final (call, incoming) = await ring(alice, '101', bob);
    expect(incoming.from.uri.toString(), 'sip:100@$_domain');
    expect(incoming.from.displayName, 'Alice');
    incoming.answer();

    expect((await bed.run(call.finalResponse)).statusCode, 200);
    expect(call.challenged, isTrue, reason: 'INVITEs are digest-protected');
    expect(call.provisionalCodes, contains(180));
    await bed.run(incoming.established);

    expect(await bed.run(call.hangup()), 200);
    await bed.run(incoming.remoteHangup);
    expect(callLog(), ['started', 'answered', 'ended:answered']);
  });

  test('2. extension to extension, callee hangs up', () async {
    final alice = await phone('alice');
    final bob = await phone('bob');
    final (call, incoming) = await ring(alice, '101', bob);
    incoming.answer();
    await bed.run(call.finalResponse);
    await bed.run(incoming.established);

    expect(await bed.run(incoming.hangup()), 200);
    await bed.run(call.remoteHangup);
  });

  test('3. busy callee: 486 reaches the caller', () async {
    final alice = await phone('alice');
    final bob = await phone('bob');
    final (call, incoming) = await ring(alice, '101', bob);

    incoming.reject(486, 'Busy Here');

    expect((await bed.run(call.finalResponse)).statusCode, 486);
    expect(callLog(), ['started', 'ended:busy 486']);
  });

  test('4. no answer: the ring timeout ends the call with 480', () async {
    final alice = await phone('alice');
    final bob = await phone('bob');
    final (call, incoming) = await ring(alice, '101', bob);

    final fin = await bed.run(call.finalResponse);

    expect(fin.statusCode, 480);
    await bed.run(incoming.cancelled);
    expect(
        bed.scheduler.now, greaterThanOrEqualTo(const Duration(seconds: 20)));
    expect(callLog(), ['started', 'ended:noAnswer 480']);
  });

  test('5. caller cancels while ringing: 487, callee sees CANCEL', () async {
    final alice = await phone('alice');
    final bob = await phone('bob');
    final (call, incoming) = await ring(alice, '101', bob);

    await bed.run(call.cancel());

    expect((await bed.run(call.finalResponse)).statusCode, 487);
    await bed.run(incoming.cancelled);
    expect(callLog(), ['started', 'ended:cancelled 487']);
  });

  test('6. unregistered callee: 480', () async {
    final alice = await phone('alice');

    final call = await alice.call('102');

    expect((await bed.run(call.finalResponse)).statusCode, 480);
  });

  test('7. outbound through the trunk with prefix rewrite and caller ID',
      () async {
    final alice = await phone('alice');
    final trunk = await carrier();

    final (call, incoming) = await ring(alice, '0977123456', trunk);

    expect(incoming.invite.requestUri, startsWith('sip:+260977123456@'));
    expect(incoming.from.uri.user, '+260211000000');
    incoming.answer();
    expect((await bed.run(call.finalResponse)).statusCode, 200);
  });

  test('8. inbound DID from the trunk rings the extension', () async {
    final alice = await phone('alice');
    final trunk = await carrier();

    final (call, incoming) = await ring(trunk, '+260211000100', alice);

    expect(incoming.from.uri.user, 'carrier');
    incoming.answer();
    final fin = await bed.run(call.finalResponse);
    expect(fin.statusCode, 200);
    expect(call.challenged, isFalse, reason: 'trunks are trusted by address');
  });

  test('9. emergency number goes to the pinned trunk', () async {
    final bob = await phone('bob');
    final trunk = await carrier();

    final (_, incoming) = await ring(bob, '112', trunk);

    expect(incoming.invite.requestUri, startsWith('sip:112@'));
  });

  test('10. a 5% lossy network still completes a call', () async {
    await pbx.stop();
    await bed.close();
    await startPbx();
    final alice = await phone('alice');
    final bob = await phone('bob');
    // Registration uses the testkit's raw REGISTER, which does not
    // retransmit, so loss starts once both phones are bound.
    bed.network.policy = const NetworkPolicy(loss: 0.05);
    bed.network.reseed(7);

    final (call, incoming) = await ring(alice, '101', bob);
    incoming.answer();

    expect((await bed.run(call.finalResponse)).statusCode, 200);
    expect(await bed.run(call.hangup()), 200);
  });

  test('11. every device of the callee rings; the first answer wins', () async {
    final bob = await phone('bob');
    final desk = await phone('alice');
    final mobile = await phone('alice');
    final deskRinging = desk.incomingCalls.first;
    final mobileRinging = mobile.incomingCalls.first;

    final call = await bob.call('100');
    final onDesk = await bed.run(deskRinging);
    final onMobile = await bed.run(mobileRinging);
    onMobile.answer();

    expect((await bed.run(call.finalResponse)).statusCode, 200);
    await bed.run(onDesk.cancelled);
  });

  test('12. wrong credentials never get past the 407', () async {
    final impostor = await phone(
      'alice',
      password: 'wrong',
      register: false,
    );

    final call = await impostor.call('101');

    expect((await bed.run(call.finalResponse)).statusCode, 407);
    expect(callLog(), isEmpty, reason: 'auth failures are not calls');
  });

  /// [press]es keys as SIP INFO (application/dtmf-relay).
  Future<void> keys(
      String digits, Future<int> Function(String body) info) async {
    for (final k in digits.split('')) {
      expect(await bed.run(info('Signal=$k\r\nDuration=160\r\n')), 200);
    }
  }

  test('13. SIP INFO keys: reported, relayed, and ## transfers', () async {
    final alice = await phone('alice');
    final bob = await phone('bob');
    final carol = await phone('carol');
    final (call, incoming) = await ring(alice, '101', bob);
    incoming.answer();
    await bed.run(call.finalResponse);
    await bed.run(incoming.established);
    final atBob = <SipRequest>[];
    bob.inDialogRequests.listen(atBob.add);

    final carolRings = carol.incomingCalls.first;
    await keys('5##102#', (b) => call.info(b));
    final digits = [
      for (final e in pbxEvents)
        if (e case DtmfReceived(:final digit, :final source, fromCaller: true))
          '$digit/${source.name}',
    ];
    expect(digits,
        ['5/info', '#/info', '#/info', '1/info', '0/info', '2/info', '#/info']);
    expect(atBob.where((r) => r.method == 'INFO'), hasLength(7));
    expect(utf8.decode(atBob.first.bodyBytes()), contains('Signal=5'));

    final transferred = await bed.run(carolRings);
    expect(transferred.from.uri.user, '101', reason: 'bob stays');
    transferred.answer();
    await bed.run(call.remoteHangup);
    await bed.run(transferred.established);
  });

  test('14. #72 from the callee parks the caller', () async {
    final alice = await phone('alice');
    final bob = await phone('bob');
    final (call, incoming) = await ring(alice, '101', bob);
    incoming.answer();
    await bed.run(call.finalResponse);
    await bed.run(incoming.established);

    await keys('#72', (b) => incoming.info(b));
    await bed.run(incoming.remoteHangup);
    expect(pbx.activity.parkedAt('701'), isNotNull);
  });
}
