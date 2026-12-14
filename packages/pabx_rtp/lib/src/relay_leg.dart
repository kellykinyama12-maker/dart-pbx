import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'port_pool.dart';
import 'srtp.dart';
import 'udp_send_queue.dart';

/// Where a party receives media, from its SDP or learned by latching.
final class MediaTarget {
  const MediaTarget(this.address, this.rtpPort, this.rtcpPort);

  final InternetAddress address;
  final int rtpPort;
  final int rtcpPort;

  @override
  String toString() => '${address.address}:$rtpPort/$rtcpPort';
}

/// Counters for one [RelayLeg]: "in" is media received from its party,
/// "out" is media sent to it.
final class LegCounters {
  int packetsIn = 0;
  int bytesIn = 0;
  int packetsOut = 0;
  int bytesOut = 0;

  /// Received but not forwarded: no peer target yet, or the leg is
  /// blocked.
  int packetsDropped = 0;

  /// When the last RTP or RTCP packet arrived from the party.
  DateTime? get lastPacketAt =>
      _lastAt ??
      (_lastMicros < 0
          ? null
          : _monoEpoch.add(Duration(microseconds: _lastMicros)));

  // The hot path stores a monotonic timestamp (no allocation); the
  // DateTime is built on demand. An injected clock sets [_lastAt].
  DateTime? _lastAt;
  int _lastMicros = -1;

  static final Stopwatch _mono = Stopwatch()..start();
  static final DateTime _monoEpoch = DateTime.now();
}

/// The PBX's side of one media stream with one party: an RTP/RTCP socket
/// pair the party sends to, and the party's [target] the PBX sends to.
///
/// Media is relayed as opaque datagrams to [peer]: whatever arrives here
/// is sent from the peer's sockets to the peer's target. RTP is not
/// parsed, so SRTP (SDES keys negotiated end to end) passes unchanged.
///
/// **Latching (symmetric RTP, RFC 4961).** The target from the SDP is a
/// first guess. After every [setTarget], the source of the first RTP
/// (and, separately, RTCP) packet from the party becomes the target, so
/// phones behind NAT get their media back. When the SDP moves the party
/// (a transfer put someone else on the leg), packets still arriving from
/// the previously latched source are dropped instead of latched.
final class RelayLeg {
  RelayLeg(this.sockets, {DateTime Function()? clock})
      : _clock = clock,
        _rtpOut = UdpSendQueue(sockets.rtp),
        _rtcpOut = UdpSendQueue(sockets.rtcp) {
    _subs = [
      sockets.rtp.listen((e) => _onEvent(e, rtcp: false)),
      sockets.rtcp.listen((e) => _onEvent(e, rtcp: true)),
    ];
  }

  /// Opens a leg on the next free port pair of [pool].
  static Future<RelayLeg> open(
    RtpPortPool pool, {
    DateTime Function()? clock,
  }) async =>
      RelayLeg(await pool.allocate(), clock: clock);

  final RtpSocketPair sockets;
  final DateTime Function()? _clock;
  final UdpSendQueue _rtpOut;
  final UdpSendQueue _rtcpOut;
  late final List<StreamSubscription<RawSocketEvent>> _subs;

  final LegCounters counters = LegCounters();

  /// The leg media received here is forwarded through.
  RelayLeg? peer;

  /// Drop media from the party instead of forwarding it.
  bool blocked = false;

  /// Applied to RTP from the party before it is forwarded (e.g. codec
  /// translation); returning `null` drops the packet. RTCP is never
  /// transformed.
  Uint8List? Function(Uint8List packet)? rtpTransform;

  /// SRTP termination toward this leg's party: [srtpIn] verifies and
  /// decrypts what the party sends (its key), [srtpOut] encrypts what is
  /// sent to it (ours). `null` relays packets as they are, so SRTP between
  /// two SRTP parties stays end to end.
  SrtpContext? srtpIn;
  SrtpContext? srtpOut;

  /// Packets from the party that failed SRTP authentication or were
  /// replays (also counted in [LegCounters.packetsDropped]).
  int srtpRejected = 0;

