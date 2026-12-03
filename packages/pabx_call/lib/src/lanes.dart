import 'package:sip_core/sip_core.dart';
import 'package:sip_transport/sip_transport.dart';

/// Components sharing the PBX's SIP socket (see decision D-006).
enum PabxLane {
  /// REGISTER requests.
  registrar,

  /// SUBSCRIBE requests, and responses to the presence server's NOTIFYs.
  presence,

  /// Responses to the trunk monitor's OPTIONS pings.
  keepalive,

  /// Everything else, including all other responses. Give this lane to
  /// the B2BUA as both its A-leg and B-leg transport.
  calls,
}

/// [SipDemuxRouter] for the PBX socket, without a presence server.
Iterable<PabxLane> routePabxLane(InboundSipMessage inbound) =>
    pabxLaneRouter()(inbound);

/// [SipDemuxRouter] for the PBX socket. [isSubscription] says whether a
/// Call-ID is one of the presence server's subscription dialogs, so its
/// NOTIFY responses reach it (the B2BUA sends NOTIFYs too, for REFER).
/// [isKeepalive] does the same for the trunk monitor's OPTIONS.
Iterable<PabxLane> Function(InboundSipMessage) pabxLaneRouter({
  bool Function(String callId)? isSubscription,
  bool Function(String callId)? isKeepalive,
}) =>
    (inbound) {
      final msg = inbound.message;
      if (msg is SipRequest) {
        return switch (msg.method) {
          'REGISTER' => const [PabxLane.registrar],
          'SUBSCRIBE' => const [PabxLane.presence],
          _ => const [PabxLane.calls],
        };
      }
      final callId = msg.callId;
      if (isSubscription != null &&
          callId != null &&
          msg is SipResponse &&
          msg.parseCSeq().method == 'NOTIFY' &&
          isSubscription(callId)) {
        return const [PabxLane.presence];
      }
      if (isKeepalive != null &&
          callId != null &&
          msg is SipResponse &&
          msg.parseCSeq().method == 'OPTIONS' &&
          isKeepalive(callId)) {
        return const [PabxLane.keepalive];
      }
      return const [PabxLane.calls];
    };
