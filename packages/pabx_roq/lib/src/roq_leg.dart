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

/// A RoQ party's end of a call (draft-ietf-avtcore-rtp-over-quic-14): the
/// PBX is the QUIC server (`a=setup:passive`) on [leg]'s RTP port, which
/// carries nothing else ([RelayLeg.controlAll]).
///
/// One connection carries all of the party's RoQ streams (audio, video):
/// each is a flow, its identifier the stream's `m=` index, relayed
/// through that stream's [RelayLeg] ([flowId] for [leg], more with
/// [addFlow]). RTP and RTCP of a stream share its flow (RFC 5761). Media
/// goes out in QUIC DATAGRAMs; the party may send in DATAGRAMs or on
/// unidirectional streams.
///
/// **Who gets in.** The party proves it holds the certificate its SDP
/// announced ([remote], mutual TLS); until that fingerprint is known, its
/// first packets wait. The leg follows the party to a new address
/// (connection migration). Until the handshake, no media flows.
final class RoqLeg {
  RoqLeg(this.leg, this.identity, {this.flowId = 0}) {
    session = RoqSession.server(
      certificate: identity.certificate,
      send: leg.sendControl,
      requireClientCertificate: true,
    )
      ..onPacket = _onPacket
      ..onConnected = (() => connects++)
      ..onPathChange = (_, __, state) {
        if (state == RoqPathState.validated) migrations++;
      };
    leg
      ..onControl = _onDatagram
      ..controlAll = true;
    _attach(flowId, leg);
  }

  final RelayLeg leg;
  final RoqIdentity identity;

  /// The flow identifier of [leg]'s stream.
  final int flowId;
  late final RoqSession session;
  final Map<int, RelayLeg> _flows = {};

  int connects = 0;
  int migrations = 0;

  /// Packets on flows no stream has (dropped).
  int unknownFlow = 0;
  bool _closed = false;

  /// A party is connected: media flows.
  bool get connected => session.connected;

  /// The flows and their legs.
  Map<int, RelayLeg> get flows => Map.unmodifiable(_flows);

  /// The party's certificate fingerprint from its SDP (`sha-256 ...`):
  /// only the client holding that certificate is let in. False when it
  /// isn't a SHA-256 fingerprint (the party can't be checked).
  bool remote({String? fingerprint}) {
    final pin = fingerprint == null ? null : roqFingerprintDigest(fingerprint);
    if (pin == null) return false;
    session.clientCertSha256 = pin;
    return true;
  }

  /// Carries [other]'s stream, `m=` index [flow], on this connection too.
  void addFlow(int flow, RelayLeg other) => _attach(flow, other);

  /// Stops carrying [flow] (its stream is no longer RoQ).
  void removeFlow(int flow) {
    final l = _flows.remove(flow);
    if (l != null && !identical(l, leg)) l.sendMedia = null;
  }

  void _attach(int flow, RelayLeg l) {
    _flows[flow] = l;
    l
      ..rtcpMux = true
      ..sendMedia = (data, {required rtcp}) => session.sendPacket(flow, data);
  }

  void _onDatagram(Datagram dg) =>
      session.receive(dg.data, dg.address, dg.port);

  void _onPacket(int flow, Uint8List packet) {
    final l = _flows[flow];
    if (l == null) {
      unknownFlow++;
      return;
    }
    l.receiveMedia(packet);
  }

  Map<String, Object?> toJson() => {
        'roq': true,
        'roqConnected': connected,
        if (session.peer case final p?)
          'roqPeer': '${p.address.address}:${p.port}',
        'roqFlows': _flows.keys.toList(),
        'roqConnects': connects,
        if (migrations > 0) 'roqMigrations': migrations,
        'roqDatagramsIn': session.datagramsIn,
        'roqDatagramsOut': session.datagramsOut,
        if (session.datagramsDropped > 0)
          'roqDatagramsDropped': session.datagramsDropped,
        if (session.sendRateEstimate case final r?) 'roqSendRateBps': r,
        if (session.rtt case final r?) 'roqRttMs': r.inMilliseconds,
        if (session.streamPacketsIn > 0)
          'roqStreamPacketsIn': session.streamPacketsIn,
        if (unknownFlow > 0) 'roqUnknownFlow': unknownFlow,
        if (session.rejected > 0) 'roqRejected': session.rejected,
        if (session.failure case final f?) 'roqFailure': f,
      };

  void close() {
    if (_closed) return;
    _closed = true;
    session.close();
    for (final l in _flows.values) {
      l.sendMedia = null;
    }
    _flows.clear();
    leg
      ..onControl = null
      ..controlAll = false;
  }
}