  /// Datagrams on the RTP socket that aren't media (RFC 7983: STUN,
  /// first byte 0-3; DTLS, 20-63) go here instead of being relayed, when
  /// set: a WebRTC party's ICE checks and DTLS handshake.
  void Function(Datagram datagram)? onControl;

  /// Every datagram on the RTP socket goes to [onControl], not only
  /// STUN and DTLS: the party's media comes inside another protocol
  /// (RTP over QUIC), whose handler passes it on with [receiveMedia].
  bool controlAll = false;

  /// Where media for the party goes instead of the RTP socket, when set
  /// (RTP over QUIC): false when it can't be sent. [target] isn't used.
  bool Function(Uint8List data, {required bool rtcp})? sendMedia;

  /// RTCP shares the RTP port with the party (RFC 5761): it arrives and
  /// is sent there.
  bool rtcpMux = false;

  /// No media to or from the party until its SRTP keys are set (DTLS-SRTP
  /// before the handshake): nothing goes out unencrypted.
  bool keysPending = false;

  /// No media to the party (what it sends is still relayed): a WebRTC
  /// party whose consent to receive expired (RFC 7675).
  bool sendPaused = false;

  /// Sees every RTP packet from the party (not RTCP), decrypted, before
  /// it is translated or forwarded; e.g. to pick out RFC 4733 DTMF. It
  /// must not keep or change the packet.
  void Function(Uint8List packet)? onRtp;

  MediaTarget? _target;
  MediaTarget? _signalled;

  /// The source latched before the SDP moved the party elsewhere (a
  /// transfer put someone else on this leg): its in-flight packets are
  /// dropped and must not latch the leg back onto it.
  MediaTarget? _stale;
  bool _rtpLatched = false;
  bool _rtcpLatched = false;
  bool _closed = false;

  int get rtpPort => sockets.rtpPort;
  int get rtcpPort => sockets.rtcpPort;

  /// Where media for the party goes; `null` until known.
  MediaTarget? get target => _target;

  /// Sets the party's address from its SDP (`null` for none, e.g. a
  /// `c=0.0.0.0` hold) and re-arms latching.
  void setTarget(MediaTarget? target) {
    final was = _signalled;
    final moved = was != null &&
        target != null &&
        (was.address != target.address || was.rtpPort != target.rtpPort);
    if (moved) _stale = _rtpLatched ? _target : null;
    if (target != null) _signalled = target;
    _target = target;
    _rtpLatched = false;
    _rtcpLatched = false;
  }

  /// Makes [address]:[port] where the party gets media (its ICE check
  /// came from there), as if it had latched.
  void latchTo(InternetAddress address, int port) {
    _target = MediaTarget(address, port, rtcpMux ? port : port + 1);
    _rtpLatched = true;
    _rtcpLatched = rtcpMux;
  }

  /// Sends [data] from the RTP socket: answers to [onControl] datagrams.
  void sendControl(Uint8List data, InternetAddress address, int port) {
    if (!_closed) _rtpOut.send(data, address, port);
  }

  /// Datagrams lost in the send queues.
  int get sendDropped => _rtpOut.dropped + _rtcpOut.dropped;

  void _onEvent(RawSocketEvent event, {required bool rtcp}) {
    final socket = rtcp ? sockets.rtcp : sockets.rtp;
    switch (event) {
      case RawSocketEvent.write:
        (rtcp ? _rtcpOut : _rtpOut).flush();
      case RawSocketEvent.read:
        // One per event: the socket raises another read event while data
        // is waiting, and a second receive() would cost a wasted syscall.
        final dg = socket.receive();
        if (dg != null) _onDatagram(dg, rtcp: rtcp);
      default:
        break;
    }
  }

  void _onDatagram(Datagram dg, {required bool rtcp}) {
    if (_closed) return;
    final control = onControl;
    if (control != null && !rtcp && dg.data.isNotEmpty) {
      final b = dg.data[0];
      if (controlAll || b < 4 || (b >= 20 && b <= 63)) return control(dg);
    }
    _count(dg.data.length);
    final stale = _stale;
    if (stale != null &&
        dg.address == stale.address &&
        dg.port == (rtcp ? stale.rtcpPort : stale.rtpPort)) {
      counters.packetsDropped++;
      return;
    }
    if (keysPending) {
      counters.packetsDropped++;
      return;
    }
    _ingest(dg.data, rtcp: rtcp, dg: dg);
  }

