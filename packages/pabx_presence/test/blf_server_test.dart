import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:pabx_call/pabx_call.dart';
import 'package:pabx_core/pabx_core.dart';
import 'package:pabx_presence/pabx_presence.dart';
import 'package:pabx_store/pabx_store.dart';
import 'package:sip_auth/sip_auth.dart';
import 'package:sip_b2bua/sip_b2bua.dart';
import 'package:sip_core/sip_core.dart';
import 'package:sip_event/sip_event.dart';
import 'package:sip_testnet/sip_testnet.dart';
import 'package:sip_transport/sip_transport.dart';
import 'package:test/test.dart';

const _domain = 'pbx.test';
const _parser = SipParser();
final _pbx = Endpoint(
  address: InternetAddress('127.0.0.1'),
  port: 5060,
  protocol: TransportProtocol.udp,
);
final _phone = Endpoint(
  address: InternetAddress('192.0.2.50'),
  port: 5062,
  protocol: TransportProtocol.udp,
);

final class _FakeTransport implements SipTransport {
  final _incoming = StreamController<InboundSipMessage>.broadcast();
  final List<SipMessage> sent = [];

  @override
  Endpoint get localEndpoint => _pbx;
  @override
  Stream<InboundSipMessage> get incoming => _incoming.stream;
  @override
  Stream<TransportEvent> get events => const Stream.empty();
  @override
  Future<void> start() async {}
  @override
  Future<void> close() => _incoming.close();
  @override
  Future<void> send(List<int> bytes, Endpoint destination) async =>
      sent.add(_parser.parse(Uint8List.fromList(bytes)));

  void receive(String wire) => _incoming.add(
        InboundSipMessage(
          message: _parser.parse(Uint8List.fromList(utf8.encode(wire))),
          source: _phone,
          local: _pbx,
          receivedAt: DateTime.now(),
        ),
      );

  List<SipResponse> get responses => sent.whereType<SipResponse>().toList();
  List<SipRequest> get notifies =>
      sent.whereType<SipRequest>().where((r) => r.method == 'NOTIFY').toList();
}

const _zesco = 'pbx.zesco.test';

String _ha1(String user, [String realm = _domain]) => computeHa1(
      algorithm: DigestAlgorithm.md5,
      username: user,
      realm: realm,
      password: 'pw-$user',
    );

