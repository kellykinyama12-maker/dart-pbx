import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'models.dart';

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

  /// Extensions and trunks, or those of one [technology] (`extension`,
  /// `trunk`).
  Future<List<AriEndpoint>> endpoints({String? technology}) async => [
        for (final j
            in await _list(['endpoints', if (technology != null) technology]))
          AriEndpoint(j),
      ];

  /// One endpoint, e.g. `endpoint('extension', '100')`.
  Future<AriEndpoint> endpoint(String technology, String resource) async =>
      AriEndpoint(await _object(['endpoints', technology, resource]));

  Future<List<AriDeviceState>> deviceStates() async => [
        for (final j in await _list(['deviceStates'])) AriDeviceState(j),
      ];

  /// One device state, e.g. `deviceState('extension:100')`.
  Future<AriDeviceState> deviceState(String name) async =>
      AriDeviceState(await _object(['deviceStates', name]));

  /// Channels of calls in progress; only [callId]'s when given.
  Future<List<AriChannel>> channels({String? callId}) async => [
        for (final j in await _list(
          ['channels'],
          query: {if (callId != null) 'call_id': callId},
        ))
          AriChannel(j),
      ];

  Future<AriChannel> channel(String id) async =>
      AriChannel(await _object(['channels', id]));

  Future<List<AriBridge>> bridges() async => [
        for (final j in await _list(['bridges'])) AriBridge(j),
      ];

  Future<AriBridge> bridge(String id) async =>
      AriBridge(await _object(['bridges', id]));

  /// Click-to-dial: rings extension [from]'s devices and, when one
  /// answers, dials [dial] as that extension. Returns the call's A-leg
  /// Call-ID (`channels(callId:)` lists its channels). Needs role
  /// `calls`.
  ///
  /// [timeout] bounds how long [from] rings (5 s to 5 min); [callerId]
  /// (`"Name" <number>`, `Name <number>` or a number) is who its phones
  /// show as calling.
  Future<String> originate({
    required String from,
    required String dial,
    Duration? timeout,
    String? callerId,
  }) async {
    final body = await _send('POST', [
      'channels'
    ], {
      'endpoint': 'extension/$from',
      'extension': dial,
      if (timeout != null) 'timeout': timeout.inSeconds,
      if (callerId != null) 'caller_id': callerId,
    });
    return (jsonDecode(body) as Map<String, Object?>)['call_id']! as String;
  }

  /// Hangs up the call of channel [channelId] (both parties), or cancels
  /// it while it rings. Needs role `calls`.
  Future<void> hangup(String channelId) =>
      _send('DELETE', ['channels', channelId]);

  /// Connects the party of channel [channelId] to [dial] instead of its
  /// peer (a blind transfer by the PBX); returns the call's Call-ID.
  /// `CallTransferred` follows when the new party answers. Role `calls`.
  Future<String> redirect(String channelId, {required String dial}) async {
    final body = await _send(
      'POST',
      ['channels', channelId, 'redirect'],
      {'extension': dial},
    );
    return (jsonDecode(body) as Map<String, Object?>)['call_id']! as String;
  }

  /// Parks the party of channel [channelId] in [slot] (else the first
  /// free one) and releases its peer; returns the slot. Role `calls`.
  Future<String> park(String channelId, {String? slot}) async {
    final body = await _send(
      'POST',
      ['channels', channelId, 'park'],
      {if (slot != null) 'slot': slot},
    );
    return (jsonDecode(body) as Map<String, Object?>)['slot']! as String;
  }

  /// Sets custom lamp [name] (`custom:<name>`) to [state] (`INUSE`,
  /// `BUSY`, `RINGING`, `ONHOLD`, `NOT_INUSE`, `UNAVAILABLE`); phones'
  /// busy lamp keys on `<name>` follow. Role `calls`.
  Future<AriDeviceState> setLamp(String name, String state) async =>
      AriDeviceState(
        jsonDecode(await _send(
          'PUT',
          ['deviceStates', 'custom:$name'],
          {'state': state},
        )) as Map<String, Object?>,
      );

  /// Removes custom lamp [name]; its keys go dark. Role `calls`.
  Future<void> removeLamp(String name) =>
      _send('DELETE', ['deviceStates', 'custom:$name']);

  /// Changes extension [number]'s DND, call waiting or forwarding
  /// (role `calls`). In [forward] (`always`, `busy`, `no_answer`,
  /// `no_answer_after_seconds`, `unreachable`) a `null` value clears
  /// that forward; [clearForward] clears them all. Returns the extension
  /// as it is now.
  Future<AriEndpoint> setExtensionFeatures(
    String number, {
    bool? dnd,
    bool? callWaiting,
    Map<String, Object?>? forward,
    bool clearForward = false,
  }) async {
    final body = await _send('PATCH', [
      'endpoints',
      'extension',
      number,
    ], {
      if (dnd != null) 'dnd': dnd,
      if (callWaiting != null) 'call_waiting': callWaiting,
      if (clearForward)
        'forward': null
      else if (forward != null)
        'forward': forward,
    });
    return AriEndpoint(jsonDecode(body) as Map<String, Object?>);
  }

  /// Recent call records, newest first (the CDR webhook's format).
  Future<List<Map<String, Object?>>> cdrs({
    DateTime? since,
    DateTime? until,
    String? number,
    int? limit,
  }) =>
      _list([
        'cdrs'
      ], query: {
        if (since != null) 'since': since.toUtc().toIso8601String(),
        if (until != null) 'until': until.toUtc().toIso8601String(),
        if (number != null) 'number': number,
        if (limit != null) 'limit': '$limit',
      });

  Future<List<Map<String, Object?>>> _list(
    List<String> path, {
    Map<String, String> query = const {},
  }) async =>
      (jsonDecode(await _get(_path(path, query))) as List<Object?>)
          .cast<Map<String, Object?>>();

  Future<Map<String, Object?>> _object(List<String> path) async =>
      jsonDecode(await _get(_path(path, const {}))) as Map<String, Object?>;

  /// [segments] encoded, relative to [baseUrl].
  static String _path(List<String> segments, Map<String, String> query) => Uri(
        pathSegments: segments,
        queryParameters: query.isEmpty ? null : query,
      ).toString();

  Future<String> _get(String path) async {
    final req = await _http.getUrl(baseUrl.resolve(path));
    req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $apiKey');
    final res = await req.close();
    final body = await utf8.decodeStream(res);
    if (res.statusCode != HttpStatus.ok) throw _problem(res.statusCode, body);
    return body;
  }

  Future<String> _send(
    String method,
    List<String> path, [
    Map<String, Object?>? json,
  ]) async {
    final req =
        await _http.openUrl(method, baseUrl.resolve(_path(path, const {})));
    req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $apiKey');
    if (json != null) {
      req.headers.contentType = ContentType.json;
      req.write(jsonEncode(json));
    }
    final res = await req.close();
    final body = await utf8.decodeStream(res);
    if (res.statusCode >= 300) throw _problem(res.statusCode, body);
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
