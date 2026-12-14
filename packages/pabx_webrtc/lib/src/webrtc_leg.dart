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

  /// The PBX's ICE credentials toward the party (in the SDP it gets); new
  /// ones after the party restarts ICE.
  ({String ufrag, String pwd}) ice;

  /// ICE restarts the party asked for (a new `a=ice-ufrag` in its SDP).
  int iceRestarts = 0;
  String? _remoteUfrag;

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

  /// The party's `a=fingerprint` and `a=ice-ufrag` from its (latest) SDP.
  /// With ICE, DTLS waits for a valid check. A ufrag that changed is an
  /// ICE restart (RFC 8445 §9): the PBX takes new credentials too, and
  /// media stays on the selected pair until a check picks another.
  void remote({String? fingerprint, String? iceUfrag}) {
    _fingerprint = fingerprint;
    _iceRequired = iceUfrag != null;
    final before = _remoteUfrag;
    if (before != null && iceUfrag != null && iceUfrag != before) {
      ice = mt.Stun.newCredentials();
      iceRestarts++;
    }
    _remoteUfrag = iceUfrag;
    _dtls?.expectFingerprint(fingerprint);
  }

  bool _iceRequired = false;

  /// DTLS datagrams dropped because no ICE check had succeeded yet.
  int dtlsBeforeIce = 0;

  /// How long the selected pair may go without a valid check before the
  /// party's consent to receive media expires (RFC 7675 §5.1).
  static const consentTimeout = Duration(seconds: 30);

  /// Media to the party stopped: no valid check from the selected pair
  /// for [consentTimeout]. A new one resumes it.
  bool consentExpired = false;
  DateTime? _consentAt;
  Timer? _consentTimer;

  /// Expires consent if the selected pair has been silent too long
  /// (run every few seconds once ICE is in use).
  void checkConsent() {
    final at = _consentAt;
    if (at == null || consentExpired) return;
    if (_clock().difference(at) <= consentTimeout) return;
    consentExpired = true;
    leg.sendPaused = true;
  }

  void _onControl(Datagram dg) {
    if (mt.Stun.isStun(dg.data)) return _onStun(dg);
    // DTLS: from where ICE chose, once it has.
    final a = selectedAddress;
    if (a != null && (dg.address != a || dg.port != selectedPort)) return;
    if (a == null && _iceRequired) {
      // ICE first: an address that answered no check could be anyone's.
      dtlsBeforeIce++;
      return;
    }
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
    if (dg.address == selectedAddress && dg.port == selectedPort) {
      _consentAt = lastCheckAt;
      _consentTimer ??= Timer.periodic(
        const Duration(seconds: 5),
        (_) => checkConsent(),
      );
      if (consentExpired) {
        consentExpired = false;
        leg.sendPaused = false;
      }
    }
  }

  Map<String, Object?> toJson() => {
        'dtls': true,
        'dtlsConnected': connected,
        if (failure case final f?) 'dtlsFailure': f,
        if (_dtls?.handshakeTime case final t?)
          'dtlsHandshakeMs': t.inMilliseconds,
        'stunChecks': stunChecks,
        if (selectedAddress case final a?)
          'selected': '${a.address}:$selectedPort',
        if (stunRejected > 0) 'stunRejected': stunRejected,
        if (dtlsBeforeIce > 0) 'dtlsBeforeIce': dtlsBeforeIce,
        if (iceRestarts > 0) 'iceRestarts': iceRestarts,
        if (consentExpired) 'consentExpired': true,
        'srtpRejected': leg.srtpRejected,
      };

  void close() {
    _consentTimer?.cancel();
    _dtls?.close();
    leg
      ..onControl = null
      ..keysPending = false
      ..sendPaused = false;
  }
}
