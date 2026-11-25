import 'dart:io';

import 'package:pabx_core/pabx_core.dart';
import 'package:path/path.dart' as p;
import 'package:sip_transport/sip_transport.dart';

/// Opens one transport per [PabxConfig.listeners] and merges them into a
/// started [MultiSipTransport].
///
/// Relative certificate and key paths resolve against [baseDir]. Already
/// opened listeners are closed again if a later one fails.
Future<MultiSipTransport> openSipTransports(
  PabxConfig config, {
  String? advertisedHost,
  String baseDir = '.',
}) async {
  final bind = InternetAddress(config.bindAddress);
  final transports = [
    for (final l in config.listeners) _transport(l, bind, baseDir),
  ];
  final multi = MultiSipTransport(transports, advertisedHost: advertisedHost);
  try {
    await multi.start();
  } catch (_) {
    await multi.close();
    rethrow;
  }
  return multi;
}

/// Protocols served by [config]'s listeners, for `CallRouter.transports`.
Set<TransportProtocol> listenerProtocols(PabxConfig config) => {
      for (final l in config.listeners) protocolOf(l.transport),
    };

TransportProtocol protocolOf(SipTransportKind kind) => switch (kind) {
      SipTransportKind.udp => TransportProtocol.udp,
      SipTransportKind.tcp => TransportProtocol.tcp,
      SipTransportKind.tls => TransportProtocol.tls,
      SipTransportKind.ws => TransportProtocol.ws,
      SipTransportKind.wss => TransportProtocol.wss,
    };

SipTransport _transport(SipListener l, InternetAddress bind, String baseDir) {
  switch (l.transport) {
    case SipTransportKind.udp:
      return UdpSipTransport(bindAddress: bind, bindPort: l.port);
    case SipTransportKind.tcp:
      return TcpSipTransport(bindAddress: bind, bindPort: l.port);
    case SipTransportKind.ws:
      return WsSipTransport(bindAddress: bind, bindPort: l.port);
    case SipTransportKind.tls:
      return TlsSipTransport(
        bindAddress: bind,
        bindPort: l.port,
        serverContext: _context(l, baseDir),
      );
    case SipTransportKind.wss:
      return WssSipTransport(
        bindAddress: bind,
        bindPort: l.port,
        serverContext: _context(l, baseDir),
      );
  }
}

SecurityContext _context(SipListener l, String baseDir) {
  String path(String file) =>
      p.isAbsolute(file) ? file : p.normalize(p.join(baseDir, file));
  return SecurityContext()
    ..useCertificateChain(path(l.certificate!))
    ..usePrivateKey(path(l.privateKey!));
}
