import 'dart:io';

import 'package:pabx_core/pabx_core.dart';
import 'package:path/path.dart' as p;
import 'package:pure_dart_webrtc/turn.dart';

import 'media.dart';
import 'server_config.dart';

export 'package:pure_dart_webrtc/turn.dart' show TurnServer, turnRestPassword;

/// Starts the TURN relay [config] describes, for browsers that can't
/// reach the PBX's media ports directly. Relays reach only those ports:
/// [pbx]'s RTP range on its media address ([advertiseAddress], else the
/// bind address), which is also the relayed address browsers are given.
/// [tlsContext] serves `tlsPort`. Throws [FormatException] for a config
/// that can't work, and the socket error when a port is taken.
Future<TurnServer> startTurnServer(
  TurnConfig config,
  PabxConfig pbx, {
  String? advertiseAddress,
  SecurityContext? tlsContext,
  String baseDir = '.',
}) async {
  if (pbx.media != MediaMode.inprocess) {
    throw const FormatException('turn needs media: inprocess');
  }
  if (config.tlsPort != null && tlsContext == null) {
    throw const FormatException('turn.tlsPort needs a tls or wss listener');
  }
  final secret = config.secret ??
      File(p.isAbsolute(config.secretFile!)
              ? config.secretFile!
              : p.join(baseDir, config.secretFile!))
          .readAsStringSync()
          .trim();
  if (secret.length < 16) {
    throw const FormatException('the TURN secret is under 16 characters');
  }
  final media = mediaAddressFor(pbx, advertiseAddress);
  final bind = InternetAddress(pbx.bindAddress);
  final server = await TurnServer.bind(
    bind,
    config.udpPort ?? 0,
    realm: config.realm ?? pbx.domain,
    passwordFor: turnRestPasswordLookup(secret),
    relayAddress: bind,
    relayAnnounceAddress: media,
    allowPeer: (address, port) =>
        (address == media || address == bind) &&
        port >= pbx.rtpPortMin &&
        port <= pbx.rtpPortMax,
  );
  try {
    if (config.tcpPort case final port?) {
      server.serve(await ServerSocket.bind(bind, port));
    }
    if (config.tlsPort case final port?) {
      server.serve(await SecureServerSocket.bind(bind, port, tlsContext));
    }
  } catch (_) {
    await server.close();
    rethrow;
  }
  return server;
}
