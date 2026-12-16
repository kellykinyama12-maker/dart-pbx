import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:pabx_call/pabx_call.dart';
import 'package:pabx_core/pabx_core.dart';
import 'package:pabx_dialplan/pabx_dialplan.dart';
import 'package:pabx_store/pabx_store.dart';
import 'package:sip_auth/sip_auth.dart';
import 'package:sip_b2bua/sip_b2bua.dart';
import 'package:sip_core/sip_core.dart';
import 'package:sip_registrar/sip_registrar.dart';
import 'package:sip_transport/sip_transport.dart';
import 'package:test/test.dart';

const _domain = 'pbx.test';
const _carrierIp = '203.0.113.5';
final _now = DateTime.utc(2026, 11, 24, 12);

Endpoint _ep(String ip, [int port = 5060]) => Endpoint(
      address: InternetAddress(ip),
      port: port,
      protocol: TransportProtocol.udp,
    );

String _ha1(String user, String password) => computeHa1(
      algorithm: DigestAlgorithm.md5,
      username: user,
      realm: _domain,
      password: password,
    );

InboundSipMessage _invite({
  required String to,
  String fromUser = 'alice',
  String fromHost = _domain,
  Endpoint? source,
  String? proxyAuthorization,
  String sdp = '',
  String callId = 'call-1',
  List<String> headers = const [],
  String toHost = _domain,
}) {
  final wire = StringBuffer()
    ..write('INVITE sip:$to@$toHost SIP/2.0\r\n')
    ..write('Via: SIP/2.0/UDP 10.0.0.1:5060;branch=z9hG4bK-r\r\n')
    ..write('Max-Forwards: 70\r\n')
    ..write('From: "Caller" <sip:$fromUser@$fromHost>;tag=a\r\n')
    ..write('To: <sip:$to@$_domain>\r\n')
    ..write('Call-ID: $callId\r\n')
    ..write('CSeq: 2 INVITE\r\n');
  for (final h in headers) {
    wire.write('$h\r\n');
  }
  if (proxyAuthorization != null) {
    wire.write('Proxy-Authorization: $proxyAuthorization\r\n');
  }
  if (sdp.isNotEmpty) wire.write('Content-Type: application/sdp\r\n');
  wire.write('Content-Length: ${utf8.encode(sdp).length}\r\n\r\n$sdp');
  return InboundSipMessage(
    message: const SipParser().parse(
      Uint8List.fromList(utf8.encode(wire.toString())),
    ),
    source: source ?? _ep('10.0.0.1'),
    local: _ep('10.0.0.254'),
    receivedAt: _now,
  );
}

