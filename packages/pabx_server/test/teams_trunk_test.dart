@Tags(['loopback'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:pabx_core/pabx_core.dart';
import 'package:pabx_dialplan/pabx_dialplan.dart';
import 'package:pabx_server/pabx_server.dart';
import 'package:pabx_store/pabx_store.dart';
import 'package:sip_auth/sip_auth.dart';
import 'package:sip_core/sip_core.dart';
import 'package:sip_registrar/sip_registrar.dart';
import 'package:sip_transport/sip_transport.dart';
import 'package:test/test.dart';

const _domain = 'pbx.test';
const _fqdn = 'sbc.example.com';
const _fixtures = 'test/fixtures';
const _offer = 'v=0\r\no=teams 1 1 IN IP4 127.0.0.1\r\ns=-\r\n'
    'c=IN IP4 127.0.0.1\r\nt=0 0\r\n'
    'm=audio 50000 RTP/SAVP 0\r\na=rtpmap:0 PCMU/8000\r\n'
    'a=crypto:1 AES_CM_128_HMAC_SHA1_80 '
    'inline:WVNfX19zZW1jdGwgKCkgewkyMjA7fQp9CnVubGVz|2^31\r\n';

/// Microsoft Teams' SIP proxy, simulated: a TLS server that asks for the
/// SBC's certificate and records what arrives on each connection.
final class _FakeTeams {
  _FakeTeams._(this._server) {
    _server.listen(_accept);
  }

  static Future<_FakeTeams> bind() async => _FakeTeams._(
        await SecureServerSocket.bind(
          InternetAddress.loopbackIPv4,
          0,
          SecurityContext()
            ..useCertificateChain('$_fixtures/server_cert.pem')
            ..usePrivateKey('$_fixtures/server_key.pem')
            ..setTrustedCertificates('$_fixtures/server_cert.pem'),
          requestClientCertificate: true,
        ),
      );

  final SecureServerSocket _server;
  final _rx = StreamController<(SecureSocket, SipMessage)>.broadcast();
  final clientCertificates = <X509Certificate?>[];

  int get port => _server.port;
  Stream<(SecureSocket, SipMessage)> get messages => _rx.stream;

  void _accept(SecureSocket socket) {
    clientCertificates.add(socket.peerCertificate);
    var buffer = <int>[];
    socket.listen((data) {
      buffer = [...buffer, ...data];
      while (true) {
        final text = latin1.decode(buffer);
        final end = text.indexOf('\r\n\r\n');
        if (end < 0) return;
        final length = int.parse(
          RegExp(r'content-length:\s*(\d+)', caseSensitive: false)
                  .firstMatch(text.substring(0, end))
                  ?.group(1) ??
              '0',
        );
        final total = end + 4 + length;
        if (buffer.length < total) return;
        final msg = const SipParser().parse(
          Uint8List.fromList(buffer.sublist(0, total)),
        );
        buffer = buffer.sublist(total);
        _rx.add((socket, msg));
      }
    });
  }

  Future<void> close() async {
    await _server.close();
    await _rx.close();
  }
}

/// A response to [req] with [extra] header lines.
String _reply(SipRequest req, int code, String reason,
    {String extra = '', String body = ''}) {
  final wire = StringBuffer('SIP/2.0 $code $reason\r\n');
  for (final h in ['via', 'from', 'to', 'call-id', 'cseq']) {
    for (final v in req.headersOf(h)) {
      wire.write('$h: ${v.value()}\r\n');
    }
  }
  wire
    ..write(extra)
    ..write('Content-Length: ${utf8.encode(body).length}\r\n\r\n$body');
  return '$wire';
}

void main() {
  late _FakeTeams teams;
  late MultiSipTransport transport;
  late PabxSipStack pbx;
  late RawDatagramSocket phone;
  late RawDatagramSocket carrier;
  late int tlsPort;
  final zesco = TenantId('zesco');

  setUp(() async {
    teams = await _FakeTeams.bind();
    phone = await RawDatagramSocket.bind(InternetAddress('127.0.0.2'), 0);
    carrier = await RawDatagramSocket.bind(InternetAddress('127.0.0.3'), 0);
    final store = InMemoryPabxStore();
    // A hosted customer: its DID comes from the shared carrier and goes
    // to its Teams; its Teams users call out through the carrier.
    await store.trunks.put(
        Trunk(id: TrunkId('carrier'), host: '127.0.0.3', port: carrier.port));
    await store.tenants.put(Tenant(id: zesco, name: 'ZESCO'));
    await store.tenant(zesco).inboundRoutes.put(InboundRoute(
        number: E164Number('+260211000500'), trunk: TrunkId('teams')));
    await store.extensions.put(
      Extension(
        number: ExtensionNumber('100'),
        sipUser: SipUser('alice'),
        ha1: computeHa1(
          algorithm: DigestAlgorithm.md5,
          username: 'alice',
          realm: _domain,
          password: 'pw',
        ),
      ),
    );
    await store.inboundRoutes.put(
      InboundRoute(
        number: E164Number('+260211000100'),
        target: ExtensionNumber('100'),
      ),
    );
    await store.trunks.put(
      Trunk.fromJson({
        'id': 'teams',
        'type': 'teams',
        'host': 'localhost',
        'failoverHosts': <String>[],
        'port': teams.port,
        // Teams connects from 127.0.0.1; the phone lives on 127.0.0.2.
        'sourceSubnets': ['127.0.0.1/32'],
        'contactHost': _fqdn,
      }),
    );
    final udp = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
    final udpPort = udp.port;
    udp.close();
    final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    tlsPort = probe.port;
    await probe.close();
    final config = PabxConfig(
      domain: _domain,
      bindAddress: '127.0.0.1',
      tenantBaseDomain: _fqdn,
      listeners: [
        SipListener(transport: SipTransportKind.udp, port: udpPort),
        SipListener(
          transport: SipTransportKind.tls,
          port: tlsPort,
          certificate: 'server_cert.pem',
          privateKey: 'server_key.pem',
        ),
      ],
    );
    transport = await openSipTransports(
      config,
      baseDir: _fixtures,
      trustedCertificates: ['server_cert.pem'],
    );
    pbx = PabxSipStack(
      config: config,
      dialplanConfig: DialplanConfig(
        outboundRules: [
          OutboundRule(pattern: DialPattern('_+.'), trunk: TrunkId('teams')),
        ],
      ),
      tenantDialplans: {
        zesco: DialplanConfig(outboundRules: [
          OutboundRule(pattern: DialPattern('_+.'), trunk: TrunkId('carrier')),
        ]),
      },
      store: store,
      transport: transport,
      // Keeps the name, so TLS checks the certificate against it.
      resolveHost: (host) async => host == 'localhost'
          ? (await InternetAddress.lookup(
              'localhost',
              type: InternetAddressType.IPv4,
            ))
              .first
          : InternetAddress.tryParse(host),
    );
  });

  tearDown(() async {
    await pbx.stop();
    await transport.close();
    await teams.close();
    phone.close();
    carrier.close();
  });

  test('pings Teams over TLS with its certificate and FQDN Contact', () async {
    final options = teams.messages
        .firstWhere((m) => m.$2 is SipRequest)
        .timeout(const Duration(seconds: 10));
    await pbx.start();

    final (socket, msg) = await options;
    final req = msg as SipRequest;
    expect(req.method, 'OPTIONS');
    expect(teams.clientCertificates.single?.subject, contains('localhost'),
        reason: 'the SBC presents its certificate');
    expect(req.parseContacts().single.toString(),
        '<sip:pbx@$_fqdn:$tlsPort;transport=tls>');
    expect(req.parseFrom().uri.host, _fqdn);
    socket.write(_reply(req, 200, 'OK'));
    await Future<void>.delayed(const Duration(milliseconds: 200));
    final trunk = (await pbx.store.trunks.byId(TrunkId('teams')))!;
    expect(pbx.trunks.isUp(trunk, 'localhost'), isTrue);
  });

  test('any TLS peer gets the FQDN Contact with the TLS port', () {
    Endpoint at(String ip, TransportProtocol p) =>
        Endpoint(address: InternetAddress(ip), port: 40000, protocol: p);
    final fallback = NameAddr.parse('<sip:pbx@203.0.113.10:5060>');

    expect(
      pbx
          .contactFor(at('198.51.100.7', TransportProtocol.tls), fallback)
          .toString(),
      '<sip:pbx@$_domain:$tlsPort;transport=tls>',
    );
    expect(
      pbx.contactFor(at('198.51.100.7', TransportProtocol.udp), fallback),
      fallback,
    );
  });

  test('takes calls from Teams and answers with the FQDN, without REFER',
      () async {
    await pbx.start();
    final phoneRx = StreamController<SipMessage>.broadcast();
    phone.listen((e) {
      final dg = e == RawSocketEvent.read ? phone.receive() : null;
      if (dg != null) phoneRx.add(const SipParser().parse(dg.data));
    });
    final udp = transport.localEndpoint;
    await pbx.locations.upsert(
      Binding(
        aor: 'sip:alice@$_domain',
        contactUriKey: 'sip:alice@127.0.0.2:${phone.port}',
        contact: NameAddr.parse('<sip:alice@127.0.0.2:${phone.port}>'),
        callId: 'reg-1',
        cseq: 1,
        expiresAt: DateTime.now().add(const Duration(minutes: 5)),
        source: Endpoint(
          address: InternetAddress('127.0.0.2'),
          port: phone.port,
          protocol: TransportProtocol.udp,
        ),
      ),
    );
    // The phone answers whatever rings it.
    phoneRx.stream.where((m) => m is SipRequest).listen((m) {
      final req = m as SipRequest;
      if (req.method != 'INVITE') return;
      final to = req.firstHeader('to')!.value();
      final answer = _reply(
        req,
        200,
        'OK',
        extra: 'Contact: <sip:alice@127.0.0.2:${phone.port}>\r\n'
            'Content-Type: application/sdp\r\n',
        body: _offer,
      ).replaceFirst('to: $to', 'to: $to;tag=phone');
      phone.send(utf8.encode(answer), InternetAddress.loopbackIPv4, udp.port);
    });

    final socket = await SecureSocket.connect(
      'localhost',
      tlsPort,
      context: SecurityContext()
        ..setTrustedCertificates('$_fixtures/server_cert.pem'),
    );
    addTearDown(socket.close);
    final rx = StringBuffer();
    final ok = Completer<SipResponse>();
    socket.listen((data) {
      rx.write(utf8.decode(data));
      final text = '$rx';
      final at = text.indexOf('SIP/2.0 200');
      final end = at < 0 ? -1 : text.indexOf('\r\n\r\n', at);
      if (end < 0 || ok.isCompleted) return;
      final length = int.parse(
        RegExp(r'content-length:\s*(\d+)', caseSensitive: false)
                .firstMatch(text.substring(at, end))
                ?.group(1) ??
            '0',
      );
      if (text.length < end + 4 + length) return;
      ok.complete(
        const SipParser().parse(
          Uint8List.fromList(
            utf8.encode(text.substring(at, end + 4 + length)),
          ),
        ) as SipResponse,
      );
    });
    final local = socket.port;
    socket.write(
      'INVITE sip:+260211000100@$_fqdn:$tlsPort;user=phone;transport=tls '
      'SIP/2.0\r\n'
      'Via: SIP/2.0/TLS 127.0.0.1:$local;branch=z9hG4bK-teams-1\r\n'
      'Max-Forwards: 70\r\n'
      'From: <sip:+15550100@sip.pstnhub.microsoft.com;user=phone>;tag=ms\r\n'
      'To: <sip:+260211000100@$_fqdn;user=phone>\r\n'
      'Call-ID: teams-call-1\r\n'
      'CSeq: 1 INVITE\r\n'
      'Contact: <sip:sip.pstnhub.microsoft.com:$local;transport=tls>\r\n'
      'Content-Type: application/sdp\r\n'
      'Content-Length: ${utf8.encode(_offer).length}\r\n\r\n$_offer',
    );

    final answer = await ok.future.timeout(const Duration(seconds: 10));
    expect(answer.parseContacts().single.uri.host, _fqdn);
    expect(answer.parseContacts().single.uri.transport, 'tls');
    final allow = answer.firstHeader('allow')!.value();
    expect(allow, contains('INVITE'));
    expect(allow, isNot(contains('REFER')));
    expect('$rx', isNot(contains('407')), reason: 'Teams is trusted');
  });

  test('calls Teams over TLS; its 183 early media reaches the phone', () async {
    SipRequest? toTeams;
    teams.messages.listen((m) {
      final (socket, msg) = m;
      if (msg is! SipRequest) return;
      switch (msg.method) {
        case 'OPTIONS':
          socket.write(_reply(msg, 200, 'OK'));
        case 'INVITE':
          toTeams = msg;
          final to = msg.firstHeader('to')!.value();
          String withTag(String r) =>
              r.replaceFirst('to: $to', 'to: $to;tag=teams');
          const contact = 'Contact: <sip:sip.pstnhub.microsoft.com;'
              'transport=tls>\r\nContent-Type: application/sdp\r\n';
          final early = _offer.replaceAll('50000', '50002');
          socket.write(withTag(_reply(msg, 183, 'Session Progress',
              extra: contact, body: early)));
          Future<void>.delayed(const Duration(milliseconds: 300), () {
            socket.write(
                withTag(_reply(msg, 200, 'OK', extra: contact, body: early)));
          });
      }
    });
    await pbx.start();

    final responses = StreamController<SipResponse>.broadcast();
    phone.listen((e) {
      final dg = e == RawSocketEvent.read ? phone.receive() : null;
      if (dg == null) return;
      final msg = const SipParser().parse(dg.data);
      if (msg is SipResponse) responses.add(msg);
    });
    final pbxUdp = transport.localEndpoint.port;
    String invite(int cseq, {String auth = ''}) =>
        'INVITE sip:+15550100@$_domain SIP/2.0\r\n'
        'Via: SIP/2.0/UDP 127.0.0.2:${phone.port};branch=z9hG4bK-out-$cseq\r\n'
        'Max-Forwards: 70\r\n'
        'From: <sip:alice@$_domain>;tag=alice\r\n'
        'To: <sip:+15550100@$_domain>\r\n'
        'Call-ID: out-1\r\n'
        'CSeq: $cseq INVITE\r\n'
        'Contact: <sip:alice@127.0.0.2:${phone.port}>\r\n'
        '$auth'
        'Content-Type: application/sdp\r\n'
        'Content-Length: ${utf8.encode(_offer).length}\r\n\r\n$_offer';
    void send(String wire) =>
        phone.send(utf8.encode(wire), InternetAddress.loopbackIPv4, pbxUdp);

    final challenged = responses.stream.firstWhere((r) => r.statusCode == 407);
    send(invite(1));
    final challenge = AuthHeader.parse(
      (await challenged.timeout(const Duration(seconds: 5)))
          .firstHeader('proxy-authenticate')!
          .value(),
    );
    final credentials = DigestResponder().answer(
      challenge: challenge,
      method: 'INVITE',
      digestUri: 'sip:+15550100@$_domain',
      username: 'alice',
      password: 'pw',
    );
    final got = <SipResponse>[];
    final answered = responses.stream
        .where((r) => r.parseCSeq().sequence == 2)
        .map((r) => got..add(r))
        .firstWhere((_) => got.last.statusCode == 200);
    send(invite(2, auth: 'Proxy-Authorization: $credentials\r\n'));
    await answered.timeout(const Duration(seconds: 10));

    final atTeams = (await teams.messages
            .map((m) => m.$2)
            .firstWhere((m) => m is SipRequest && m.method == 'ACK')
            .timeout(const Duration(seconds: 5)))
        .callId;
    expect(atTeams, isNotNull, reason: 'the PBX ACKed Teams\' 200');
    final early = got.firstWhere((r) => r.statusCode == 183);
    expect(utf8.decode(early.bodyBytes()), contains('m=audio 50002'),
        reason: 'early media SDP relayed (direct media)');
    expect(got.map((r) => r.statusCode), containsAllInOrder([183, 200]));
    expect(teams.clientCertificates, isNotEmpty);

    final req = toTeams!;
    expect(
        req.requestUri,
        'sip:+15550100@localhost:${teams.port};'
        'transport=tls;user=phone');
    expect(req.parseContacts().single.toString(),
        '<sip:pbx@$_fqdn:$tlsPort;transport=tls>');
    expect(req.parseFrom().uri.host, _fqdn);
    expect(req.firstHeader('allow')!.value(), isNot(contains('REFER')));
  });

  group('a hosted tenant (derived trunk ${'zesco.$_fqdn'})', () {
    /// What the carrier receives, decoded; it answers INVITEs with 200.
    StreamController<SipMessage> carrierAnswers() {
      final rx = StreamController<SipMessage>.broadcast();
      carrier.listen((e) {
        final dg = e == RawSocketEvent.read ? carrier.receive() : null;
        if (dg == null) return;
        final msg = const SipParser().parse(dg.data);
        rx.add(msg);
        if (msg is SipRequest && msg.method == 'INVITE') {
          final to = msg.firstHeader('to')!.value();
          carrier.send(
            utf8.encode(_reply(
              msg,
              200,
              'OK',
              extra: 'Contact: <sip:c@127.0.0.3:${carrier.port}>\r\n'
                  'Content-Type: application/sdp\r\n',
              body: _offer.replaceAll('RTP/SAVP', 'RTP/AVP'),
            ).replaceFirst('to: $to', 'to: $to;tag=carrier')),
            dg.address,
            dg.port,
          );
        }
      });
      return rx;
    }

    test("the carrier's DID reaches its Teams, named by its FQDN", () async {
      final invite = Completer<SipRequest>();
      teams.messages.listen((m) {
        final (socket, msg) = m;
        if (msg is! SipRequest) return;
        if (msg.method == 'OPTIONS') socket.write(_reply(msg, 200, 'OK'));
        if (msg.method == 'INVITE' && !invite.isCompleted) {
          invite.complete(msg);
        }
      });
      await pbx.start();
      final udp = transport.localEndpoint.port;
      carrier.send(
        utf8.encode(
          'INVITE sip:260211000500@127.0.0.1:$udp SIP/2.0\r\n'
          'Via: SIP/2.0/UDP 127.0.0.3:${carrier.port};branch=z9hG4bK-c1\r\n'
          'Max-Forwards: 70\r\n'
          'From: <sip:+260977000001@127.0.0.3>;tag=c\r\n'
          'To: <sip:260211000500@127.0.0.1>\r\n'
          'Call-ID: carrier-1\r\n'
          'CSeq: 1 INVITE\r\n'
          'Contact: <sip:c@127.0.0.3:${carrier.port}>\r\n'
          'Content-Type: application/sdp\r\n'
          'Content-Length: ${utf8.encode(_offer).length}\r\n\r\n$_offer',
        ),
        InternetAddress.loopbackIPv4,
        udp,
      );

      final req = await invite.future.timeout(const Duration(seconds: 10));
      expect(req.requestUri, startsWith('sip:+260211000500@localhost:'));
      expect(req.parseContacts().single.toString(),
          '<sip:pbx@zesco.$_fqdn:$tlsPort;transport=tls>',
          reason: 'how Microsoft finds the customer tenant');
      expect(req.parseFrom().uri.host, 'zesco.$_fqdn');
      expect(req.parseFrom().uri.user, '+260977000001');
    });

    test("its Teams users call out through the carrier; the answer names it",
        () async {
      final atCarrier = carrierAnswers();
      await pbx.start();
      final socket = await SecureSocket.connect(
        'localhost',
        tlsPort,
        context: SecurityContext()
          ..setTrustedCertificates('$_fixtures/server_cert.pem'),
      );
      addTearDown(socket.close);
      final rx = StringBuffer();
      final ok = Completer<String>();
      socket.listen((data) {
        rx.write(utf8.decode(data));
        final text = '$rx';
        final at = text.indexOf('SIP/2.0 200');
        if (at >= 0 && text.indexOf('\r\n\r\n', at) > 0 && !ok.isCompleted) {
          ok.complete(text.substring(at, text.indexOf('\r\n\r\n', at)));
        }
      });
      final carrierInvite = atCarrier.stream
          .firstWhere((m) => m is SipRequest && m.method == 'INVITE');
      final local = socket.port;
      socket.write(
        'INVITE sip:+260977123456@zesco.$_fqdn:$tlsPort;user=phone;'
        'transport=tls SIP/2.0\r\n'
        'Via: SIP/2.0/TLS 127.0.0.1:$local;branch=z9hG4bK-teams-2\r\n'
        'Max-Forwards: 70\r\n'
        'From: <sip:+260211000500@sip.pstnhub.microsoft.com;user=phone>'
        ';tag=ms\r\n'
        'To: <sip:+260977123456@zesco.$_fqdn;user=phone>\r\n'
        'Call-ID: teams-out-1\r\n'
        'CSeq: 1 INVITE\r\n'
        'Contact: <sip:sip.pstnhub.microsoft.com:$local;transport=tls>\r\n'
        'Content-Type: application/sdp\r\n'
        'Content-Length: ${utf8.encode(_offer).length}\r\n\r\n$_offer',
      );

      final out = (await carrierInvite.timeout(const Duration(seconds: 10)))
          as SipRequest;
      expect(out.requestUri, startsWith('sip:+260977123456@127.0.0.3'));
      expect(out.parseFrom().uri.user, '+260211000500');
      final head = await ok.future.timeout(const Duration(seconds: 10));
      expect(
          RegExp(r'^contact: *(.*)$', multiLine: true, caseSensitive: false)
              .firstMatch(head.replaceAll('\r', ''))![1],
          '<sip:pbx@zesco.$_fqdn:$tlsPort;transport=tls>');
    });
  });
}
