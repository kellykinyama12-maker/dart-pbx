import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

/// An error answer from the API (RFC 9457 problem details).
final class AriException implements Exception {
  AriException(this.status, this.title, [this.detail]);

  final int status;
  final String title;
  final String? detail;

  /// Retrying can't help: the key or the request is wrong.
  bool get isPermanent => status == 400 || status == 401 || status == 403;

  @override
  String toString() =>
      'AriException($status $title${detail == null ? '' : ': $detail'})';
}

/// One event from `/events`.
final class AriEventMessage {
  AriEventMessage(this.json)
      : type = json['type']! as String,
        sequence = json['sequence']! as int,
        server = json['server']! as String,
        category = json['category']! as String,
        timestamp = DateTime.parse(json['timestamp']! as String);

  final Map<String, Object?> json;
  final String type;
  final int sequence;

  /// The PBX's boot ID; sequences restart when it changes.
  final String server;
  final String category;
  final DateTime timestamp;

  Object? operator [](String field) => json[field];

  @override
  String toString() => jsonEncode(json);
}

/// A client for one PBX's ARI at [baseUrl] (e.g.
/// `https://pbx.example.com:8088/ari/`), with [apiKey].
///
/// [allowBadCertificates] accepts any TLS certificate: for tests and
/// self-signed lab servers only.
final class AriClient {
  AriClient(
    Uri baseUrl, {
    required this.apiKey,
    bool allowBadCertificates = false,
    HttpClient? http,
  })  : baseUrl = baseUrl.path.endsWith('/')
            ? baseUrl
            : baseUrl.replace(path: '${baseUrl.path}/'),
        _http = http ?? HttpClient() {
    if (allowBadCertificates) {
      _http.badCertificateCallback = (_, __, ___) => true;
    }
  }

  final Uri baseUrl;
  final String apiKey;
  final HttpClient _http;

  Future<Map<String, Object?>> health() async =>
      jsonDecode(await _get('health')) as Map<String, Object?>;

  Future<Map<String, Object?>> system() async =>
      jsonDecode(await _get('system')) as Map<String, Object?>;

  /// Prometheus text.
  Future<String> metrics() => _get('metrics');

  Future<String> _get(String path) async {
    final req = await _http.getUrl(baseUrl.resolve(path));
    req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $apiKey');
    final res = await req.close();
    final body = await utf8.decodeStream(res);
    if (res.statusCode != HttpStatus.ok) throw _problem(res.statusCode, body);
    return body;
  }

  /// The event stream, reconnecting until the subscription is cancelled.
  ///
  /// After a dropped connection it reconnects (waiting [retry], doubling
  /// up to [maxRetry]) and asks for the events it missed, so none is lost
  /// or repeated; events no longer replayable arrive as one `EventsLost`.
  /// [subscribe] limits the categories (all when null). [since] and
  /// [server] resume from an earlier stream. Errors the PBX won't change
  /// its mind about (bad key, missing role, bad request) end the stream
  /// with an [AriException]; others are retried.
  Stream<AriEventMessage> events({
    Set<String>? subscribe,
    int? since,
    String? server,
    Duration retry = const Duration(seconds: 1),
    Duration maxRetry = const Duration(seconds: 30),
  }) {
    late final StreamController<AriEventMessage> out;
    WebSocket? ws;
    var cancelled = false;
    var lastSeq = since;
    var lastServer = server;

    Future<void> run() async {
      var delay = retry;
      while (!cancelled) {
        try {
          final socket = ws = await _connectEvents(
            subscribe: subscribe,
            since: lastSeq,
            server: lastServer,
          );
          if (cancelled) {
            await socket.close();
            return;
          }
          delay = retry;
          await for (final frame in socket) {
            if (frame is! String) continue;
            final e =
                AriEventMessage(jsonDecode(frame) as Map<String, Object?>);
            lastSeq = e.sequence;
            lastServer = e.server;
            out.add(e);
          }
          // On the first connection the client didn't ask for a replay;
          // later ones resume from what it saw.
          lastSeq ??= 0;
        } on AriException catch (e) {
          if (e.isPermanent) {
            out.addError(e);
            await out.close();
            return;
          }
        } on Object {
          // Network trouble: try again.
        }
        if (cancelled) return;
        await Future<void>.delayed(delay);
        delay = delay * 2 > maxRetry ? maxRetry : delay * 2;
      }
    }

    out = StreamController<AriEventMessage>(
      onListen: () => unawaited(run()),
      onCancel: () async {
        cancelled = true;
        await ws?.close();
      },
    );
    return out.stream;
  }

  Future<WebSocket> _connectEvents({
    Set<String>? subscribe,
    int? since,
    String? server,
  }) async {
    final base = baseUrl.resolve('events');
    final url = base.replace(queryParameters: {
      if (subscribe != null) 'subscribe': subscribe.join(','),
      if (since != null) 'since': '$since',
      if (server != null) 'server': server,
    });
    // The upgrade by hand, so a refusal's status and problem come back.
    final key = base64.encode(
      List<int>.generate(16, (_) => Random.secure().nextInt(256)),
    );
    final req = await _http.getUrl(url);
    req.headers
      ..set(HttpHeaders.authorizationHeader, 'Bearer $apiKey')
      ..set(HttpHeaders.connectionHeader, 'Upgrade')
      ..set(HttpHeaders.upgradeHeader, 'websocket')
      ..set('Sec-WebSocket-Key', key)
      ..set('Sec-WebSocket-Version', '13');
    final res = await req.close();
    if (res.statusCode != HttpStatus.switchingProtocols) {
      throw _problem(res.statusCode, await utf8.decodeStream(res));
    }
    final socket = await res.detachSocket();
    return WebSocket.fromUpgradedSocket(socket, serverSide: false);
  }

  static AriException _problem(int status, String body) {
    try {
      final p = jsonDecode(body) as Map<String, Object?>;
      return AriException(
        status,
        (p['title'] as String?) ?? 'HTTP $status',
        p['detail'] as String?,
      );
    } on FormatException {
      return AriException(status, 'HTTP $status');
    }
  }

  void close() => _http.close(force: true);
}