  void _count(int bytes) {
    counters
      ..packetsIn += 1
      ..bytesIn += bytes;
    final clock = _clock;
    if (clock == null) {
      counters._lastMicros = LegCounters._mono.elapsedMicroseconds;
    } else {
      counters._lastAt = clock();
    }
  }

  /// RTP or RTCP from the party that arrived inside another protocol
  /// (see [controlAll]): relayed like media from the socket. RTCP is told
  /// apart by its packet type (RFC 5761).
  void receiveMedia(Uint8List data) {
    if (_closed) return;
    _count(data.length);
    if (keysPending) {
      counters.packetsDropped++;
      return;
    }
    _ingest(data, rtcp: false);
  }

  void _ingest(Uint8List data, {required bool rtcp, Datagram? dg}) {
    // RTCP muxed on the RTP port: payload type byte 192-223 (RFC 5761).
    final isRtcp = rtcp ||
        ((rtcpMux || dg == null) &&
            data.length >= 8 &&
            data[1] >= 192 &&
            data[1] <= 223);
    final inbound = srtpIn;
    if (inbound != null) {
      final clear =
          isRtcp ? inbound.unprotectRtcp(data) : inbound.unprotectRtp(data);
      if (clear == null) {
        srtpRejected++;
        counters.packetsDropped++;
        return;
      }
      data = clear;
    }
    // Only authenticated packets may move the leg (with SRTP).
    if (dg != null) _latch(dg, rtcp: rtcp);
    if (!isRtcp) onRtp?.call(data);
    final p = peer;
    if (blocked || p == null) {
      counters.packetsDropped++;
      return;
    }
    final transform = isRtcp ? null : rtpTransform;
    if (transform != null) {
      final out = transform(data);
      if (out == null) {
        counters.packetsDropped++;
        return;
      }
      data = out;
    }
    if (!p._send(data, rtcp: isRtcp)) counters.packetsDropped++;
  }

  void _latch(Datagram dg, {required bool rtcp}) {
    if (rtcp ? _rtcpLatched : _rtpLatched) return;
    final t = _target;
    if (rtcp) {
      _rtcpLatched = true;
      _target = MediaTarget(dg.address, t?.rtpPort ?? dg.port - 1, dg.port);
    } else {
      _rtpLatched = true;
      _target = MediaTarget(
        dg.address,
        dg.port,
        rtcpMux
            ? dg.port
            : _rtcpLatched || (t != null && t.address == dg.address)
                ? t!.rtcpPort
                // Behind NAT the SDP port means nothing: guess RTP + 1
                // until RTCP latches.
                : dg.port + 1,
      );
    }
  }

  bool _send(Uint8List data, {required bool rtcp}) {
    final media = sendMedia;
    if (media != null) {
      if (_closed || keysPending || sendPaused || !media(data, rtcp: rtcp)) {
        return false;
      }
      counters
        ..packetsOut += 1
        ..bytesOut += data.length;
      return true;
    }
    final t = _target;
    if (_closed || t == null || keysPending || sendPaused) return false;
    final outbound = srtpOut;
    if (outbound != null) {
      data = rtcp ? outbound.protectRtcp(data) : outbound.protectRtp(data);
    }
    if (rtcp && rtcpMux) {
      _rtpOut.send(data, t.address, t.rtpPort);
    } else if (rtcp) {
      _rtcpOut.send(data, t.address, t.rtcpPort);
    } else {
      _rtpOut.send(data, t.address, t.rtpPort);
    }
    counters
      ..packetsOut += 1
      ..bytesOut += data.length;
    return true;
  }

  /// Closes the sockets and returns the ports to the pool.
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    peer = null;
    for (final s in _subs) {
      await s.cancel();
    }
    sockets.close();
  }
}

/// Connects two legs so each forwards what it receives to the other.
void bridgeLegs(RelayLeg a, RelayLeg b) {
  a.peer = b;
  b.peer = a;
}
