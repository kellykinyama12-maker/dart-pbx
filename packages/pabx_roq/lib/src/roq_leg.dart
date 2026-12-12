import 'dart:io';
import 'dart:typed_data';

import 'package:dart_quiche/dart_quiche.dart' as q;
import 'package:dart_quiche/roq.dart';
import 'package:pabx_rtp/pabx_rtp.dart';

/// The certificate the PBX serves RoQ with: self-signed, announced in the
/// SDP as `a=fingerprint` (RFC 8122), which the party pins, as for
/// DTLS-SRTP.
final class RoqIdentity {
  RoqIdentity([q.EcdsaCert? certificate])
      : certificate = certificate ?? q.generateSelfSignedP256Cert();

  final q.EcdsaCert certificate;

  /// `sha-256 AB:CD:...`, for `a=fingerprint:`.
  late final String fingerprint = roqFingerprint(certificate);
}

/// A RoQ party's end of one [RelayLeg] (draft-ietf-avtcore-rtp-over-quic-
/// 14): the PBX is the QUIC server (`a=setup:passive`) on the leg's RTP
/// port, which carries nothing else ([RelayLeg.controlAll]).
///
/// RTP and RTCP of the leg's one RTP session share flow [flowId] (RTCP
/// told apart by its packet type, RFC 5761). Media goes out in QUIC
/// DATAGRAMs; the party may send in DATAGRAMs or on unidirectional
/// streams. The first client to complete the handshake owns the leg (as
/// latching symmetric RTP would), and the leg follows it to a new address
/// (connection migration). Until the handshake, no media flows.
final class RoqLeg {
  RoqLeg(this.leg, this.identity, {this.flowId = 0}) {
    session = RoqSession.server(
      certificate: identity.certificate,
      send: leg.sendControl,
    )
      ..onPacket = _onPacket
      ..onConnected = (() => connects++)
      ..onPathChange = (_, __, state) {
        if (state == RoqPathState.validated) migrations++;
      };
    leg
      ..onControl = _onDatagram
      ..controlAll = true
      ..rtcpMux = true
      ..sendMedia = _send;
  }

  final RelayLeg leg;
  final RoqIdentity identity;

  /// The flow identifier of the leg's RTP session (and its RTCP).
  final int flowId;
  late final RoqSession session;

  int connects = 0;
  int migrations = 0;

  /// Packets on flows other than [flowId] (dropped).
  int unknownFlow = 0;

  /// A party is connected: media flows.
  bool get connected => session.connected;

  void _onDatagram(Datagram dg) =>
      session.receive(dg.data, dg.address, dg.port);

  void _onPacket(int flow, Uint8List packet) {
    if (flow != flowId) {
      unknownFlow++;
      return;
    }
    leg.receiveMedia(packet);
  }

  bool _send(Uint8List data, {required bool rtcp}) =>
      session.sendPacket(flowId, data);

  Map<String, Object?> toJson() => {
        'roq': true,
        'roqConnected': connected,
        if (session.peer case final p?)
          'roqPeer': '${p.address.address}:${p.port}',
        'roqConnects': connects,
        if (migrations > 0) 'roqMigrations': migrations,
        'roqDatagramsIn': session.datagramsIn,
        'roqDatagramsOut': session.datagramsOut,
        if (session.streamPacketsIn > 0)
          'roqStreamPacketsIn': session.streamPacketsIn,
        if (unknownFlow > 0) 'roqUnknownFlow': unknownFlow,
        if (session.rejected > 0) 'roqRejected': session.rejected,
        if (session.failure case final f?) 'roqFailure': f,
      };

  void close() {
    session.close();
    leg
      ..onControl = null
      ..controlAll = false
      ..sendMedia = null;
  }
}
