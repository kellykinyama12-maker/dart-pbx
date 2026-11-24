import 'package:sip_core/sip_core.dart';
import 'package:sip_transport/sip_transport.dart';

/// Components sharing the PBX's SIP socket (see decision D-006).
enum PabxLane {
  /// REGISTER requests.
  registrar,

  /// Everything else, including all responses. Give this lane to the
  /// B2BUA as both its A-leg and B-leg transport.
  calls,
}

/// [SipDemuxRouter] for the PBX socket.
Iterable<PabxLane> routePabxLane(InboundSipMessage inbound) {
  final msg = inbound.message;
  if (msg is SipRequest && msg.method == 'REGISTER') {
    return const [PabxLane.registrar];
  }
  return const [PabxLane.calls];
}
