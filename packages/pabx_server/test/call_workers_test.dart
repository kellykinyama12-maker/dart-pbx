@Tags(['loopback'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:pabx_core/pabx_core.dart';
import 'package:pabx_dialplan/pabx_dialplan.dart';
import 'package:pabx_server/pabx_server.dart';
import 'package:pabx_store/pabx_store.dart';
import 'package:sip_core/sip_core.dart';
import 'package:sip_registrar/sip_registrar.dart';
import 'package:sip_transport/sip_transport.dart';
import 'package:test/test.dart';

const _domain = 'pbx.test';

SipMessage _parse(String text) =>
    const SipParser().parse(utf8.encode(text.replaceAll('\n', '\r\n')));

String _request(String callId) => '''
BYE sip:pbx@$_domain SIP/2.0
Via: SIP/2.0/UDP 10.0.0.1:5060;branch=z9hG4bKw1-abc
From: <sip:a@$_domain>;tag=1
To: <sip:b@$_domain>;tag=2
Call-ID: $callId
CSeq: 2 BYE
Content-Length: 0

''';

String _response(String branch, String callId) => '''
SIP/2.0 200 OK
Via: SIP/2.0/UDP 10.0.0.9:5060;branch=$branch
From: <sip:a@$_domain>;tag=1
To: <sip:b@$_domain>;tag=2
Call-ID: $callId
CSeq: 1 INVITE
Content-Length: 0

''';

/// A UDP SIP peer on 127.0.0.1 that answers INVITEs (180, 200) and BYEs
/// (200), and records what it receives. Like a real UA it retransmits
/// its INVITEs and BYEs until answered and ACKs every 2xx, so a burst
/// that overflows a socket buffer only slows a call down.
final class _Peer {
  _Peer._(this.socket) {
    socket.listen((event) {
      if (event != RawSocketEvent.read) return;
      for (var dg = socket.receive(); dg != null; dg = socket.receive()) {
        final message = const SipParser().parse(dg.data);
        received.add(message);
        if (message is SipRequest) _onRequest(message, dg.port);
        if (message is SipResponse) _onResponse(message);
      }
    });
  }

  static Future<_Peer> start() async => _Peer._(
        // Not reuseAddress: Linux may give two such sockets one port.
        await RawDatagramSocket.bind(
          InternetAddress.loopbackIPv4,
          0,
          reuseAddress: false,
        ),
      );

  final RawDatagramSocket socket;
  final List<SipMessage> received = [];
  final _responses = StreamController<SipResponse>.broadcast();
  late int pbxPort;

  int get port => socket.port;

  void send(String text) => socket.send(
        utf8.encode(text.replaceAll('\n', '\r\n')),
        InternetAddress.loopbackIPv4,
        pbxPort,
      );

  void _onRequest(SipRequest req, int from) {
    switch (req.method) {
      case 'INVITE':
        _reply(req, from, 180, 'Ringing');
        _reply(req, from, 200, 'OK', sdp: true);
        // The 2xx is retransmitted until ACKed (RFC 3261 §13.3.1.4).
        final callId = req.callId!;
        _unacked[callId]?.cancel();
        var n = 0;
        _unacked[callId] = Timer.periodic(
          const Duration(milliseconds: 500),
          (t) =>
              ++n > 16 ? t.cancel() : _reply(req, from, 200, 'OK', sdp: true),
        );
      case 'ACK':
        _unacked.remove(req.callId)?.cancel();
      case 'BYE' || 'CANCEL':
        _reply(req, from, 200, 'OK');
    }
  }

  final Map<String, Timer> _unacked = {};

  void _onResponse(SipResponse r) {
    if (r.statusCode == 200 &&
        r.firstHeader('cseq')!.value().endsWith('INVITE')) {
      send(_inDialog('ACK', r, 1));
    }
    _responses.add(r);
  }

  void _reply(
    SipRequest req,
    int to,
    int code,
    String reason, {
    bool sdp = false,
  }) {
    final toHeader = req.firstHeader('to')!.value();
    final tag =
        toHeader.contains('tag=') ? '' : ';tag=p-${req.callId.hashCode}';
    final body = sdp ? _sdp(port) : '';
    final text = [
      'SIP/2.0 $code $reason',
      for (final v in req.headersOf('via')) 'Via: ${v.value()}',
      'From: ${req.firstHeader('from')!.value()}',
      'To: $toHeader$tag',
      'Call-ID: ${req.callId}',
      'CSeq: ${req.firstHeader('cseq')!.value()}',
      'Contact: <sip:peer@127.0.0.1:$port>',
      if (sdp) 'Content-Type: application/sdp',
      'Content-Length: ${body.length}',
      '',
      body,
    ].join('\r\n');
    socket.send(utf8.encode(text), InternetAddress.loopbackIPv4, to);
  }

  /// Sends [text] every 500 ms until a response with [callId] and CSeq
  /// [method] matches [until]; returns that response.
  Future<SipResponse> _transact(
    String text,
    String callId,
    String method,
    bool Function(SipResponse r) until,
  ) async {
    final done = _responses.stream.firstWhere(
      (r) =>
          r.callId == callId &&
          r.firstHeader('cseq')!.value().endsWith(method) &&
          until(r),
    );
    send(text);
    final resend = Timer.periodic(
      const Duration(milliseconds: 500),
      (_) => send(text),
    );
    try {
      return await done.timeout(const Duration(seconds: 10));
    } finally {
      resend.cancel();
    }
  }

  /// Calls [did] at the PBX with Call-ID [callId]; returns the final
  /// response to the INVITE (a 200 is ACKed).
  Future<SipResponse> call(String did, String callId) async {
    final body = _sdp(port);
    final answered = _responses.stream.firstWhere(
      (r) =>
          r.callId == callId &&
          r.statusCode >= 200 &&
          r.firstHeader('cseq')!.value().endsWith('INVITE'),
    );
    // Retransmitted until anything comes back (RFC 3261 timer A).
    await _transact(
      '''
INVITE sip:$did@127.0.0.1:$pbxPort SIP/2.0
Via: SIP/2.0/UDP 127.0.0.1:$port;branch=z9hG4bK-$callId-1;rport
Max-Forwards: 70
From: <sip:+260977000001@127.0.0.1>;tag=c-$callId
To: <sip:$did@$_domain>
Call-ID: $callId
CSeq: 1 INVITE
Contact: <sip:carrier@127.0.0.1:$port>
Content-Type: application/sdp
Content-Length: ${body.length}

$body''',
      callId,
      'INVITE',
      (_) => true,
    );
    return answered.timeout(const Duration(seconds: 10));
  }

  /// Hangs up the call [ok] answered; returns the BYE's final status.
  Future<int> hangup(SipResponse ok) async => (await _transact(
        _inDialog('BYE', ok, 2),
        ok.callId!,
        'BYE',
        (r) => r.statusCode >= 200,
      ))
          .statusCode;

  String _inDialog(String method, SipResponse ok, int cseq) => '''
$method sip:pbx@127.0.0.1:$pbxPort SIP/2.0
Via: SIP/2.0/UDP 127.0.0.1:$port;branch=z9hG4bK-${ok.callId}-$method;rport
Max-Forwards: 70
From: ${ok.firstHeader('from')!.value()}
To: ${ok.firstHeader('to')!.value()}
Call-ID: ${ok.callId}
CSeq: $cseq $method
Content-Length: 0

''';

  void close() {
    for (final t in _unacked.values) {
      t.cancel();
    }
    socket.close();
    _responses.close();
  }
}

String _sdp(int port) => [
      'v=0',
      'o=- 1 1 IN IP4 127.0.0.1',
      's=-',
      'c=IN IP4 127.0.0.1',
      't=0 0',
      'm=audio ${port + 1000} RTP/AVP 0',
      'a=rtpmap:0 PCMU/8000',
      '',
    ].join('\r\n');

Future<void> _until(bool Function() done) async {
  final deadline = DateTime.now().add(const Duration(seconds: 10));
  while (!done()) {
    if (DateTime.now().isAfter(deadline)) fail('timed out');
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

void main() {
  group('callWorkerFor', () {
    test('responses go to the worker in their branch', () {
      expect(callWorkerFor(_parse(_response('z9hG4bKw1-x', 'abc')), 4), 1);
      expect(callWorkerFor(_parse(_response('z9hG4bKw3-x', 'w0.y')), 4), 3);
    });

    test('Call-IDs the B2BUA made go to their worker', () {
      expect(callWorkerFor(_parse(_request('w2.abc')), 4), 2);
      expect(callWorkerFor(_parse(_response('z9hG4bK-x', 'w2.abc')), 4), 2);
    });

    test('other Call-IDs hash: stable, spread, ignoring bad prefixes', () {
      int of(String id) => callWorkerFor(_parse(_request(id)), 4);
      final ids = [for (var i = 0; i < 400; i++) 'call-$i@host'];
      final workers = [for (final id in ids) of(id)];
      expect([for (final id in ids) of(id)], workers);
      for (var k = 0; k < 4; k++) {
        expect(workers.where((w) => w == k).length, greaterThan(60));
      }
      // No worker 9 of 4, no number: hashed like any Call-ID.
      for (final id in ['w9.abc', 'wx.abc', 'w.abc', 'w12345.abc']) {
        expect(of(id), inInclusiveRange(0, 3));
      }
      expect(callWorkerFor(_parse(_response('z9hG4bKw7-x', 'q')), 4), of('q'));
    });
  });

  // The same calls on the main isolate and on two call workers.
  for (final workers in [0, 2]) {
    group('sipWorkers: $workers', () {
      late PabxSipStack pbx;
      late MultiSipTransport transport;
      late _Peer carrier;
      late _Peer phone;
      late List<PabxEvent> events;

      setUp(() async {
        carrier = await _Peer.start();
        phone = await _Peer.start();
        final probe =
            await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
        final port = probe.port;
        probe.close();
        final store = InMemoryPabxStore();
        await store.extensions.put(
          Extension(
            number: ExtensionNumber('100'),
            sipUser: SipUser('alice'),
            ha1: 'a' * 32,
          ),
        );
        await store.trunks.put(
          Trunk(
            id: TrunkId('carrier'),
            host: '127.0.0.1',
            callerId: E164Number('+260211000000'),
          ),
        );
        await store.inboundRoutes.put(
          InboundRoute(
            number: E164Number('+260211000100'),
            target: ExtensionNumber('100'),
          ),
        );
        final locations = InMemoryLocationService();
        await locations.upsert(
          Binding(
            aor: canonicalAor(SipUri.parse('sip:alice@$_domain')),
            contactUriKey: 'sip:alice@127.0.0.1:${phone.port}',
            contact: NameAddr.parse('<sip:alice@127.0.0.1:${phone.port}>'),
            callId: 'reg',
            cseq: 1,
            expiresAt: DateTime.now().add(const Duration(hours: 1)),
            source: Endpoint(
              address: InternetAddress.loopbackIPv4,
              port: phone.port,
              protocol: TransportProtocol.udp,
            ),
          ),
        );
        final config = PabxConfig(
          domain: _domain,
          bindAddress: '127.0.0.1',
          sipPort: port,
          sipWorkers: workers,
        );
        transport = await openSipTransports(config, baseDir: '.');
        pbx = PabxSipStack(
          config: config,
          dialplanConfig: DialplanConfig(),
          store: store,
          transport: transport,
          locations: locations,
        );
        events = [];
        pbx.events.events.listen(events.add);
        await pbx.start();
        carrier.pbxPort = phone.pbxPort = port;
      });

      tearDown(() async {
        await pbx.stop();
        await transport.close();
        carrier.close();
        phone.close();
      });

      test('concurrent calls connect and end normally', () async {
        expect(pbx.workers?.workerCount, workers == 0 ? isNull : workers);
        final ids = [for (var i = 0; i < 12; i++) 'wk-call-$i'];
        final oks = await Future.wait([
          for (final id in ids) carrier.call('+260211000100', id),
        ]);
        expect(oks.map((r) => r.statusCode), everyElement(200));

        final bLegIds = {
          for (final m in phone.received)
            if (m is SipRequest && m.method == 'INVITE') m.callId!,
        };
        expect(bLegIds, hasLength(ids.length));
        if (workers > 0) {
          // B legs carry their worker; each A leg's hash picked it.
          final prefixes = {for (final id in bLegIds) id.substring(0, 3)};
          expect(prefixes, {
            for (final id in ids)
              'w${callWorkerFor(_parse(_request(id)), workers)}.',
          });
          expect(prefixes, {'w0.', 'w1.'});
        }

        await _until(() => pbx.activeCalls == ids.length);
        expect(
          await Future.wait([for (final ok in oks) carrier.hangup(ok)]),
          everyElement(200),
        );
        await _until(
          () => events.whereType<CallEnded>().length == ids.length,
        );
        expect(events.whereType<CallStarted>(), hasLength(ids.length));
        expect(events.whereType<CallAnswered>(), hasLength(ids.length));
        expect(
          events.whereType<CallEnded>().map((e) => e.disposition),
          everyElement(CallDisposition.answered),
        );
        await _until(() => pbx.activeCalls == 0);
      });

      test('hangup reaches the call wherever it runs', () async {
        final ok = await carrier.call('+260211000100', 'wk-hangup');
        await _until(() => pbx.activeCalls == 1);

        await pbx.hangup('wk-hangup');

        await _until(() => events.whereType<CallEnded>().isNotEmpty);
        await _until(
          () => carrier.received.any(
            (m) =>
                m is SipRequest && m.method == 'BYE' && m.callId == ok.callId,
          ),
        );
        await _until(
          () => phone.received.any(
            (m) => m is SipRequest && m.method == 'BYE',
          ),
        );
      });
    });
  }
}
