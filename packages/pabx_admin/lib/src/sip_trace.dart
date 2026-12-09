import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:sip_transport/sip_transport.dart';

/// One SIP message seen on the wire.
final class SipTraceEvent {
  SipTraceEvent({
    required this.at,
    required this.outbound,
    required this.local,
    required this.remote,
    required this.bytes,
  });

  final DateTime at;

  /// Sent by the PBX (else received).
  final bool outbound;
  final Endpoint local;
  final Endpoint remote;
  final Uint8List bytes;

  String get text => utf8.decode(bytes, allowMalformed: true);

  Map<String, Object?> toJson({bool redact = true}) {
    final raw = text;
    final message = redact ? redactSip(raw) : raw;
    final callId = _header(raw, 'call-id', 'i');
    return {
      'time': at.toUtc().toIso8601String(),
      'direction': outbound ? 'out' : 'in',
      'transport': remote.protocol.token,
      'local': '${local.address.address}:${local.port}',
      'remote': '${remote.address.address}:${remote.port}',
      'size': bytes.length,
      'firstLine': message.split('\r\n').first,
      if (callId != null) 'callId': callId,
      'message': message,
    };
  }

  static String? _header(String msg, String name, String compact) {
    final head = msg.split('\r\n\r\n').first;
    for (final line in head.split('\r\n').skip(1)) {
      final colon = line.indexOf(':');
      if (colon <= 0) continue;
      final n = line.substring(0, colon).trim().toLowerCase();
      if (n == name || n == compact) return line.substring(colon + 1).trim();
    }
    return null;
  }
}

/// Hides secrets in a SIP message: SDES-SRTP keys (`a=crypto` inline keys,
/// which decrypt the call's audio) and digest `response=` values (which
/// allow offline password guessing).
String redactSip(String message) => message
    .replaceAllMapped(
      RegExp(r'(a=crypto:\S+\s+\S+\s+inline:)([^|\s]+)'),
      (m) => '${m[1]}<redacted>',
    )
    .replaceAllMapped(
      RegExp(r'(response\s*=\s*)"[^"]*"', caseSensitive: false),
      (m) => '${m[1]}"<redacted>"',
    );

/// Collects every SIP message the PBX sends and receives.
///
/// [tap] each listener *below* the [MultiSipTransport] (see
/// `openSipTransports`' `wrap`), so outgoing messages are traced exactly
/// as sent, after the multi-transport rewrites their top Via, with the
/// listener they actually left from.
final class SipTrace {
  final StreamController<SipTraceEvent> _events =
      StreamController.broadcast(sync: true);

  /// Every message, as it passes. Nothing is kept without listeners.
  Stream<SipTraceEvent> get events => _events.stream;

  /// [listener], reporting its traffic here; otherwise transparent.
  SipTransport tap(SipTransport listener) => _SipTraceTap(listener, this);

  void _add(SipTraceEvent Function() event) {
    if (_events.hasListener) _events.add(event());
  }

  Future<void> close() => _events.close();
}

final class _SipTraceTap implements SipTransport {
  _SipTraceTap(this.inner, this.trace);

  final SipTransport inner;
  final SipTrace trace;

  @override
  Stream<InboundSipMessage> get incoming => inner.incoming.map((m) {
        trace._add(
          () => SipTraceEvent(
            at: m.receivedAt,
            outbound: false,
            local: m.local,
            remote: m.source,
            bytes: m.message.buffer,
          ),
        );
        return m;
      });

  @override
  Future<void> send(List<int> bytes, Endpoint destination) {
    trace._add(
      () => SipTraceEvent(
        at: DateTime.now(),
        outbound: true,
        local: inner.localEndpoint,
        remote: destination,
        bytes: bytes is Uint8List ? bytes : Uint8List.fromList(bytes),
      ),
    );
    return inner.send(bytes, destination);
  }

  @override
  Stream<TransportEvent> get events => inner.events;

  @override
  Endpoint get localEndpoint => inner.localEndpoint;

  @override
  Future<void> start() => inner.start();

  @override
  Future<void> close() => inner.close();
}

/// SHA-256 of [token] in lower-case hex: what the config stores.
String hashTraceToken(String token) =>
    sha256.convert(utf8.encode(token)).toString();

/// Streams a [SipTrace] to WebSocket clients that present a valid token.
///
/// Connect to `wss://host:port/sip-trace` with the header
/// `Authorization: Bearer TOKEN`, or `?token=TOKEN` for browsers (which can't set headers on
/// WebSockets). Each SIP message arrives as one JSON text frame
/// ([SipTraceEvent.toJson]). `?match=TEXT` keeps only messages that
/// contain it (case-insensitive), e.g. a Call-ID or a number; with
/// [redact] on it searches the redacted text.
///
/// Tokens are compared by SHA-256 hash in constant time. An address that
/// fails [maxFailures] times within [lockout] is refused for [lockout].
final class SipTraceServer {
  SipTraceServer({
    required this.trace,
    required Set<String> tokenHashes,
    this.redact = true,
    this.maxClients = 4,
    this.maxFailures = 5,
    this.lockout = const Duration(minutes: 10),
    this.onLog,
    DateTime Function()? clock,
  })  : tokenHashes = {for (final h in tokenHashes) h.toLowerCase()},
        _clock = clock ?? DateTime.now {
    if (this.tokenHashes.isEmpty) {
      throw ArgumentError('a SIP trace server needs at least one token');
    }
  }