void main() {
  late InMemoryPabxStore store;
  late InMemoryLocationService locations;
  late EventBus bus;
  late List<PabxEvent> events;
  late CallRouter router;
  late MediaMode media;
  final dns = <String, String>{};
  bool Function(Trunk trunk, String host)? hostUp;
  final responder = DigestResponder();

  void buildRouter([
    Set<TransportProtocol> transports = const {TransportProtocol.udp},
    Map<TenantId, DialplanConfig> tenantDialplans = const {},
  ]) {
    router = CallRouter(
      config: PabxConfig(
        domain: _domain,
        ringTimeout: const Duration(seconds: 25),
        media: media,
        tenantBaseDomain: 'sbc1.example.com',
      ),
      tenantDialplans: tenantDialplans,
      fqdnContact: (host) =>
          NameAddr.parse('<sip:pbx@$host:5061;transport=tls>'),
      store: store,
      locations: locations,
      dialplan: Dialplan(
        DialplanConfig(
          features: FeatureCodes(parkSlots: ['701', '702']),
          outboundRules: [
            OutboundRule(
              pattern: DialPattern('_0Z.'),
              trunk: TrunkId('carrier'),
              strip: 1,
              prepend: '+260',
            ),
            OutboundRule(
                pattern: DialPattern('_9X.'), trunk: TrunkId('secure')),
            OutboundRule(pattern: DialPattern('_+.'), trunk: TrunkId('secure')),
          ],
          pbxRoutes: [
            PbxRoute(
              pattern: DialPattern('_XXXX'),
              target: ExtensionNumber('200'),
              from: {TrunkId('secure')},
            ),
          ],
          ringGroups: [
            RingGroup(
              number: ExtensionNumber('300'),
              members: [ExtensionNumber('101'), ExtensionNumber('102')],
              ringTime: const Duration(seconds: 12),
            ),
            RingGroup(
              number: ExtensionNumber('301'),
              members: [
                ExtensionNumber('100'),
                ExtensionNumber('101'),
                ExtensionNumber('102'),
              ],
              strategy: RingStrategy.sequential,
              memberRingTime: const Duration(seconds: 7),
              overflow: '0977123456',
            ),
            RingGroup(
              number: ExtensionNumber('302'),
              members: [ExtensionNumber('101'), ExtensionNumber('102')],
              strategy: RingStrategy.roundRobin,
            ),
          ],
        ),
        StoreDialplanDirectory(store),
      ),
      authenticator: DigestChallenger(
        realm: _domain,
        passwordLookup:
            extensionPasswordLookup(store.extensions, realm: _domain),
      ),
      events: bus,
      clock: () => _now,
      transports: transports,
      resolveHost: (host) async => host == 'tls.carrier.example'
          ? InternetAddress('198.51.100.9')
          : dns[host] != null
              ? InternetAddress(dns[host]!)
              : InternetAddress.tryParse(host),
      hostUp: hostUp,
    );
  }

  Future<void> bind(
    String user,
    String contact, {
    double? q,
    Endpoint? source,
  }) =>
      locations.upsert(
        Binding(
          aor: 'sip:$user@$_domain',
          contactUriKey: canonicalContactKey(SipUri.parse(contact)),
          contact: NameAddr.parse('<$contact>'),
          callId: 'reg-$contact',
          cseq: 1,
          expiresAt: _now.add(const Duration(minutes: 10)),
          q: q,
          source: source,
        ),
      );

  setUp(() async {
    store = InMemoryPabxStore();
    for (final (number, user, name) in [
      ('100', 'alice', 'Alice'),
      ('101', 'bob', 'Bob'),
      ('102', 'carol', null),
    ]) {
      await store.extensions.put(
        Extension(
          number: ExtensionNumber(number),
          sipUser: SipUser(user),
          ha1: _ha1(user, 'pw-$user'),
          displayName: name,
        ),
      );
    }
    await store.trunks.put(
      Trunk(
        id: TrunkId('carrier'),
        host: _carrierIp,
        callerId: E164Number('+260211000000'),
        fromDomain: 'pbx.example.com',
      ),
    );
    await store.trunks.put(
      Trunk(
          id: TrunkId('secure'),
          host: 'tls.carrier.example',
          transport: TrunkTransport.tls),
    );
    await store.inboundRoutes.put(
      InboundRoute(
        number: E164Number('+260211000100'),
        target: ExtensionNumber('100'),
      ),
    );
    locations = InMemoryLocationService();
    bus = EventBus();
    events = [];
    bus.events.listen(events.add);
    media = MediaMode.direct;
    dns.clear();
    hostUp = null;
    buildRouter();
  });

  tearDown(() => bus.close());

  /// Route [to] as an authenticated extension: first INVITE gets the 407,
  /// the retry carries digest credentials for [authUser].
  Future<B2buaRouteResult?> routeAs(
    String to, {
    String user = 'alice',
    String? authUser,
    String sdp = '',
    String callId = 'call-1',
    List<String> headers = const [],
  }) async {
    final first =
        await router.route(_invite(to: to, fromUser: user, callId: callId));
    final challenge = AuthHeader.parse(
      (first! as B2buaReject).extraHeaders.single.value,
    );
    final username = authUser ?? user;
    final credentials = responder.answer(
      challenge: challenge,
      method: 'INVITE',
      digestUri: 'sip:$to@$_domain',
      username: username,
      password: 'pw-$username',
    );
    return router.route(
      _invite(
        to: to,
        fromUser: user,
        proxyAuthorization: '$credentials',
        sdp: sdp,
        callId: callId,
        headers: headers,
      ),
    );
  }

  group('extension callers', () {
    test('without credentials get a 407 digest challenge', () async {
      final result = await router.route(_invite(to: '101'));

      final reject = result! as B2buaReject;
      expect(reject.statusCode, 407);
      expect(reject.extraHeaders.single.key, 'Proxy-Authenticate');
      expect(
        AuthHeader.parse(reject.extraHeaders.single.value).params['realm'],
        _domain,
      );
      expect(events, isEmpty, reason: 'unauthenticated INVITEs are not calls');
    });

    test("can't use another extension's credentials", () async {
      final result = await routeAs('101', user: 'alice', authUser: 'bob');

      expect((result! as B2buaReject).statusCode, 403);
    });

    test('ring the single registered device of the callee', () async {
      await bind('bob', 'sip:bob@10.0.0.20:5062');

      final route = (await routeAs('101'))! as B2buaRoute;

      expect(route.destination, _ep('10.0.0.20', 5062));
      expect(route.requestUri.toString(), 'sip:bob@10.0.0.20:5062');
      expect(route.to.uri.toString(), 'sip:101@$_domain');
      expect(route.from?.uri.toString(), 'sip:100@$_domain');
      expect(route.from?.displayName, 'Alice');
      expect(route.ringTimeout, const Duration(seconds: 25));
    });

    test('ring every device of a multi-device callee in parallel', () async {
      await bind('bob', 'sip:bob@10.0.0.20:5060', q: 0.5);
      await bind('bob', 'sip:bob@10.0.0.21:5060', q: 1.0);

      final fork = (await routeAs('101'))! as B2buaFork;

      expect(fork.mode, B2buaForkMode.parallel);
      expect(fork.ringTimeout, const Duration(seconds: 25));
      expect(
        fork.targets.map((t) => t.destination.address.address),
        ['10.0.0.21', '10.0.0.20'],
        reason: 'highest q first',
      );
    });

    test('get 480 when the callee has no registered device', () async {
      final result = await routeAs('102');

      expect((result! as B2buaReject).statusCode, 480);
    });

    test('dial out through the trunk with its caller ID', () async {
      final route = (await routeAs('0977123456'))! as B2buaRoute;

      expect(route.destination, _ep(_carrierIp));
      expect(route.requestUri.toString(), 'sip:+260977123456@$_carrierIp:5060');
      expect(route.to.uri.toString(), 'sip:+260977123456@$_carrierIp');
      expect(route.from?.uri.toString(), 'sip:+260211000000@pbx.example.com');
    });

    test('reach a device over the flow it registered on', () async {
      buildRouter({TransportProtocol.udp, TransportProtocol.wss});
      final flow = _ep('10.0.0.30', 61000).copyWith(TransportProtocol.wss);
      await bind('bob', 'sip:bob@df7jal23ls0d.invalid;transport=ws',
          source: flow);

      final route = (await routeAs('101'))! as B2buaRoute;

      expect(route.destination, flow);
    });

    test('skip devices on a transport the PBX does not listen on', () async {
      await bind('bob', 'sip:bob@10.0.0.30:5060;transport=tcp');

      final result = await routeAs('101');

      expect((result! as B2buaReject).statusCode, 480);
    });

    test('use the Contact transport when a binding has no source', () async {
      buildRouter({TransportProtocol.udp, TransportProtocol.tcp});
      await bind('bob', 'sip:bob@10.0.0.30:5070;transport=tcp');

      final route = (await routeAs('101'))! as B2buaRoute;

      expect(route.destination,
          _ep('10.0.0.30', 5070).copyWith(TransportProtocol.tcp));
    });

    test('dial out over a TLS trunk when the PBX listens on TLS', () async {
      buildRouter({TransportProtocol.udp, TransportProtocol.tls});

      final route = (await routeAs('9123'))! as B2buaRoute;

      expect(route.destination.protocol, TransportProtocol.tls);
      expect(route.destination.port, 5060);
      expect(route.requestUri.toString(), endsWith(';transport=tls'));
    });

    test('get 503 for a trunk transport the PBX does not listen on', () async {
      final result = await routeAs('9123');

      expect((result! as B2buaReject).statusCode, 503);
    });

    test('get the dial plan rejection for unroutable numbers', () async {
      final result = await routeAs('555');

      expect((result! as B2buaReject).statusCode, 404);
    });

    test('publish CallStarted once routed, with caller and trunks', () async {
      await routeAs('555');
      await routeAs('0977123456');

      final [local, out] = events.whereType<CallStarted>().toList();
      expect(local.callId, 'call-1');
      expect(local.to, '555');
      expect(local.callerExtension, ExtensionNumber('100'));
      expect(local.toTrunk, isNull);
      expect(out.toTrunk, TrunkId('carrier'));
      expect(out.fromTrunk, isNull);
    });
  });

  group('SRTP policy', () {
    String offer(String profile, {bool crypto = false}) => 'v=0\r\n'
        'o=a 1 1 IN IP4 10.0.0.1\r\ns=-\r\nc=IN IP4 10.0.0.1\r\nt=0 0\r\n'
        'm=audio 4000 $profile 0\r\n'
        '${crypto ? 'a=crypto:1 AES_CM_128_HMAC_SHA1_80 inline:'
            'WVNfX19zZW1jdGwgKCkgewkyMjA7fQp9CnVubGVz\r\n' : ''}';
    final plain = offer('RTP/AVP');
    final optional = offer('RTP/AVP', crypto: true);
    final secure = offer('RTP/SAVP', crypto: true);
    final webrtc = offer('UDP/TLS/RTP/SAVPF');
    final roq = offer('QUIC/RTP/AVP');

    Future<void> policy(String number, SrtpPolicy srtp) async {
      final ext = (await store.extensions.byNumber(ExtensionNumber(number)))!;
      await store.extensions.put(ext.copyWith(srtp: srtp));
    }

    setUp(() => bind('bob', 'sip:bob@10.0.0.20:5062'));

    for (final (callee, sdp, routed) in [
      (SrtpPolicy.required, plain, false),
      (SrtpPolicy.required, optional, true),
      (SrtpPolicy.required, secure, true),
      (SrtpPolicy.off, secure, false),
      (SrtpPolicy.off, optional, true),
      (SrtpPolicy.optional, secure, true),
      (SrtpPolicy.optional, plain, true),
      (SrtpPolicy.dtls, webrtc, true),
      (SrtpPolicy.dtls, plain, false),
      (SrtpPolicy.dtls, secure, false),
      (SrtpPolicy.off, webrtc, false),
      // RoQ needs the media engine: refused when media is direct.
      (SrtpPolicy.roq, roq, false),
      (SrtpPolicy.optional, roq, false),
      (SrtpPolicy.roq, plain, false),
    ]) {
      final kind = sdp == plain
          ? 'plain'
          : sdp == secure
              ? 'SAVP'
              : sdp == webrtc
                  ? 'DTLS'
                  : sdp == roq
                      ? 'RoQ'
                      : 'AVP+crypto';
      test(
          'a ${callee.name} callee ${routed ? 'takes' : 'refuses'} a $kind offer',
          () async {
        await policy('101', callee);

        final result = await routeAs('101', sdp: sdp);

        if (routed) {
          expect(result, isA<B2buaRoute>());
        } else {
          expect((result! as B2buaReject).statusCode, 488);
        }
      });
    }

    test('a required caller must offer SRTP', () async {
      await policy('100', SrtpPolicy.required);

      expect(
          ((await routeAs('101', sdp: plain))! as B2buaReject).statusCode, 488);
      expect(await routeAs('101', sdp: optional), isA<B2buaRoute>());
      expect(events.whereType<CallStarted>(), hasLength(2),
          reason: 'refused calls are still reported');
    });

    test('a required trunk needs an SRTP offer without conversion', () async {
      buildRouter({TransportProtocol.udp, TransportProtocol.tls});
      await store.trunks.put(
        Trunk(
          id: TrunkId('secure'),
          host: 'tls.carrier.example',
          transport: TrunkTransport.tls,
          srtp: SrtpPolicy.required,
        ),
      );

      expect(((await routeAs('9123', sdp: plain))! as B2buaReject).statusCode,
          488);
      expect(await routeAs('9123', sdp: optional), isA<B2buaRoute>());
    });

    test('media inprocess: RoQ offers and callees go through', () async {
      media = MediaMode.inprocess;
      buildRouter({TransportProtocol.udp});
      expect(await routeAs('101', sdp: roq), isA<B2buaRoute>());
      await policy('101', SrtpPolicy.roq);
      expect(await routeAs('101', sdp: plain), isA<B2buaRoute>());
      expect(router.activity.srtpFor('call-1', caller: false), SrtpPolicy.roq);
    });

    test('media inprocess: a dtls callee takes a plain offer', () async {
      media = MediaMode.inprocess;
      buildRouter({TransportProtocol.udp});
      await policy('101', SrtpPolicy.dtls);

      expect(await routeAs('101', sdp: plain), isA<B2buaRoute>());
      expect(router.activity.srtpFor('call-1', caller: false), SrtpPolicy.dtls);
    });

    test('media inprocess converts instead, recording both policies', () async {
      media = MediaMode.inprocess;
      buildRouter({TransportProtocol.udp, TransportProtocol.tls});
      await policy('101', SrtpPolicy.required);
      await store.trunks.put(
        Trunk(
          id: TrunkId('secure'),
          host: 'tls.carrier.example',
          transport: TrunkTransport.tls,
          srtp: SrtpPolicy.required,
        ),
      );
      await policy('100', SrtpPolicy.off);

      expect(await routeAs('101', sdp: plain), isA<B2buaRoute>());
      expect(router.activity.srtpFor('call-1', caller: true), SrtpPolicy.off);
      expect(router.activity.srtpFor('call-1', caller: false),
          SrtpPolicy.required);
      expect(await routeAs('9123', sdp: plain, callId: 'call-2'),
          isA<B2buaRoute>());
      expect(router.activity.srtpFor('call-2', caller: false),
          SrtpPolicy.required);
      await policy('102', SrtpPolicy.off);
      await bind('carol', 'sip:carol@10.0.0.30:5062');
      expect(await routeAs('102', sdp: secure, callId: 'call-3'),
          isA<B2buaRoute>());
    });
  });

  group('extension features', () {
    Future<void> update(String number, Extension Function(Extension) f) async {
      final ext = (await store.extensions.byNumber(ExtensionNumber(number)))!;
      await store.extensions.put(f(ext));
    }

    Future<void> forward(String number, CallForwarding fwd) =>
        update(number, (e) => e.copyWith(forward: fwd));

    setUp(() async {
      await bind('bob', 'sip:bob@10.0.0.20:5062');
      await bind('carol', 'sip:carol@10.0.0.30:5064');
    });

    test('always: the call goes to the target, the extension never rings',
        () async {
      await forward('101', CallForwarding(always: '102'));

      final route = (await routeAs('101'))! as B2buaRoute;

      expect(route.destination, _ep('10.0.0.30', 5064));
      expect(route.from?.uri.toString(), 'sip:100@$_domain',
          reason: 'carol sees the original caller');
    });

    test('always to an outside number goes out through the trunk', () async {
      await forward('101', CallForwarding(always: '0977123456'));

      final route = (await routeAs('101'))! as B2buaRoute;

      expect(route.requestUri.user, '+260977123456');
      expect(route.destination.address.address, _carrierIp);
    });

    test('DND is busy: 486, or the busy target', () async {
      await update('101', (e) => e.copyWith(dnd: true));
      expect(((await routeAs('101'))! as B2buaReject).statusCode, 486);

      await forward('101', CallForwarding(busy: '102'));
      final route = (await routeAs('101'))! as B2buaRoute;
      expect(route.destination, _ep('10.0.0.30', 5064));
    });

    test('in a call with call waiting off is busy', () async {
      await update('101', (e) => e.copyWith(callWaiting: false));
      router.activity
        ..routed('other', caller: ExtensionNumber('101'))
        ..answered('other', null);

      expect(((await routeAs('101'))! as B2buaReject).statusCode, 486);

      router.activity.ended('other');
      expect(await routeAs('101'), isA<B2buaRoute>());
    });

    test('unreachable: the unreachable target, else 480', () async {
      await locations.remove(
        'sip:bob@$_domain',
        canonicalContactKey(SipUri.parse('sip:bob@10.0.0.20:5062')),
      );
      expect(((await routeAs('101'))! as B2buaReject).statusCode, 480);

      await forward('101', CallForwarding(unreachable: '102'));
      final route = (await routeAs('101'))! as B2buaRoute;
      expect(route.destination, _ep('10.0.0.30', 5064));
    });

    test('busy and no-answer forwarding become a hunt', () async {
      await forward(
        '101',
        CallForwarding(
          busy: '102',
          noAnswer: '0977123456',
          noAnswerAfter: const Duration(seconds: 15),
        ),
      );

      final hunt = (await routeAs('101'))! as B2buaHunt;

      final [devices, onBusy, onNoAnswer] = hunt.stages;
      expect(devices.targets.single.destination, _ep('10.0.0.20', 5062));
      expect(devices.ringTimeout, const Duration(seconds: 15));
      expect(onBusy.when, {B2buaHuntOutcome.busy});
      expect(onBusy.targets.single.destination, _ep('10.0.0.30', 5064));
      expect(onNoAnswer.when, {B2buaHuntOutcome.noAnswer});
      expect(onNoAnswer.targets.single.requestUri.user, '+260977123456');
    });

    test('an unusable forward target is left out', () async {
      await forward('101', CallForwarding(noAnswer: '102'));
      await update('102', (e) => e.copyWith(dnd: true));

      expect(await routeAs('101'), isA<B2buaRoute>(), reason: 'no hunt');
    });

    test('follows always chains and stops forwarding loops', () async {
      await forward('101', CallForwarding(always: '102'));
      await forward('102', CallForwarding(always: '100'));
      final route = (await routeAs('101', user: 'carol'))!;
      expect(route, isA<B2buaReject>(), reason: 'alice has no device');

      await forward('100', CallForwarding(always: '101'));
      expect(((await routeAs('101'))! as B2buaReject).statusCode, 480);
    });

    test('records which extension a route belongs to', () async {
      await forward('101', CallForwarding(noAnswer: '102'));
      final hunt = (await routeAs('101'))! as B2buaHunt;
      final carolDevice = hunt.stages.last.targets.single;

      expect(router.activity.answered('call-1', carolDevice),
          ExtensionNumber('102'));
      expect(router.activity.isInCall(ExtensionNumber('102')), isTrue);
      expect(router.activity.isInCall(ExtensionNumber('100')), isTrue,
          reason: 'the caller');
      expect(router.activity.isInCall(ExtensionNumber('101')), isFalse);
    });
  });

  group('ring groups', () {
    final bobDevice = _ep('10.0.0.20', 5062);
    final carolDevice = _ep('10.0.0.30', 5064);

    setUp(() async {
      await bind('bob', 'sip:bob@10.0.0.20:5062');
      await bind('carol', 'sip:carol@10.0.0.30:5064');
    });

    List<List<Endpoint>> stages(B2buaRouteResult? r) => [
          for (final s in (r! as B2buaHunt).stages)
            [for (final t in s.targets) t.destination],
        ];

    test('ring-all rings every member at once for the group time', () async {
      final hunt = (await routeAs('300'))! as B2buaHunt;

      expect(stages(hunt), [
        [bobDevice, carolDevice],
      ]);
      expect(hunt.stages.single.ringTimeout, const Duration(seconds: 12));
    });

    test(
        'sequential rings one member at a time, skips the caller, then '
        'overflows', () async {
      final hunt = (await routeAs('301'))! as B2buaHunt;

      expect(
          stages(hunt).take(2),
          [
            [bobDevice],
            [carolDevice],
          ],
          reason: 'alice (100) called and is not rung');
      expect(hunt.stages[0].ringTimeout, const Duration(seconds: 7));
      expect(hunt.stages.last.targets.single.requestUri.user, '+260977123456');
      expect(hunt.stages.last.when, B2buaHuntOutcome.values.toSet());
    });

    test('round-robin starts one member further on each call', () async {
      final first = stages(await routeAs('302'));
      final second = stages(await routeAs('302'));
      final third = stages(await routeAs('302'));

      expect(first, [
        [bobDevice],
        [carolDevice],
      ]);
      expect(second, [
        [carolDevice],
        [bobDevice],
      ]);
      expect(third, first);
    });

    test('skips members on DND or busy, records who each route is', () async {
      final carol = (await store.extensions.byNumber(ExtensionNumber('102')))!;
      await store.extensions.put(carol.copyWith(dnd: true));

      final hunt = (await routeAs('300'))! as B2buaHunt;

      expect(stages(hunt), [
        [bobDevice],
      ]);
      expect(
        router.activity.answered('call-1', hunt.stages.single.targets.single),
        ExtensionNumber('101'),
      );
    });

    test('nobody available and no overflow is 480', () async {
      for (final n in ['101', '102']) {
        final e = (await store.extensions.byNumber(ExtensionNumber(n)))!;
        await store.extensions.put(e.copyWith(dnd: true));
      }

      expect(((await routeAs('300'))! as B2buaReject).statusCode, 480);
      final overflowOnly = (await routeAs('301'))! as B2buaHunt;
      expect(overflowOnly.stages.single.targets.single.requestUri.user,
          '+260977123456');
    });

    test('forwarding to a group rings its members', () async {
      final alice = (await store.extensions.byNumber(ExtensionNumber('100')))!;
      await store.extensions
          .put(alice.copyWith(forward: CallForwarding(always: '300')));

      final fork = (await routeAs('100', user: 'bob'))! as B2buaRoute;

      expect(fork.destination, carolDevice, reason: 'bob is the caller');
    });
  });

  group('transfers', () {
    final carolDevice = _ep('10.0.0.30', 5064);

    setUp(() async {
      await bind('bob', 'sip:bob@10.0.0.20:5062');
      await bind('carol', 'sip:carol@10.0.0.30:5064');
    });

    B2buaTransferRequest refer(String to, {bool fromCaller = false}) =>
        B2buaTransferRequest(
          aCallId: 'call-1',
          referTo: NameAddr.parse('<sip:$to@$_domain>'),
          fromCaller: fromCaller,
          refer: _invite(to: to).message as SipRequest,
        );

    /// alice (100) calls bob (101), who answers.
    Future<void> aliceTalksToBob() async {
      final route = (await routeAs('101'))! as B2buaRoute;
      router.activity.answered('call-1', route);
    }

    test('bob sends alice on to carol, who sees alice', () async {
      await aliceTalksToBob();

      final route = (await router.onRefer(refer('102')))! as B2buaRoute;

      expect(route.destination, carolDevice);
      expect(route.from.toString(), '"Alice" <sip:100@$_domain>');
      expect(
        router.activity
            .transferred('call-1', callerReplaced: false, target: route),
        ExtensionNumber('102'),
      );
      expect(router.activity.isInCall(ExtensionNumber('101')), isFalse);
      expect(router.activity.isInCall(ExtensionNumber('102')), isTrue);
    });

    test('the caller can transfer too; the target sees the callee', () async {
      await aliceTalksToBob();

      final route =
          (await router.onRefer(refer('102', fromCaller: true)))! as B2buaRoute;

      expect(route.from.toString(), '"Bob" <sip:101@$_domain>');
      router.activity
          .transferred('call-1', callerReplaced: true, target: route);
      expect(router.activity.isInCall(ExtensionNumber('100')), isFalse);
      expect(
        router.activity.transferParties('call-1', fromCaller: true)!.transferor,
        ExtensionNumber('102'),
      );
    });

    test('transfers go through the dial plan as the transferor', () async {
      await aliceTalksToBob();

      final hunt = (await router.onRefer(refer('300')))! as B2buaHunt;
      expect(
        [for (final t in hunt.stages.single.targets) t.destination],
        [carolDevice],
        reason: 'bob, the transferor, is not rung',
      );
      final trunk = (await router.onRefer(refer('0977123456')))! as B2buaRoute;
      expect(trunk.requestUri.user, '+260977123456');
      expect(
        ((await router.onRefer(refer('555')))! as B2buaReject).statusCode,
        404,
      );
    });

    test('redirect: dialled as the party replaced, seen as the one staying',
        () async {
      await aliceTalksToBob();
      // alice stays; bob is replaced and dials 102 for her.
      final route = (await router.redirectRoute(
        'call-1',
        callerStays: true,
        dial: '102',
      ))! as B2buaRoute;
      expect(route.destination, carolDevice);
      expect(route.from.toString(), '"Alice" <sip:100@$_domain>');
      expect(
        router.activity
            .transferred('call-1', callerReplaced: false, target: route),
        ExtensionNumber('102'),
      );

      expect(
        ((await router.redirectRoute('call-1', callerStays: true, dial: '701'))!
                as B2buaReject)
            .statusCode,
        403,
        reason: 'park codes are not redirect targets',
      );
      expect(
        await router.redirectRoute('nope', callerStays: true, dial: '102'),
        isNull,
      );
    });

    test('park slots for call control', () async {
      await aliceTalksToBob();
      expect(router.reserveParkSlot('call-1', parkCaller: true), '701');
      expect(router.activity.parkedAt('701'), 'call-1');
      router.activity.notParking('call-1');
      expect(router.activity.parkedAt('701'), isNull);

      expect(
        router.reserveParkSlot('call-1', parkCaller: true, slot: '702'),
        '702',
      );
      expect(router.activity.parked('call-1')!.parker, ExtensionNumber('101'),
          reason: 'bob, the other party, rings back');
      int refused(void Function() f) {
        try {
          f();
          return 0;
        } on CallControlRefused catch (e) {
          return e.status;
        }
      }

      expect(
        refused(() => router.reserveParkSlot('x', parkCaller: true)),
        481,
      );
      expect(
        refused(() =>
            router.reserveParkSlot('call-1', parkCaller: true, slot: '799')),
        404,
        reason: 'no such slot',
      );
    });

    test('only answered calls of extensions can transfer', () async {
      expect(await router.onRefer(refer('102')), isNull, reason: 'no call');
      await routeAs('101');
      expect(await router.onRefer(refer('102')), isNull, reason: 'ringing');
    });

    test('attended: the consulted party takes the transferor\'s place',
        () async {
      await aliceTalksToBob();
      // bob's consultation call to carol.
      final toCarol = B2buaRoute(
        destination: carolDevice,
        requestUri: SipUri.parse('sip:carol@10.0.0.30:5064'),
        to: NameAddr.parse('<sip:102@$_domain>'),
      );
      router.activity
        ..routed(
          'call-2',
          caller: ExtensionNumber('101'),
          targets: {toCarol: ExtensionNumber('102')},
        )
        ..answered('call-2', toCarol);

      B2buaJoinRequest join({required bool joinedFromCaller}) =>
          B2buaJoinRequest(
            aCallId: 'call-1',
            fromCaller: false,
            joinedCallId: 'call-2',
            joinedFromCaller: joinedFromCaller,
            refer: _invite(to: '102').message as SipRequest,
          );
      expect(router.onJoin(join(joinedFromCaller: true)), isTrue,
          reason: 'bob in both calls');
      expect(router.onJoin(join(joinedFromCaller: false)), isFalse,
          reason: "carol's dialog is not bob's");

      expect(
        router.activity.transferred('call-1',
            callerReplaced: false, joinedCallId: 'call-2'),
        ExtensionNumber('102'),
      );
      router.activity.ended('call-2');
      expect(router.activity.isInCall(ExtensionNumber('101')), isFalse);
      expect(router.activity.isInCall(ExtensionNumber('102')), isTrue);
    });
  });

  group('originate (click-to-dial)', () {
    final aliceDevice = _ep('10.0.0.10', 5060);
    final carolDevice = _ep('10.0.0.30', 5064);
    late B2buaRouteResult first;
    late Future<B2buaRouteResult?> Function(B2buaRoute?) then;

    setUp(() async {
      await bind('alice', 'sip:alice@10.0.0.10:5060');
      await bind('carol', 'sip:carol@10.0.0.30:5064');
    });

    Future<String> originate(String from, String dial) => router.originate(
          ExtensionNumber(from),
          dial,
          start: (f, t) {
            first = f;
            then = t;
            return 'orig-1';
          },
        );

    test('rings alice showing the number, then dials it as alice', () async {
      expect(await originate('100', '102'), 'orig-1');
      final toAlice = first as B2buaRoute;
      expect(toAlice.destination, aliceDevice);
      expect(toAlice.from!.uri.toString(), 'sip:102@$_domain');
      final started = events.whereType<CallStarted>().single;
      expect(started.callId, 'orig-1');
      expect(started.callerExtension, ExtensionNumber('100'));
      expect(started.to, '102');
      expect(
        router.activity.dialogsOf(ExtensionNumber('100')).single.outgoing,
        isTrue,
      );

      final toCarol = (await then(toAlice))! as B2buaRoute;
      expect(toCarol.destination, carolDevice);
      expect(toCarol.from.toString(), '"Alice" <sip:100@$_domain>');
      expect(
        router.activity.dialogsOf(ExtensionNumber('102')),
        hasLength(1),
        reason: "carol's lamp rings",
      );
      expect(
        router.activity.answered('orig-1', toCarol),
        ExtensionNumber('102'),
      );
      expect(router.activity.isInCall(ExtensionNumber('100')), isTrue);
    });

    test('options: ring time and who alice sees', () async {
      await router.originate(
        ExtensionNumber('100'),
        '102',
        start: (f, t) {
          first = f;
          return 'orig-2';
        },
        options: const OriginateOptions(
          ringTime: Duration(seconds: 12),
          callerName: 'Sales',
          callerNumber: '5000',
        ),
      );
      final toAlice = first as B2buaRoute;
      expect(toAlice.ringTimeout, const Duration(seconds: 12));
      expect(toAlice.from.toString(), '"Sales" <sip:5000@$_domain>');
    });

    test('dials out through trunks as alice', () async {
      await originate('100', '0977123456');
      final out = (await then(first as B2buaRoute))! as B2buaRoute;
      expect(out.requestUri.user, '+260977123456');
      expect(
          events.whereType<CallStarted>().single.toTrunk, TrunkId('carrier'));
    });

    test('refusals', () async {
      Future<int> refused(String from, String dial) async {
        try {
          await originate(from, dial);
          fail('placed a call');
        } on OriginateRefused catch (e) {
          return e.status;
        }
      }

      expect(await refused('999', '102'), 404, reason: 'no such extension');
      expect(await refused('101', '102'), 480, reason: 'bob has no device');
      expect(await refused('100', '555'), 404, reason: 'not in the plan');
      expect(await refused('100', '701'), 403, reason: 'park slot');
      expect(events.whereType<CallStarted>(), isEmpty);
    });
  });

  group('caller ID', () {
    setUp(() => bind('bob', 'sip:bob@10.0.0.20:5062'));

    Future<Extension> update(String n, Extension Function(Extension) f) async {
      final e = f((await store.extensions.byNumber(ExtensionNumber(n)))!);
      await store.extensions.put(e);
      return e;
    }

    String? header(B2buaRoute r, String name) =>
        r.headers.where((h) => h.key == name).firstOrNull?.value;

    test('the withhold prefix hides the caller from the callee', () async {
      final route = (await routeAs('*67101'))! as B2buaRoute;

      expect(route.from!.uri.toString(), 'sip:anonymous@anonymous.invalid');
      expect(route.headers, isEmpty, reason: 'no PAI to phones');
      expect(events.whereType<CallStarted>().single.to, '101');
    });

    test('trunk calls assert the DID; privacy withholds it', () async {
      await update(
          '100', (e) => e.copyWith(callerId: E164Number('+260211000100')));
      final open = (await routeAs('0977123456'))! as B2buaRoute;
      expect(open.from!.uri.toString(), 'sip:+260211000100@pbx.example.com');
      expect(header(open, 'P-Asserted-Identity'),
          '<sip:+260211000100@pbx.example.com>');
      expect(header(open, 'Privacy'), isNull);

      await update('100', (e) => e.copyWith(privacy: true));
      final hidden = (await routeAs('0977123456'))! as B2buaRoute;
      expect(hidden.from!.uri.toString(), 'sip:anonymous@anonymous.invalid');
      expect(header(hidden, 'P-Asserted-Identity'),
          '<sip:+260211000100@pbx.example.com>');
      expect(header(hidden, 'Privacy'), 'id');
    });

    test('without an extension DID the trunk caller ID is used', () async {
      final route = (await routeAs('0977123456'))! as B2buaRoute;
      expect(route.from!.uri.user, '+260211000000');
    });

    test('inbound CLI is normalised; a trusted PAI wins; Privacy hides',
        () async {
      await bind('alice', 'sip:alice@10.0.0.10:5060');
      final carrier = (await store.trunks.byId(TrunkId('carrier')))!;
      await store.trunks.put(Trunk(
        id: carrier.id,
        host: carrier.host,
        callerId: carrier.callerId,
        countryCode: '260',
        trustPai: true,
      ));
      Future<NameAddr> callerSeen(List<String> headers, String fromUser) async {
        final route = (await router.route(_invite(
          to: '+260211000100',
          fromUser: fromUser,
          fromHost: _carrierIp,
          source: _ep(_carrierIp, 5080),
          headers: headers,
        )))! as B2buaRoute;
        return route.from!;
      }

      expect((await callerSeen([], '0977000001')).uri.toString(),
          'sip:+260977000001@$_domain');
      expect((await callerSeen([], '00441234567')).uri.user, '+441234567');
      expect(
        (await callerSeen(
          ['P-Asserted-Identity: <sip:0966000002@$_carrierIp>'],
          'unknown',
        ))
            .uri
            .user,
        '+260966000002',
      );
      expect(
        (await callerSeen(['Privacy: id'], '0977000001')).uri.toString(),
        'sip:anonymous@anonymous.invalid',
      );
    });

    group('Microsoft Teams Direct Routing trunk', () {
      setUp(() async {
        dns.addAll({
          'sip.pstnhub.microsoft.com': '52.114.0.1',
          'sip2.pstnhub.microsoft.com': '52.114.0.2',
          'sip3.pstnhub.microsoft.com': '52.114.0.3',
        });
        await store.trunks.put(
          Trunk.fromJson({
            'id': 'secure',
            'type': 'teams',
            'contactHost': 'sbc.example.com',
            'callerId': '+260211000000',
          }),
        );
        // SRTP is required toward Teams; the engine converts.
        media = MediaMode.inprocess;
        buildRouter({TransportProtocol.udp, TransportProtocol.tls});
      });

      group('with an IVR registered as a trunk extension', () {
        const teamsSdp = 'v=0\r\no=- 1 1 IN IP4 52.113.20.6\r\ns=-\r\n'
            'c=IN IP4 52.113.20.6\r\nt=0 0\r\n'
            'm=audio 50000 RTP/SAVP 0\r\n'
            'a=crypto:1 AES_CM_128_HMAC_SHA1_80 '
            'inline:WVNfX19zZW1jdGwgKCkgewkyMjA7fQp9CnVubGVz|2^31\r\n';

        setUp(() async {
          await store.extensions.put(
            Extension(
              number: ExtensionNumber('200'),
              sipUser: SipUser('ivr'),
              ha1: _ha1('ivr', 'pw-ivr'),
              trunk: true,
            ),
          );
          await bind('ivr', 'sip:ivr@10.1.101.155:5061;transport=tls');
        });

        test('Teams numbers matching a pbx route reach it as dialled',
            () async {
          final route = (await router.route(
            _invite(
              to: '4321',
              fromUser: '+15550100',
              fromHost: 'sip.pstnhub.microsoft.com',
              source: Endpoint(
                address: InternetAddress('52.113.20.5'),
                port: 5061,
                protocol: TransportProtocol.tls,
              ),
              sdp: teamsSdp,
            ),
          ))! as B2buaRoute;

          expect(route.requestUri.toString(),
              'sip:4321@10.1.101.155:5061;transport=tls');
          expect(route.to.uri.user, '4321');
          expect(route.from!.uri.user, '+15550100');
        });

        test('its callers keep their number toward Teams', () async {
          Future<B2buaRouteResult?> fromIvr(List<String> headers) => routeAs(
                '+15550199',
                user: '1234',
                authUser: 'ivr',
                headers: headers,
              );

          final viaFrom = (await fromIvr([]))! as B2buaHunt;
          expect(viaFrom.stages.first.targets.single.from!.uri.user, '1234',
              reason: 'From user, though the digest user is ivr');
          final viaPai = (await fromIvr(
                  ['P-Asserted-Identity: <sip:+260977000001@ivr.example>']))!
              as B2buaHunt;
          expect(viaPai.stages.first.targets.single.from!.uri.user,
              '+260977000001');
        });

        test('only the trunk extension may send another From user', () async {
          final r = await routeAs('+15550199', user: '1234', authUser: 'alice');
          expect((r! as B2buaReject).statusCode, 403);
        });
      });

      test('calls from its source networks over TLS are the trunk', () async {
        await bind('alice', 'sip:alice@10.0.0.10:5062');
        Future<B2buaRouteResult?> fromTeams(TransportProtocol protocol) =>
            router.route(
              _invite(
                to: '+260211000100',
                fromUser: '+15550100',
                fromHost: 'sip.pstnhub.microsoft.com',
                source: Endpoint(
                  address: InternetAddress('52.113.20.5'),
                  port: 5061,
                  protocol: protocol,
                ),
                sdp: 'v=0\r\no=- 1 1 IN IP4 52.113.20.6\r\ns=-\r\n'
                    'c=IN IP4 52.113.20.6\r\nt=0 0\r\n'
                    'm=audio 50000 RTP/SAVP 0\r\n'
                    'a=crypto:1 AES_CM_128_HMAC_SHA1_80 '
                    'inline:WVNfX19zZW1jdGwgKCkgewkyMjA7fQp9CnVubGVz|2^31\r\n',
              ),
            );

        expect(await fromTeams(TransportProtocol.tls), isA<B2buaRoute>(),
            reason: 'no 407 challenge');
        expect(
          ((await fromTeams(TransportProtocol.udp))! as B2buaReject).statusCode,
          407,
          reason: 'a UDP source address can be forged',
        );
        expect(
            router.trunkAt(InternetAddress('52.121.0.9'))?.id.value, 'secure');
        expect(router.trunkAt(InternetAddress('52.130.0.9')), isNull);
      });

      test('outbound hunts its hosts in order, user=phone, FQDN From',
          () async {
        final hunt = (await routeAs('+15550100'))! as B2buaHunt;
        final routes = [for (final s in hunt.stages) s.targets.single];

        expect([for (final r in routes) r.destination.address.address],
            ['52.114.0.1', '52.114.0.2', '52.114.0.3']);
        expect(routes.first.destination.port, 5061);
        expect(
          routes.first.requestUri.toString(),
          'sip:+15550100@sip.pstnhub.microsoft.com:5061;transport=tls;user=phone',
        );
        expect(
          hunt.stages.skip(1).map((s) => s.when),
          everyElement({B2buaHuntOutcome.failure}),
        );
        expect(routes.first.from.toString(),
            '<sip:+260211000000@sbc.example.com;user=phone>');
        expect(
            router.trunkAt(InternetAddress('52.114.0.2'))?.id.value, 'secure');
      });

      test('hosts that miss their pings are tried last', () async {
        hostUp = (_, host) => host != 'sip.pstnhub.microsoft.com';
        buildRouter({TransportProtocol.udp, TransportProtocol.tls});

        final hunt = (await routeAs('+15550100'))! as B2buaHunt;
        expect(
          [for (final s in hunt.stages) s.targets.single.requestUri.host],
          [
            'sip2.pstnhub.microsoft.com',
            'sip3.pstnhub.microsoft.com',
            'sip.pstnhub.microsoft.com',
          ],
        );
      });
    });

    test('Trunk.normalise reads national and international forms', () {
      final t = Trunk(id: TrunkId('t'), host: 'h', countryCode: '260');
      expect(t.normalise('0977 123-456')?.value, '+260977123456');
      expect(t.normalise('+441234567')?.value, '+441234567');
      expect(t.normalise('260977123456')?.value, '+260977123456');
      expect(t.normalise('1234'), isNull);
      expect(Trunk(id: TrunkId('t'), host: 'h').normalise('0977123456'), isNull,
          reason: 'no country code');
    });
  });

  group('pickup and park', () {
    final bobDevice = _ep('10.0.0.20', 5062);

    setUp(() async {
      await bind('bob', 'sip:bob@10.0.0.20:5062');
      await bind('carol', 'sip:carol@10.0.0.30:5064');
      for (final n in ['101', '102']) {
        final e = (await store.extensions.byNumber(ExtensionNumber(n)))!;
        await store.extensions.put(e.copyWith(pickupGroup: 'sales'));
      }
    });

    test('carol picks up a call ringing at bob in her group', () async {
      await routeAs('101');

      final pickup = await routeAs('*8', user: 'carol', callId: 'call-2');
      expect(pickup,
          isA<B2buaPickup>().having((p) => p.aCallId, 'call', 'call-1'));
      expect(events.whereType<CallStarted>(), hasLength(1),
          reason: 'a pickup is not a call of its own');
      expect(
        router.activity.answered('call-1', null, pickupCallId: 'call-2'),
        ExtensionNumber('102'),
      );
      expect(router.activity.isInCall(ExtensionNumber('102')), isTrue);
    });

    test('directed pickup, and what cannot be picked up', () async {
      expect(((await routeAs('*8', user: 'carol'))! as B2buaReject).statusCode,
          404,
          reason: 'nothing ringing');
      expect(((await routeAs('*8'))! as B2buaReject).statusCode, 403,
          reason: 'alice has no pickup group');
      await routeAs('101');
      final direct = await routeAs('**101', user: 'carol', callId: 'call-2');
      expect(direct, isA<B2buaPickup>(), reason: 'directed needs no group');

      router.activity.answered('call-1', null, pickupCallId: 'call-2');
      expect(
          ((await routeAs('**101', user: 'carol', callId: 'call-3'))!
                  as B2buaReject)
              .statusCode,
          404,
          reason: 'answered calls are not ringing');
    });

    B2buaTransferRequest refer(String to, {String callId = 'call-1'}) =>
        B2buaTransferRequest(
          aCallId: callId,
          referTo: NameAddr.parse('<sip:$to@$_domain>'),
          fromCaller: false,
          refer: _invite(to: to).message as SipRequest,
        );

    test('bob parks alice in 701; carol retrieves her', () async {
      final toBob = (await routeAs('101'))! as B2buaRoute;
      router.activity.answered('call-1', toBob);

      expect(await router.onRefer(refer('701')), isA<B2buaPark>());
      expect(router.activity.parked('call-1'),
          (slot: '701', parker: ExtensionNumber('101')));
      expect(router.activity.parkedAt('701'), 'call-1');
      expect(router.activity.isInCall(ExtensionNumber('101')), isFalse);

      final retrieve = await routeAs('701', user: 'carol', callId: 'call-3');
      expect(retrieve,
          isA<B2buaRetrieve>().having((r) => r.aCallId, 'call', 'call-1'));
      expect(
        router.activity.transferred('call-1',
            callerReplaced: false, retrieveCallId: 'call-3'),
        ExtensionNumber('102'),
      );
      expect(router.activity.parkedAt('701'), isNull);
      expect(
          ((await routeAs('701', user: 'carol', callId: 'call-4'))!
                  as B2buaReject)
              .statusCode,
          404,
          reason: 'slot empty again');
    });

    test('a busy slot refuses a second park; ring back rings the parker',
        () async {
      final toBob = (await routeAs('101'))! as B2buaRoute;
      router.activity.answered('call-1', toBob);
      await router.onRefer(refer('701'));
      router.activity.parked('call-1');

      final route2 = (await routeAs('101', user: 'carol', callId: 'call-2'))!
          as B2buaRoute;
      router.activity.answered('call-2', route2);
      expect(
          ((await router.onRefer(refer('701', callId: 'call-2')))!
                  as B2buaReject)
              .statusCode,
          486);

      final back = (await router.ringBackRoute(
          'call-1', ExtensionNumber('101')))! as B2buaRoute;
      expect(back.destination, bobDevice);
      expect(back.from.toString(), '"Alice" <sip:100@$_domain>',
          reason: 'bob sees who waits');
      expect(
        router.activity
            .transferred('call-1', callerReplaced: false, target: back),
        ExtensionNumber('101'),
      );
    });
  });

  group('tenants on shared trunks (Teams hosting)', () {
    const teamsIp = '52.112.0.10';
    final zesco = TenantId('zesco');
    final acme = TenantId('acme');

    setUp(() async {
      await store.trunks.put(Trunk(
        id: TrunkId('teams'),
        host: teamsIp,
        fqdnContact: true,
        userPhone: true,
        dialOut: true,
      ));
      for (final (t, did) in [
        (zesco, '+260211000500'),
        (acme, '+260211000600')
      ]) {
        await store.tenants.put(Tenant(id: t));
        await store.tenant(t).inboundRoutes.put(
            InboundRoute(number: E164Number(did), trunk: TrunkId('teams')));
      }
      await store.tenant(zesco).inboundRoutes.put(InboundRoute(
          number: E164Number('+260211000501'), target: ExtensionNumber('100')));
      buildRouter(const {
        TransportProtocol.udp
      }, {
        zesco: DialplanConfig(outboundRules: [
          OutboundRule(pattern: DialPattern('_+.'), trunk: TrunkId('carrier')),
        ]),
      });
    });

    test("a carrier DID reaches its tenant's Teams, named by its FQDN",
        () async {
      final route = (await router.route(_invite(
        to: '260211000500',
        fromUser: '+260977000001',
        fromHost: _carrierIp,
        source: _ep(_carrierIp, 5080),
      )))! as B2buaRoute;

      expect(route.destination.address, InternetAddress(teamsIp));
      expect(route.requestUri.user, '+260211000500');
      expect('${route.contact}',
          '<sip:pbx@zesco.sbc1.example.com:5061;transport=tls>');
      expect(route.from?.uri.host, 'zesco.sbc1.example.com');
      expect(route.from?.uri.user, '+260977000001');
      expect(events.whereType<CallStarted>().single.tenant, zesco);
    });

    test("Teams calls are the tenant's whose FQDN they address", () async {
      Future<B2buaRouteResult?> fromTeams(String host, {String id = 't1'}) =>
          router.route(_invite(
            to: '+260977123456',
            fromUser: '+260211000500',
            fromHost: host,
            toHost: host,
            callId: id,
            source: _ep(teamsIp, 5061),
          ));

      final out = (await fromTeams('zesco.sbc1.example.com'))! as B2buaRoute;
      expect(out.destination.address, InternetAddress(_carrierIp));
      expect(out.contact, isNull, reason: 'the carrier is not Teams');
      expect(out.from?.uri.user, '+260211000500');
      expect(events.whereType<CallStarted>().last.tenant, zesco);

      // acme's dial plan has no outbound rules; unknown FQDNs are refused.
      expect((await fromTeams('ACME.sbc1.example.com', id: 't2'))!,
          isA<B2buaReject>().having((r) => r.statusCode, 'status', 404));
      expect((await fromTeams('nobody.sbc1.example.com', id: 't3'))!,
          isA<B2buaReject>().having((r) => r.statusCode, 'status', 404));
      // Refused calls are still recorded, in their tenant; an unknown
      // FQDN is nobody's call.
      expect(
          events.whereType<CallStarted>().map((e) => e.tenant), [zesco, acme]);
    });

    test("a tenant's DID never rings another tenant's phone", () async {
      await bind('alice', 'sip:alice@10.0.0.10:5060');
      final result = await router.route(_invite(
        to: '+260211000501',
        fromUser: '+260977000001',
        fromHost: _carrierIp,
        source: _ep(_carrierIp, 5080),
      ));
      expect(result,
          isA<B2buaReject>().having((r) => r.statusCode, 'status', 404));
      // The default tenant's own DID still rings alice.
      expect(
          await router.route(_invite(
            to: '+260211000100',
            fromUser: '+260977000001',
            fromHost: _carrierIp,
            source: _ep(_carrierIp, 5080),
            callId: 'c2',
          )),
          isA<B2buaRoute>());
    });
  });

  group('trunk callers', () {
    test('reach the DID target without authentication', () async {
      await bind('alice', 'sip:alice@10.0.0.10:5060');

      final route = (await router.route(
        _invite(
          to: '+260211000100',
          fromUser: '+260977000001',
          fromHost: _carrierIp,
          source: _ep(_carrierIp, 5080),
        ),
      ))! as B2buaRoute;

      expect(route.destination, _ep('10.0.0.10'));
      expect(route.from?.uri.toString(), 'sip:+260977000001@$_domain',
          reason: 'E.164 at the PBX domain, so a call back routes out');
      final started = events.whereType<CallStarted>().single;
      expect(started.fromTrunk, TrunkId('carrier'));
      expect(started.callerExtension, isNull);
      expect(route.to.uri.toString(), 'sip:100@$_domain');
    });

    test('a DID routed to another trunk goes out with the caller number',
        () async {
      await store.inboundRoutes.put(InboundRoute(
          number: E164Number('+260211000300'), trunk: TrunkId('secure')));
      buildRouter({TransportProtocol.udp, TransportProtocol.tls});

      final route = (await router.route(
        _invite(
          to: '260211000300',
          fromUser: '+260977000001',
          fromHost: _carrierIp,
          source: _ep(_carrierIp, 5080),
        ),
      ))! as B2buaRoute;

      expect(route.requestUri.user, '+260211000300');
      expect(route.destination.address, InternetAddress('198.51.100.9'));
      expect(route.from?.uri.user, '+260977000001',
          reason: "the caller's number, not the trunk's default");
      expect(events.whereType<CallStarted>().single.toTrunk, TrunkId('secure'));
    });

    test('a request that only claims to be from the carrier is challenged',
        () async {
      final result = await router.route(
        _invite(to: '+260211000100', fromHost: _carrierIp),
      );

      expect((result! as B2buaReject).statusCode, 407);
    });
  });
}

extension on Endpoint {
  Endpoint copyWith(TransportProtocol protocol) =>
      Endpoint(address: address, port: port, protocol: protocol);
}
