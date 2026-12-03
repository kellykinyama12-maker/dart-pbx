/// Plain RTP/RTCP media legs for SIP endpoints: a port pool, and relay
/// legs with symmetric-RTP latching that forward media between two
/// parties. Packets are relayed opaquely, so end-to-end SDES-SRTP passes
/// through unchanged.
library;

export 'src/port_pool.dart';
export 'src/relay_leg.dart';
export 'src/srtp.dart';
export 'src/udp_send_queue.dart';