Future<void> _pump() async {
  for (var i = 0; i < 6; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  late _FakeTransport transport;
  late InMemoryPabxStore store;
  late ExtensionActivity activity;
  late ExtensionActivity zescoActivity;
  late BlfServer blf;
  late FakeScheduler scheduler;
  final responder = DigestResponder();
  var cseq = 0;
  var lastSubscribe = '';

  setUp(() async {
    transport = _FakeTransport();
    store = InMemoryPabxStore();
    for (final (n, u) in [('100', 'alice'), ('101', 'bob')]) {
      await store.extensions.put(
        Extension(
            number: ExtensionNumber(n), sipUser: SipUser(u), ha1: _ha1(u)),
      );
    }
    activity = ExtensionActivity();
    zescoActivity = ExtensionActivity();
    final zesco = store.tenant(TenantId('zesco'));
    for (final (n, u) in [('100', 'alice'), ('101', 'bob')]) {
      await zesco.extensions.put(Extension(
          number: ExtensionNumber(n),
          sipUser: SipUser(u),
          ha1: _ha1(u, _zesco)));
    }
    final zescoTenant = BlfTenant(
      domain: _zesco,
      extensions: zesco.extensions,
      activity: zescoActivity,
      authenticator: DigestChallenger(
        realm: _zesco,
        passwordLookup:
            extensionPasswordLookup(zesco.extensions, realm: _zesco),
      ),
    );
    scheduler = FakeScheduler();
    final digest = DigestChallenger(
      realm: _domain,
      passwordLookup: extensionPasswordLookup(store.extensions, realm: _domain),
    );
    blf = BlfServer(
      transport: transport,
      domain: _domain,
      store: store,
      activity: activity,
      authenticator: digest,
      contact: NameAddr.parse('<sip:pbx@127.0.0.1:5060>'),
      parkSlots: const ['701'],
      scheduler: scheduler,
      tenantFor: (d) => d == _zesco ? zescoTenant : null,
    );
    await blf.start();
    cseq = 0;
  });

  tearDown(() async {
    await blf.stop();
    await activity.close();
    await zescoActivity.close();
    await transport.close();
  });

  String subscribe(
    String target, {
    String? auth,
    String? toTag,
    int expires = 600,
    String branch = 'z9hG4bK-s',
    String domain = _domain,
  }) {
    cseq++;
    return 'SUBSCRIBE sip:$target@$domain SIP/2.0\r\n'
        'Via: SIP/2.0/UDP 192.0.2.50:5062;branch=$branch$cseq\r\n'
        'Max-Forwards: 70\r\n'
        'From: <sip:alice@$domain>;tag=al\r\n'
        'To: <sip:$target@$domain>${toTag == null ? '' : ';tag=$toTag'}\r\n'
        'Call-ID: blf-${domain == _domain ? 1 : 2}\r\n'
        'CSeq: $cseq SUBSCRIBE\r\n'
        'Contact: <sip:alice@192.0.2.50:5062>\r\n'
        'Event: dialog\r\n'
        'Accept: application/dialog-info+xml\r\n'
        'Expires: $expires\r\n'
        '${auth == null ? '' : 'Authorization: $auth\r\n'}'
        'Content-Length: 0\r\n\r\n';
  }

  /// SUBSCRIBEs as alice to [target]; returns the 200's To-tag.
  Future<String> subscribed(String target, {String domain = _domain}) async {
    transport.receive(subscribe(target, domain: domain));
    await _pump();
    final challenge = AuthHeader.parse(
      transport.responses.last.firstHeader('www-authenticate')!.value(),
    );
    expect(challenge.params['realm'], domain);
    final creds = responder.answer(
      challenge: challenge,
      method: 'SUBSCRIBE',
      digestUri: 'sip:$target@$domain',
      username: 'alice',
      password: 'pw-alice',
    );
    lastSubscribe = subscribe(target, auth: '$creds', domain: domain);
    transport.receive(lastSubscribe);
    await _pump();
    final ok = transport.responses.last;
    expect(ok.statusCode, 200);
    return ok.parseTo().tag!;
  }

  DialogInfo lastInfo() =>
      DialogInfo.parseBytes(transport.notifies.last.bodyBytes());

  void answerNotify(SipRequest notify, [int code = 200]) {
    final via = notify.firstHeader('via')!.value();
    transport.receive('SIP/2.0 $code X\r\n'
        'Via: $via\r\n'
        'From: ${notify.firstHeader('from')!.value()}\r\n'
        'To: ${notify.firstHeader('to')!.value()}\r\n'
        'Call-ID: ${notify.callId}\r\n'
        'CSeq: ${notify.firstHeader('cseq')!.value()}\r\n'
        'Content-Length: 0\r\n\r\n');
  }

  test('challenges, then NOTIFYs the idle state at once', () async {
    await subscribed('101');

    final notify = transport.notifies.single;
    expect(notify.firstHeader('event')!.value(), 'dialog');
    expect(notify.firstHeader('subscription-state')!.value(),
        startsWith('active;expires='));
    expect(notify.requestUri, 'sip:alice@192.0.2.50:5062');
    final info = lastInfo();
    expect(info.entity, 'sip:101@$_domain');
    expect(info.summary, isNull);
    expect(blf.ownsCallId('blf-1'), isTrue);
  });

  test('ringing is early, talking is confirmed, hanging up is idle', () async {
    await subscribed('101');
    final toBob = B2buaRoute(
      destination: _phone,
      requestUri: SipUri.parse('sip:bob@192.0.2.51'),
      to: NameAddr.parse('<sip:101@$_domain>'),
    );
    activity.routed(
      'call-1',
      caller: ExtensionNumber('100'),
      callerIdentity: NameAddr.parse('"Alice" <sip:100@$_domain>'),
      targets: {toBob: ExtensionNumber('101')},
    );
    await _pump();
    var info = lastInfo();
    expect(info.summary, DialogInfoState.early);
    expect(info.dialogs.single.direction, DialogDirection.recipient);
    expect(info.dialogs.single.remoteIdentity, 'sip:100@$_domain');
    expect(info.version, 1);

    activity.answered('call-1', toBob);
    await _pump();
    expect(lastInfo().summary, DialogInfoState.confirmed);

    final before = transport.notifies.length;
    activity.routed('call-2', caller: ExtensionNumber('100'));
    await _pump();
    expect(transport.notifies, hasLength(before),
        reason: "no NOTIFY when 101's state didn't change");

    activity.ended('call-1');
    await _pump();
    info = lastInfo();
    expect(info.summary, isNull);
    expect(info.version, 3);
  });

  test("a tenant's lamp follows only its own calls, in its domain", () async {
    await subscribed('101', domain: _zesco);
    expect(lastInfo().entity, 'sip:101@$_zesco');
    final before = transport.notifies.length;

    // The default tenant's 101 rings: not zesco's.
    final route = B2buaRoute(
      destination: _phone,
      requestUri: SipUri.parse('sip:bob@192.0.2.51'),
      to: NameAddr.parse('<sip:101@$_domain>'),
    );
    activity.routed('d-1', targets: {route: ExtensionNumber('101')});
    await _pump();
    expect(transport.notifies, hasLength(before));

    zescoActivity.routed('z-1', targets: {route: ExtensionNumber('101')});
    await _pump();
    expect(lastInfo().summary, DialogInfoState.early);
    expect(lastInfo().entity, 'sip:101@$_zesco');

    // Custom lamps are not a tenant's.
    transport.receive(subscribe('reception', domain: _zesco));
    await _pump();
    expect(transport.responses.last.statusCode, 404);
  });

  test('a park slot lights while a call waits there', () async {
    await subscribed('701');
    final toBob = B2buaRoute(
      destination: _phone,
      requestUri: SipUri.parse('sip:bob@192.0.2.51'),
      to: NameAddr.parse('<sip:101@$_domain>'),
    );
    activity
      ..routed(
        'call-1',
        caller: ExtensionNumber('100'),
        callerIdentity: NameAddr.parse('<sip:100@$_domain>'),
        targets: {toBob: ExtensionNumber('101')},
      )
      ..answered('call-1', toBob)
      ..parking('call-1', slot: '701', parkerIsCaller: false)
      ..parked('call-1');
    await _pump();
    expect(lastInfo().summary, DialogInfoState.confirmed);
    expect(lastInfo().dialogs.single.remoteIdentity, 'sip:100@$_domain');
  });

  test('a retransmitted SUBSCRIBE is absorbed', () async {
    await subscribed('101');
    final oks = transport.responses.where((r) => r.statusCode == 200).length;

    transport.receive(lastSubscribe);
    await _pump();

    expect(blf.subscriptionCount, 1);
    expect(transport.notifies, hasLength(1), reason: 'no second dialog');
    expect(
      transport.responses.where((r) => r.statusCode == 200).length,
      oks + 1,
      reason: 'the 200 is resent',
    );
  });

  test('Expires: 0 ends the subscription with a final NOTIFY', () async {
    final tag = await subscribed('101');
    final challengeless = transport.responses.length;
    transport.receive(subscribe('101', toTag: tag, expires: 0));
    await _pump();
    // A refresh in the dialog is challenged too.
    final challenge = AuthHeader.parse(
      transport.responses[challengeless]
          .firstHeader('www-authenticate')!
          .value(),
    );
    final creds = responder.answer(
      challenge: challenge,
      method: 'SUBSCRIBE',
      digestUri: 'sip:101@$_domain',
      username: 'alice',
      password: 'pw-alice',
    );
    transport.receive(subscribe('101', toTag: tag, expires: 0, auth: '$creds'));
    await _pump();

    expect(transport.responses.last.statusCode, 200);
    expect(transport.notifies.last.firstHeader('subscription-state')!.value(),
        startsWith('terminated'));
    expect(blf.subscriptionCount, 0);
  });

  test('unknown resources get 404; a 481 to a NOTIFY drops the watcher',
      () async {
    transport.receive(subscribe('555'));
    await _pump();
    expect(transport.responses.last.statusCode, 404);

    await subscribed('101');
    answerNotify(transport.notifies.last, 481);
    await _pump();
    expect(blf.subscriptionCount, 0);
  });
}
