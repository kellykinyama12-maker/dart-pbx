import 'dart:io';

import 'package:pabx_core/pabx_core.dart';
import 'package:path/path.dart' as p;
import 'package:sip_quic/sip_quic.dart';
import 'package:sip_transport/sip_transport.dart';

/// Opens one transport per [PabxConfig.listeners] and merges them into a
/// started [MultiSipTransport].
///
/// Relative certificate and key paths resolve against [baseDir]. Already
/// opened listeners are closed again if a later one fails.
///
/// Outbound TLS connections (to trunks such as Microsoft Teams Direct
/// Routing, which requires it) present the TLS listener's certificate
/// and verify the peer against the platform's trusted roots, plus
/// [trustedCertificates] (PEM files, e.g. a test CA).
///
/// [wrap], when given, wraps each listener before merging, e.g.
/// `SipTrace.tap` to see messages exactly as they go on the wire.
Future<MultiSipTransport> openSipTransports(
  PabxConfig config, {
  String? advertisedHost,
  String baseDir = '.',
  List<String> trustedCertificates = const [],
  SipTransport Function(SipTransport listener)? wrap,
}) async {
  final bind = InternetAddress(config.bindAddress);
  final transports = [
    for (final l in config.listeners)
      _transport(l, bind, baseDir, trustedCertificates),
  ];
  if (wrap != null) {
    for (var i = 0; i < transports.length; i++) {
      transports[i] = wrap(transports[i]);
    }
  }
  final multi = MultiSipTransport(transports, advertisedHost: advertisedHost);
  try {
    await multi.start();
  } catch (_) {
    await multi.close();
    rethrow;
  }
  return multi;
}

/// Server TLS context from the first tls or wss listener, for other
/// HTTPS/WSS services such as the SIP trace; null when there is none.
SecurityContext? listenerTlsContext(PabxConfig config, {String baseDir = '.'}) {
  for (final l in config.listeners) {
    if (l.transport == SipTransportKind.tls ||
        l.transport == SipTransportKind.wss) {
      return _context(l, baseDir);
    }
  }
  return null;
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
      SipTransportKind.quic => TransportProtocol.quic,
    };

SipTransport _transport(
  SipListener l,
  InternetAddress bind,
  String baseDir,
  List<String> trusted,
) {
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
        clientContext: _context(l, baseDir, client: true, trusted: trusted),
      );
    case SipTransportKind.wss:
      return WssSipTransport(
        bindAddress: bind,
        bindPort: l.port,
        serverContext: _context(l, baseDir),
      );
    case SipTransportKind.quic:
      return QuicSipTransport(
        bindAddress: bind,
        port: l.port,
        certificate: loadServerCertFromPem(
          certPem: File(_path(l.certificate!, baseDir)).readAsStringSync(),
          keyPem: File(_path(l.privateKey!, baseDir)).readAsStringSync(),
        ),
      );
  }
}

String _path(String file, String baseDir) =>
    p.isAbsolute(file) ? file : p.normalize(p.join(baseDir, file));

/// [l]'s certificate and key; as a [client] context it also trusts the
/// platform roots and [trusted].
SecurityContext _context(
  SipListener l,
  String baseDir, {
  bool client = false,
  List<String> trusted = const [],
}) {
  String path(String file) => _path(file, baseDir);
  final context = SecurityContext(withTrustedRoots: client)
    ..useCertificateChain(path(l.certificate!))
    ..usePrivateKey(path(l.privateKey!));
  for (final pem in trusted) {
    context.setTrustedCertificates(path(pem));
  }
  return context;
}
