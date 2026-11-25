import 'dart:io';

/// Hands out RTP/RTCP socket pairs from a port range: RTP on an even
/// port, RTCP on the next odd one (RFC 3550 §11).
///
/// Ports are taken round-robin so a just-released pair isn't reused at
/// once (late packets of the old call would reach the new one). Ports
/// another process holds are skipped.
final class RtpPortPool {
  RtpPortPool({
    required this.bindAddress,
    this.minPort = 10000,
    this.maxPort = 20000,
  }) {
    if (minPort < 1024 || maxPort > 65535 || maxPort - minPort < 1) {
      throw ArgumentError('RTP port range must be within 1024..65535');
    }
    _next = _firstEven;
  }

  final InternetAddress bindAddress;
  final int minPort;
  final int maxPort;

  final Set<int> _inUse = {};
  late int _next;

  int get _firstEven => minPort.isEven ? minPort : minPort + 1;

  /// RTP ports currently allocated.
  int get inUse => _inUse.length;

  /// Binds the next free pair. Throws [StateError] when the range is
  /// exhausted.
  Future<RtpSocketPair> allocate() async {
    final pairs = (maxPort - _firstEven + 1) ~/ 2;
    for (var tried = 0; tried < pairs; tried++) {
      final port = _next;
      _next = port + 2 > maxPort - 1 ? _firstEven : port + 2;
      if (_inUse.contains(port)) continue;
      RawDatagramSocket? rtp;
      try {
        // reuseAddress defaults to true, which on Windows lets two sockets
        // share a port: calls would receive each other's media.
        rtp = await RawDatagramSocket.bind(
          bindAddress,
          port,
          reuseAddress: false,
        );
        final rtcp = await RawDatagramSocket.bind(
          bindAddress,
          port + 1,
          reuseAddress: false,
        );
        _inUse.add(port);
        return RtpSocketPair._(this, rtp, rtcp);
      } on SocketException {
        rtp?.close();
      }
    }
    throw StateError('no free RTP port pair in $minPort..$maxPort');
  }
}

/// A bound RTP socket and its RTCP companion on the next port.
final class RtpSocketPair {
  RtpSocketPair._(this._pool, this.rtp, this.rtcp)
      : rtpPort = rtp.port,
        rtcpPort = rtcp.port;

  final RtpPortPool _pool;
  final RawDatagramSocket rtp;
  final RawDatagramSocket rtcp;
  final int rtpPort;
  final int rtcpPort;
  bool _closed = false;

  /// Closes both sockets and returns the ports to the pool.
  void close() {
    if (_closed) return;
    _closed = true;
    rtp.close();
    rtcp.close();
    _pool._inUse.remove(rtpPort);
  }
}