  final Stream<SipTraceEvent> trace;
  final Set<String> tokenHashes;

  /// Hide SRTP keys and digest responses ([redactSip]).
  final bool redact;
  final int maxClients;
  final int maxFailures;
  final Duration lockout;
  final void Function(String level, String message)? onLog;
  final DateTime Function() _clock;

  HttpServer? _server;
  final Set<WebSocket> _clients = {};
  final Map<String, List<DateTime>> _failures = {};

  int get port => _server!.port;
  int get clientCount => _clients.length;

  /// Listens on [address]:[port], over TLS when [context] is given.
  Future<void> start({
    required InternetAddress address,
    required int port,
    SecurityContext? context,
  }) async {
    // Guarded: scanners that hang up mid-accept must not crash the PBX.
    final server = await bindGuardedHttpServer(address, port, context: context);
    _server = server;
    server.listen(
      (req) => unawaited(
        _handle(req).catchError((Object e) {
          onLog?.call('warn', 'sip-trace: $e');
        }),
      ),
      onError: (Object e) => onLog?.call('warn', 'sip-trace: $e'),
    );
  }

  Future<void> close() async {
    for (final c in _clients.toList()) {
      await c.close(WebSocketStatus.goingAway);
    }
    await _server?.close(force: true);
  }

  Future<void> _handle(HttpRequest req) async {
    final peer = req.connectionInfo?.remoteAddress.address ?? '?';
    if (req.uri.path != '/sip-trace') {
      return _reply(req, HttpStatus.notFound);
    }
    if (_lockedOut(peer)) {
      return _reply(req, HttpStatus.tooManyRequests);
    }
    final token = _token(req);
    if (token == null || !_valid(token)) {
      _failures.putIfAbsent(peer, () => []).add(_clock());
      onLog?.call('warn', 'sip-trace: rejected $peer (bad or missing token)');
      req.response.headers.set(HttpHeaders.wwwAuthenticateHeader, 'Bearer');
      return _reply(req, HttpStatus.unauthorized);
    }
    if (!WebSocketTransformer.isUpgradeRequest(req)) {
      return _reply(req, HttpStatus.upgradeRequired);
    }
    if (_clients.length >= maxClients) {
      return _reply(req, HttpStatus.serviceUnavailable);
    }
    final match = req.uri.queryParameters['match']?.toLowerCase();
    final ws = await WebSocketTransformer.upgrade(req);
    _clients.add(ws);
    onLog?.call(
      'info',
      'sip-trace: $peer connected${match == null ? '' : ' (match "$match")'}',
    );
    final sub = trace.listen((e) {
      // Match what the client may see: with redaction on, a filter must
      // not reveal hidden keys a character at a time.
      if (match != null &&
          !(redact ? redactSip(e.text) : e.text)
              .toLowerCase()
              .contains(match)) {
        return;
      }
      ws.add(jsonEncode(e.toJson(redact: redact)));
    });
    // Clients only listen; anything they send is discarded.
    await ws.drain<void>().catchError((Object _) {});
    await sub.cancel();
    _clients.remove(ws);
    onLog?.call('info', 'sip-trace: $peer disconnected');
  }

  static String? _token(HttpRequest req) {
    final auth = req.headers.value(HttpHeaders.authorizationHeader);
    if (auth != null && auth.toLowerCase().startsWith('bearer ')) {
      return auth.substring(7).trim();
    }
    return req.uri.queryParameters['token'];
  }

  bool _valid(String token) {
    final hash = hashTraceToken(token);
    var ok = false;
    for (final h in tokenHashes) {
      if (_equal(h, hash)) ok = true;
    }
    return ok;
  }

  static bool _equal(String a, String b) {
    if (a.length != b.length) return false;
    var d = 0;
    for (var i = 0; i < a.length; i++) {
      d |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
    }
    return d == 0;
  }

  bool _lockedOut(String peer) {
    final now = _clock();
    final list = _failures[peer];
    list?.removeWhere((t) => now.difference(t) > lockout);
    if (list != null && list.isEmpty) _failures.remove(peer);
    return (list?.length ?? 0) >= maxFailures;
  }

  static Future<void> _reply(HttpRequest req, int status) async {
    req.response.statusCode = status;
    await req.response.close();
  }
}
