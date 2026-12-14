// WebRtcLeg against dart-webrtc's DtlsClient as the browser.
// ignore_for_file: implementation_imports
@Tags(['loopback'])
@Timeout(Duration(seconds: 60))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:pabx_rtp/pabx_rtp.dart';
import 'package:pabx_webrtc/pabx_webrtc.dart';
import 'package:pure_dart_webrtc/src/dtls/client/dtls_client.dart';
import 'package:test/test.dart';

final _lo = InternetAddress.loopbackIPv4;

Future<void> _settle([int ms = 200]) =>
    Future<void>.delayed(Duration(milliseconds: ms));

Uint8List _rtp(int seq, {int ssrc = 0x1234, int fill = 0x55}) {
  final p = ByteData(172)
    ..setUint8(0, 0x80)
    ..setUint16(2, seq)
    ..setUint32(4, seq * 160)
    ..setUint32(8, ssrc);
  return p.buffer.asUint8List()..fillRange(12, 172, fill);
}

/// A receiver report with no blocks.
Uint8List _rr(int ssrc) => (ByteData(8)
      ..setUint8(0, 0x80)
      ..setUint8(1, 201)
      ..setUint16(2, 1)
      ..setUint32(4, ssrc))
    .buffer
    .asUint8List();

/// A socket that collects what it gets.
final class _Socket {
  _Socket._(this.socket) {
    socket.listen((e) {
      if (e != RawSocketEvent.read) return;
      Datagram? d;
      while ((d = socket.receive()) != null) {
        got.add(d!);
      }
    });
  }

  static Future<_Socket> bind([int port = 0]) async =>
      _Socket._(await RawDatagramSocket.bind(_lo, port));

  final RawDatagramSocket socket;
  final got = <Datagram>[];
  int get port => socket.port;

  /// Paced: Windows refuses back-to-back sends.
  Future<void> send(Uint8List d, int port) async {
    while (socket.send(d, _lo, port) == 0) {
      await _settle(2);
    }
    await _settle(5);
  }
}

