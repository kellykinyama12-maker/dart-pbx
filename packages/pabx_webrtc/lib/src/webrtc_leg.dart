import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:media_termination/media_termination.dart' as mt;
import 'package:pabx_rtp/pabx_rtp.dart';

export 'package:media_termination/media_termination.dart'
    show DtlsIdentity, Stun, StunMessage;

/// A WebRTC party's end of one [RelayLeg]: the PBX is its ICE-lite agent
/// (RFC 8445 §2.5) and its DTLS-SRTP server (RFC 5764).
///
/// Taking over the leg's non-media datagrams ([RelayLeg.onControl]), it
/// answers the party's Binding requests that carry [ice] credentials (the
/// source of a valid one becomes the leg's target), runs the DTLS
/// handshake, and once the party has proven it holds the certificate its
/// SDP announced ([remote] fingerprint) sets the leg's SRTP contexts from
/// the DTLS keys. Until then the leg carries no media
/// ([RelayLeg.keysPending]). RTCP is muxed on the RTP port.
///
/// `SRTP_AES128_CM_HMAC_SHA1_80` is the only profile offered, so the keys
/// go into the leg's own (synchronous) SRTP, the same as for SDES.
final class WebRtcLeg {
  WebRtcLeg(this.leg, this.identity, {DateTime Function()? clock})
      : ice = mt.Stun.newCredentials(),
        _clock = clock ?? DateTime.now {
    leg
      ..onControl = _onControl
      ..rtcpMux = true
      ..keysPending = true;
  }

  final RelayLeg leg;
  final mt.DtlsIdentity identity;
  final DateTime Function() _clock;

  /// The PBX's ICE credentials toward the party (in the SDP it gets).
  final ({String ufrag, String pwd}) ice;

  String? _fingerprint;
  mt.DtlsSrtpEndpoint? _dtls;

  /// Where the party's last valid check came from.
  InternetAddress? selectedAddress;
  int? selectedPort;
  DateTime? lastCheckAt;
  int stunChecks = 0;
  int stunRejected = 0;

  /// The DTLS-SRTP keys are set: media flows.
  bool get connected => _dtls?.connected ?? false;

  /// Why DTLS failed, if it did.
  String? get failure => _dtls?.failure;

  /// The party's `a=fingerprint` from its (latest) SDP.
  void remote({String? fingerprint}) {
    _fingerprint = fingerprint;
    _dtls?.expectFingerprint(fingerprint);
  }

  void _onControl(Datagram dg) {
    if (mt.Stun.isStun(dg.data)) return _onStun(dg);
    // DTLS: from where ICE chose, once it has.
    final a = selectedAddress;
    if (a != null && (dg.address != a || dg.port != selectedPort)) return;
    var dtls = _dtls;
    if (dtls == null || (dtls.failed && _isClientHello(dg.data))) {
      // A failed attempt (someone else first, say) doesn't lock the
      // party out: a new ClientHello starts over.
      dtls?.close();
      dtls = _dtls = _endpoint();
    }
    // Without ICE the handshake's source is where the party is.
    if (a == null && leg.keysPending) leg.latchTo(dg.address, dg.port);
    unawaited(dtls.handleDtls(dg.data));
  }

  static bool _isClientHello(Uint8List d) =>
      d.length > 13 && d[0] == 22 && d[3] == 0 && d[4] == 0 && d[13] == 1;

  mt.DtlsSrtpEndpoint _endpoint() {
    final dtls = mt.DtlsSrtpEndpoint(
      identity,
      (bytes) {
        final t = leg.target;
        if (t != null) leg.sendControl(bytes, t.address, t.rtpPort);
      },
      srtpProfiles: const [mt.SrtpProfile.aes128CmHmacSha1_80],
    )..expectFingerprint(_fingerprint);
    dtls.onConnected = () {
      final k = dtls.keys!;
      leg
        ..srtpOut = SrtpContext(
          SrtpSuite.aesCm128HmacSha1_80,
          SrtpKeyMaterial(k.localKey, k.localSalt),
        )
        ..srtpIn = SrtpContext(
          SrtpSuite.aesCm128HmacSha1_80,
          SrtpKeyMaterial(k.remoteKey, k.remoteSalt),
        )
        ..keysPending = false;
    };
    return dtls;
  }

  void _onStun(Datagram dg) {
    final msg = mt.StunMessage.parse(dg.data);
    if (msg == null || msg.type != mt.Stun.bindingRequest) return;
    final user = msg.username;
    if (user == null ||
        !user.startsWith('${ice.ufrag}:') ||
        !msg.verify(ice.pwd)) {
      stunRejected++;
      leg.sendControl(
        mt.Stun.build(mt.Stun.bindingError, msg.transactionId, [
          (
            mt.Stun.errorCode,
            Uint8List.fromList([0, 0, 4, 1, ...'Unauthorized'.codeUnits]),
          ),
        ]),
        dg.address,
        dg.port,
      );
      return;
    }
    leg.sendControl(
      mt.Stun.build(
        mt.Stun.bindingSuccess,
        msg.transactionId,
        [
          (
            mt.Stun.xorMappedAddress,
            mt.Stun.xorAddress(dg.address, dg.port, msg.transactionId),
          ),
        ],
        key: ice.pwd,
      ),
      dg.address,
      dg.port,
    );
    stunChecks++;
    lastCheckAt = _clock();
    // The first valid check, or the one the controlling party nominates,
    // decides where its media goes.
    if (selectedAddress == null || msg.has(mt.Stun.useCandidate)) {
      selectedAddress = dg.address;
      selectedPort = dg.port;
      leg.latchTo(dg.address, dg.port);
    }
  }

  Map<String, Object?> toJson() => {
        'dtls': true,
        'dtlsConnected': connected,
        if (failure case final f?) 'dtlsFailure': f,
        if (_dtls?.handshakeTime case final t?)
          'dtlsHandshakeMs': t.inMilliseconds,
        'stunChecks': stunChecks,
        if (stunRejected > 0) 'stunRejected': stunRejected,
        'srtpRejected': leg.srtpRejected,
      };

  void close() {
    _dtls?.close();
    leg
      ..onControl = null
      ..keysPending = false;
  }
}