void main() {
  late RtpPortPool pool;
  late RelayLeg browserLeg;
  late RelayLeg phoneLeg;
  late WebRtcLeg webrtc;
  late _Socket phone;
  late _Socket phoneRtcp;
  final identity = DtlsIdentity();
  var base = 43000;

  setUp(() async {
    base += 100;
    pool = RtpPortPool(bindAddress: _lo, minPort: base, maxPort: base + 99);
    browserLeg = await RelayLeg.open(pool);
    phoneLeg = await RelayLeg.open(pool);
    bridgeLegs(browserLeg, phoneLeg);
    webrtc = WebRtcLeg(browserLeg, identity);
    for (;;) {
      phone = await _Socket.bind();
      try {
        phoneRtcp = await _Socket.bind(phone.port + 1);
        break;
      } on SocketException {
        phone.socket.close();
      }
    }
    phoneLeg.setTarget(MediaTarget(_lo, phone.port, phone.port + 1));
  });

  tearDown(() async {
    webrtc.close();
    await browserLeg.close();
    await phoneLeg.close();
    phone.socket.close();
    phoneRtcp.socket.close();
  });

  Uint8List check(String user, String pwd, {int id = 1}) {
    final tx = Uint8List(12)..[11] = id;
    return Stun.build(
      Stun.bindingRequest,
      tx,
      [
        (Stun.username, Uint8List.fromList(utf8.encode(user))),
        (Stun.priority, Uint8List(4)..[0] = 0x6e),
        (Stun.useCandidate, Uint8List(0)),
      ],
      key: pwd,
    );
  }

  test('ICE-lite: a valid check is answered and chooses the address', () async {
    final browser = await _Socket.bind();
    addTearDown(browser.socket.close);
    await browser.send(
      check('${webrtc.ice.ufrag}:them', webrtc.ice.pwd),
      browserLeg.rtpPort,
    );
    await browser.send(
      check('${webrtc.ice.ufrag}:them', 'wrong-password', id: 2),
      browserLeg.rtpPort,
    );
    await _settle();
    expect(browser.got, hasLength(2));
    final ok = StunMessage.parse(browser.got[0].data)!;
    expect(ok.type, Stun.bindingSuccess);
    expect(ok.verify(webrtc.ice.pwd), isTrue);
    expect(StunMessage.parse(browser.got[1].data)!.type, Stun.bindingError);
    expect(webrtc.stunChecks, 1);
    expect(webrtc.stunRejected, 1);
    expect(browserLeg.target!.rtpPort, browser.port);
    expect(browserLeg.target!.rtcpPort, browser.port, reason: 'rtcp-mux');
    expect(browserLeg.counters.packetsIn, 0, reason: 'not media');
  });

  test('DTLS-SRTP: the browser and a plain phone, RTP and RTCP both ways',
      () async {
    final browserId = DtlsIdentity();
    webrtc.remote(fingerprint: browserId.fingerprint);
    final dtls = DtlsClient(
      _lo,
      browserLeg.rtpPort,
      certificate: browserId.certificate,
      srtpProfiles: const [0x0007, 0x0001],
    );
    addTearDown(dtls.close);
    final browserGot = <Datagram>[];
    await dtls.connect().timeout(const Duration(seconds: 20));
    dtls.onApplicationDatagram = browserGot.add;
    await _settle(100);
    expect(webrtc.connected, isTrue);
    expect(dtls.srtpProfile, 0x0001, reason: 'AES-CM, not GCM');
    expect(browserLeg.keysPending, isFalse);

    // The browser's SRTP, from its own export (RFC 5764 §4.2).
    final m = dtls.exportKeyingMaterial(60);
    const suite = SrtpSuite.aesCm128HmacSha1_80;
    final out = SrtpContext(
        suite, SrtpKeyMaterial(m.sublist(0, 16), m.sublist(32, 46)));
    final into = SrtpContext(
        suite, SrtpKeyMaterial(m.sublist(16, 32), m.sublist(46, 60)));
    Future<void> fromBrowser(Uint8List d) async {
      while (dtls.socket.send(d, _lo, browserLeg.rtpPort) == 0) {
        await _settle(2);
      }
      await _settle(5);
    }

    for (var i = 1; i <= 3; i++) {
      await fromBrowser(out.protectRtp(_rtp(i)));
    }
    await fromBrowser(out.protectRtcp(_rr(0x1234)));
    for (var i = 1; i <= 3; i++) {
      await phone.send(_rtp(i, ssrc: 9, fill: 0x77), phoneLeg.rtpPort);
    }
    await phoneRtcp.send(_rr(9), phoneLeg.rtcpPort);
    await _settle();

    expect([for (final d in phone.got) d.data], [_rtp(1), _rtp(2), _rtp(3)]);
    expect([for (final d in phoneRtcp.got) d.data], [_rr(0x1234)],
        reason: 'muxed RTCP from the browser to the RTCP port');
    final media = [
      for (final d in browserGot)
        if (d.data[1] < 192 || d.data[1] > 223) into.unprotectRtp(d.data),
    ];
    expect(media, [
      for (var i = 1; i <= 3; i++) _rtp(i, ssrc: 9, fill: 0x77),
    ]);
    final rtcp = [
      for (final d in browserGot)
        if (d.data[1] >= 192 && d.data[1] <= 223) into.unprotectRtcp(d.data),
    ];
    expect(rtcp, [_rr(9)], reason: 'RTCP to the browser on its RTP port');
    expect(webrtc.toJson(), containsPair('dtlsConnected', true));
  });

  test('a certificate other than the SDP announced: no media', () async {
    webrtc.remote(fingerprint: DtlsIdentity().fingerprint);
    final dtls =
        DtlsClient(_lo, browserLeg.rtpPort, srtpProfiles: const [0x0001]);
    addTearDown(dtls.close);
    await dtls.connect().timeout(const Duration(seconds: 20));
    await _settle(100);
    expect(webrtc.connected, isFalse);
    expect(webrtc.failure, contains('a=fingerprint'));
    expect(browserLeg.keysPending, isTrue);
    await phone.send(_rtp(1), phoneLeg.rtpPort);
    await _settle();
    expect(browserLeg.counters.packetsOut, 0);
  });

  test('with ICE in the SDP, DTLS waits for a valid check', () async {
    final browserId = DtlsIdentity();
    webrtc.remote(fingerprint: browserId.fingerprint, iceUfrag: 'them');
    final dtls = DtlsClient(
      _lo,
      browserLeg.rtpPort,
      certificate: browserId.certificate,
      srtpProfiles: const [0x0001],
    );
    addTearDown(dtls.close);
    final connected = dtls.connect();
    await _settle(300);
    expect(webrtc.dtlsBeforeIce, greaterThan(0));
    expect(webrtc.connected, isFalse);
    expect(browserLeg.target, isNull, reason: 'DTLS latched nothing');

    // The check from the same socket; the ClientHello's resend completes.
    while (dtls.socket.send(check('${webrtc.ice.ufrag}:them', webrtc.ice.pwd),
            _lo, browserLeg.rtpPort) ==
        0) {
      await _settle(2);
    }
    await connected.timeout(const Duration(seconds: 20));
    await _settle(100);
    expect(webrtc.connected, isTrue);
    expect(webrtc.selectedPort, dtls.socket.port);
  });

  test('an ICE restart: new credentials, media moves with the next check',
      () async {
    webrtc.remote(iceUfrag: 'them');
    final before = webrtc.ice;
    final wifi = await _Socket.bind();
    addTearDown(wifi.socket.close);
    await wifi.send(
        check('${before.ufrag}:them', before.pwd), browserLeg.rtpPort);
    await _settle();
    expect(browserLeg.target!.rtpPort, wifi.port);

    webrtc.remote(iceUfrag: 'them'); // a re-offer for hold, say
    expect(webrtc.ice, same(before));
    webrtc.remote(iceUfrag: 'them2');
    expect(webrtc.ice.ufrag, isNot(before.ufrag));
    expect(webrtc.ice.pwd, isNot(before.pwd));
    expect(webrtc.iceRestarts, 1);
    expect(browserLeg.target!.rtpPort, wifi.port,
        reason: 'media stays until a check moves it');

    final mobile = await _Socket.bind();
    addTearDown(mobile.socket.close);
    await mobile.send(
        check('${before.ufrag}:them2', before.pwd, id: 2), browserLeg.rtpPort);
    await _settle();
    expect(StunMessage.parse(mobile.got.single.data)!.type, Stun.bindingError,
        reason: 'the old credentials are gone');
    await mobile.send(check('${webrtc.ice.ufrag}:them2', webrtc.ice.pwd, id: 3),
        browserLeg.rtpPort);
    await _settle();
    expect(browserLeg.target!.rtpPort, mobile.port);
    expect(webrtc.selectedPort, mobile.port);
  });

  test('consent expires 30 s after the last check, and comes back', () async {
    var now = DateTime(2026);
    webrtc.close();
    webrtc = WebRtcLeg(browserLeg, identity, clock: () => now);
    final browser = await _Socket.bind();
    addTearDown(browser.socket.close);
    Future<void> consent(int id) => browser.send(
          check('${webrtc.ice.ufrag}:them', webrtc.ice.pwd, id: id),
          browserLeg.rtpPort,
        );
    await consent(1);
    await _settle();
    browserLeg.keysPending = false; // as if DTLS were done; plain RTP here
    browser.got.clear();
    Future<int> media(int seq) async {
      await phone.send(_rtp(seq), phoneLeg.rtpPort);
      await _settle(50);
      final n = browser.got.length;
      browser.got.clear();
      return n;
    }

    expect(await media(1), 1);
    now = now.add(const Duration(seconds: 25));
    webrtc.checkConsent();
    expect(webrtc.consentExpired, isFalse);
    now = now.add(const Duration(seconds: 6));
    webrtc.checkConsent();
    expect(webrtc.consentExpired, isTrue);
    expect(await media(2), 0, reason: 'no media without consent');
    expect(webrtc.toJson(), containsPair('consentExpired', true));

    await consent(2);
    await _settle();
    browser.got.clear();
    expect(webrtc.consentExpired, isFalse);
    expect(await media(3), 1);
  });
}
