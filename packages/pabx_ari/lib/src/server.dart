import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:pabx_call/pabx_call.dart';
import 'package:pabx_core/pabx_core.dart';
import 'package:sip_transport/sip_transport.dart';

import 'cdrs.dart';
import 'events.dart';
import 'keys.dart';
import 'metrics.dart';
import 'resources.dart';

/// A route's handler; the key is `null` on open routes.
typedef Handler = Future<void> Function(HttpRequest req, AriKey? key);

/// The ARI HTTP server (docs/api/openapi.yaml): `/ari/health`,
/// `/ari/system`, `/ari/metrics`, the `/ari/events` WebSocket and, with
/// [resources], the read-only `endpoints`, `deviceStates`, `channels`,
/// `bridges` and (with [cdrs]) `cdrs`; and the call control of A2:
/// `POST /ari/channels` (originate) and `DELETE /ari/channels/{id}`.
/// Each write is logged (`ari: key "<name>" from <address>: ...`).
///
/// Keys come as `Authorization: Bearer <key>` or `?api_key=<key>`. A
/// request without a valid key is logged as
/// `ari: rejected <address> (bad or missing key)` (the `pabx-ari`
/// fail2ban jail matches it); an address with [maxFailures] failures
/// within [lockout] is refused for [lockout]. Each key may make [rate]
/// requests a second on average, in bursts of up to [burst]. Errors are
/// RFC 9457 problem details.
///
/// [system] and [metrics] describe the PBX; the server adds its own
/// fields and metrics (boot ID, event clients, events sent).
final class AriServer {
  AriServer({
    required this.keys,
    required this.events,
    required this.system,
    required this.metrics,
    this.resources,
    this.cdrs,
    this.maxClients = 16,
    this.maxFailures = 5,
    this.lockout = const Duration(minutes: 10),
    this.rate = 20,
    this.burst = 40,
    this.onLog,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final AriKeyring keys;
  final AriEventLog events;
  final Map<String, Object?> Function() system;

  /// Prometheus metrics of the PBX, appended to the server's own.
  final void Function(PrometheusText out) metrics;

  /// The PBX's endpoints, device states, channels and bridges.
  final AriResources? resources;

  /// Recent call records.
  final AriCdrLog? cdrs;
  final int maxClients;
  final int maxFailures;
  final Duration lockout;
  final double rate;
  final int burst;
  final void Function(String level, String message)? onLog;
  final DateTime Function() _clock;

  HttpServer? _server;
  final Set<WebSocket> _clients = {};
  final Map<String, List<DateTime>> _failures = {};
  final Map<String, ({double tokens, DateTime at})> _buckets = {};
  var _framesSent = 0;
  var _requests = 0;

  int get port => _server!.port;
  int get clientCount => _clients.length;

  /// Listens on [address]:[port], over TLS when [context] is given.
  Future<void> start({
    required InternetAddress address,
    required int port,
    SecurityContext? context,
  }) async {
    final server = await bindGuardedHttpServer(address, port, context: context);
    _server = server;
    server.listen(
      (req) => unawaited(
        _handle(req).catchError((Object e) {
          onLog?.call('warn', 'ari: $e');
          return _problem(req, HttpStatus.internalServerError).catchError(
            (Object _) {},
          );
        }),
      ),
      onError: (Object e) => onLog?.call('warn', 'ari: $e'),
    );
  }

  Future<void> close() async {
    for (final c in _clients.toList()) {
      await c.close(WebSocketStatus.goingAway);
    }
    await _server?.close(force: true);
  }

  Future<void> _handle(HttpRequest req) async {
    _requests++;
    final peer = req.connectionInfo?.remoteAddress.address ?? '?';
    final segs = req.uri.pathSegments;
    if (segs.isEmpty || segs.first != 'ari') {
      return _problem(req, HttpStatus.notFound);
    }
    final res = resources;
    // Each route: its handler and the role it needs (none: open).
    final route = switch (segs.sublist(1)) {
      ['health'] => (_health, null),
      ['system'] => (_system, AriRoles.read),
      ['metrics'] => (_metrics, AriRoles.read),
      ['events'] => (_events, AriRoles.events),
      ['endpoints'] when res != null => (
          (HttpRequest r, AriKey? _) async => _json(r, await res.endpoints()),
          AriRoles.read,
        ),
      ['endpoints', final tech] when res != null => (
          (HttpRequest r, AriKey? _) async => switch (tech) {
                'extension' ||
                'trunk' =>
                  _json(r, await res.endpoints(technology: tech)),
                _ => _problem(r, HttpStatus.notFound,
                    detail: 'technologies: extension, trunk'),
              },
          AriRoles.read,
        ),
      ['endpoints', final tech, final id] when res != null => (
          (HttpRequest r, AriKey? _) async =>
              _found(r, await res.endpoint(tech, id), 'no such endpoint'),
          AriRoles.read,
        ),
      ['deviceStates'] when res != null => (
          (HttpRequest r, AriKey? _) async =>
              _json(r, await res.deviceStates()),
          AriRoles.read,
        ),
      ['deviceStates', final name] when res != null => (
          (HttpRequest r, AriKey? _) async =>
              _found(r, await res.deviceState(name), 'no such device'),
          AriRoles.read,
        ),
      ['channels'] when res != null => (
          (HttpRequest r, AriKey? k) => _json(
                r,
                res.calls.channels(
                  callId: r.uri.queryParameters['call_id'],
                  tenant: k?.tenant,
                ),
              ),
          AriRoles.read,
        ),
      ['channels', final id] when res != null => (
          (HttpRequest r, AriKey? k) => _found(
                r,
                res.calls.channel(id, tenant: k?.tenant),
                'no such channel',
              ),
          AriRoles.read,
        ),
      ['bridges'] when res != null => (
          (HttpRequest r, AriKey? k) =>
              _json(r, res.calls.bridges(tenant: k?.tenant)),
          AriRoles.read,
        ),
      ['bridges', final id] when res != null => (
          (HttpRequest r, AriKey? k) => _found(
                r,
                res.calls.bridge(id, tenant: k?.tenant),
                'no such bridge',
              ),
          AriRoles.read,
        ),
      ['cdrs'] when cdrs != null => (_cdrs, AriRoles.read),
      _ => null,
    };
    // Writes: the methods other than GET each path takes.
    final writes = switch (segs.sublist(1)) {
      ['channels'] when res != null => {
          'POST': (_originate, AriRoles.calls),
        },
      ['channels', final id] when res != null => {
          'DELETE': (
            (HttpRequest r, AriKey? k) => _hangup(r, k, id),
            AriRoles.calls,
          ),
        },
      ['channels', final id, 'redirect'] when res != null => {
          'POST': (
            (HttpRequest r, AriKey? k) => _redirect(r, k, id),
            AriRoles.calls,
          ),
        },
      ['channels', final id, 'park'] when res != null => {
          'POST': (
            (HttpRequest r, AriKey? k) => _park(r, k, id),
            AriRoles.calls,
          ),
        },
      ['deviceStates', final name] when res != null => {
          'PUT': (
            (HttpRequest r, AriKey? k) => _setLamp(r, k, name),
            AriRoles.calls,
          ),
          'DELETE': (
            (HttpRequest r, AriKey? k) => _removeLamp(r, k, name),
            AriRoles.calls,
          ),
        },
      ['endpoints', 'extension', final id] when res != null => {
          'PATCH': (
            (HttpRequest r, AriKey? k) => _setFeatures(r, k, id),
            AriRoles.calls,
          ),
        },
      _ => const <String, (Handler, String?)>{},
    };
    if (route == null && writes.isEmpty) {
      return _problem(req, HttpStatus.notFound);
    }
    final chosen = req.method == 'GET' ? route : writes[req.method];
    if (chosen == null) {
      req.response.headers.set(
        HttpHeaders.allowHeader,
        [if (route != null) 'GET', ...writes.keys].join(', '),
      );
      return _problem(req, HttpStatus.methodNotAllowed);
    }
    final (handler, role) = chosen;
    if (role == null) return handler(req, null);

    if (_lockedOut(peer)) {
      return _problem(req, HttpStatus.tooManyRequests,
          detail: 'too many failed attempts');
    }
    final presented = _presentedKey(req);
    final key = presented == null ? null : keys.lookup(presented);
    if (key == null) {
      _failures.putIfAbsent(peer, () => []).add(_clock());
      onLog?.call('warn', 'ari: rejected $peer (bad or missing key)');
      req.response.headers.set(HttpHeaders.wwwAuthenticateHeader, 'Bearer');
      return _problem(req, HttpStatus.unauthorized);
    }
    if (!_take(key.name)) {
      return _problem(req, HttpStatus.tooManyRequests, detail: 'rate limit');
    }
    if (!key.allows(role)) {
      onLog?.call('warn',
          'ari: key "${key.name}" from $peer lacks role $role for ${req.uri.path}');
      return _problem(req, HttpStatus.forbidden, detail: 'needs role $role');
    }
    // A tenant's key: its calls, events and records only; endpoints,
    // lamps, originate, metrics and system are the platform's.
    if (key.tenant != null && !_forTenants(segs.sublist(1), req.method)) {
      onLog?.call('warn',
          'ari: tenant key "${key.name}" from $peer refused ${req.uri.path}');
      return _problem(req, HttpStatus.forbidden,
          detail: 'not available to tenant keys');
    }
    return handler(req, key);
  }

  /// What a tenant's key may use (scoped to its tenant by the handlers).
  static bool _forTenants(List<String> path, String method) =>
      switch ((method, path)) {
        ('GET', ['events'] || ['cdrs']) => true,
        ('GET', ['channels', ...] || ['bridges', ...]) => true,
        ('DELETE', ['channels', _]) => true,
        ('POST', ['channels', _, 'redirect' || 'park']) => true,
        _ => false,
      };

  /// `POST /channels`: click-to-dial.
  Future<void> _originate(HttpRequest req, AriKey? key) async {
    final Map<String, Object?> params;
    try {
      params = await _params(req);
    } on FormatException catch (e) {
      return _problem(req, HttpStatus.badRequest, detail: e.message);
    }
    final endpoint = params['endpoint'];
    final dial = params['extension'];
    if (endpoint is! String || dial is! String) {
      return _problem(req, HttpStatus.badRequest,
          detail: 'endpoint and extension are required strings');
    }
    final number = endpoint.startsWith('extension/')
        ? ExtensionNumber.tryParse(endpoint.substring('extension/'.length))
        : null;
    if (number == null) {
      return _problem(req, HttpStatus.badRequest,
          detail: 'endpoint must be extension/<number>');
    }
    if (!_dialable.hasMatch(dial)) {
      return _problem(req, HttpStatus.badRequest,
          detail: 'extension must be 1-32 digits, *, # or +');
    }
    final OriginateOptions options;
    try {
      options = _originateOptions(params);
    } on FormatException catch (e) {
      return _problem(req, HttpStatus.badRequest, detail: e.message);
    }
    final res = resources!;
    final String callId;
    try {
      callId = await res.pbx.originate(number, dial, options: options);
    } on CallControlRefused catch (e) {
      _audit(
          req,
          key,
          'originate $endpoint to $dial refused: '
          '${e.status} ${e.reason}');
      return _refused(req, e);
    }
    _audit(req, key, 'originate $endpoint to $dial: $callId');
    // The call's events reach [AriCalls] separately (from a call worker,
    // through another port): wait briefly for its channel.
    for (var i = 0; i < 20; i++) {
      final ch = res.calls.channels(callId: callId).firstOrNull;
      if (ch != null) return _json(req, ch, status: HttpStatus.created);
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
    return _json(req, {'call_id': callId}, status: HttpStatus.accepted);
  }

  static final _dialable = RegExp(r'^[0-9*#+]{1,32}$');

  /// `timeout` (seconds, as a number or, in the query, a string) and
  /// `caller_id` (`"Name" <number>`, `Name <number>` or `number`).
  static OriginateOptions _originateOptions(Map<String, Object?> params) {
    final rawTimeout = params['timeout'];
    final seconds = switch (rawTimeout) {
      null => null,
      final int s => s,
      final String s => int.tryParse(s) ?? -1,
      _ => -1,
    };
    if (seconds != null && (seconds < 5 || seconds > 300)) {
      throw const FormatException('timeout is 5..300 seconds');
    }
    String? name;
    String? number;
    switch (params['caller_id']) {
      case null:
        break;
      case final String id:
        final m = _callerId.firstMatch(id.trim());
        if (m == null) {
          throw const FormatException(
              'caller_id is "Name" <number>, Name <number> or a number');
        }
        number = m[3] ?? m[4];
        final n = (m[1] ?? m[2])?.trim();
        name = n == null || n.isEmpty ? null : n;
      default:
        throw const FormatException('caller_id must be a string');
    }
    return OriginateOptions(
      ringTime: seconds == null ? null : Duration(seconds: seconds),
      callerName: name,
      callerNumber: number,
    );
  }

  static final _callerId = RegExp(
    r'^(?:(?:"([^"\\\x00-\x1f]{0,64})"|([^"<>\x00-\x1f]{0,64}))\s*'
    r'<([0-9*#+]{1,32})>|([0-9*#+]{1,32}))$',
  );

  /// A refusal by the PBX (SIP [CallControlRefused.status]) as a
  /// problem: 404 stays 404, 403 is a bad request, the rest conflicts.
  static Future<void> _refused(HttpRequest req, CallControlRefused e) =>
      _problem(
        req,
        switch (e.status) {
          404 => HttpStatus.notFound,
          403 => HttpStatus.badRequest,
          _ => HttpStatus.conflict,
        },
        detail: '${e.status} ${e.reason}',
      );

  /// The channel [id] of an answered two-party call, or a problem sent.
  Future<Map<String, Object?>?> _bridgedChannel(
    HttpRequest req,
    AriKey? key,
    String id,
  ) async {
    final calls = resources!.calls;
    final ch = calls.channel(id, tenant: key?.tenant);
    if (ch == null) {
      await _problem(req, HttpStatus.notFound, detail: 'no such channel');
      return null;
    }
    final bridge = calls.bridge('${ch['bridge_id']}');
    if (ch['state'] != 'Up' || bridge?['bridge_type'] != 'mixing') {
      await _problem(req, HttpStatus.conflict,
          detail: 'the channel is not in an answered two-party call');
      return null;
    }
    return ch;
  }

  /// `POST /channels/{id}/redirect`: a blind transfer by the PBX.
  Future<void> _redirect(HttpRequest req, AriKey? key, String id) async {
    final Map<String, Object?> params;
    try {
      params = await _params(req);
    } on FormatException catch (e) {
      return _problem(req, HttpStatus.badRequest, detail: e.message);
    }
    final endpoint = params['endpoint'];
    final dial = switch ((params['extension'], endpoint)) {
      (final String d, null) => d,
      (null, final String e) when e.startsWith('extension/') =>
        e.substring('extension/'.length),
      _ => null,
    };
    if (dial == null || !_dialable.hasMatch(dial)) {
      return _problem(req, HttpStatus.badRequest,
          detail: 'give extension (1-32 digits, *, # or +) or '
              'endpoint extension/<number>');
    }
    final ch = await _bridgedChannel(req, key, id);
    if (ch == null) return;
    final callId = ch['call_id']! as String;
    try {
      await resources!.pbx.redirect(
        callId,
        callerStays: ch['role'] == 'caller',
        dial: dial,
      );
    } on CallControlRefused catch (e) {
      _audit(
          req,
          key,
          'redirect $id to $dial refused: '
          '${e.status} ${e.reason}');
      return _refused(req, e);
    }
    _audit(req, key, 'redirect $id ($callId) to $dial');
    return _json(req, {'call_id': callId}, status: HttpStatus.accepted);
  }

  /// `POST /channels/{id}/park`.
  Future<void> _park(HttpRequest req, AriKey? key, String id) async {
    final Map<String, Object?> params;
    try {
      params = await _params(req);
    } on FormatException catch (e) {
      return _problem(req, HttpStatus.badRequest, detail: e.message);
    }
    final slot = params['slot'];
    if (slot != null && slot is! String) {
      return _problem(req, HttpStatus.badRequest,
          detail: 'slot must be a string');
    }
    final ch = await _bridgedChannel(req, key, id);
    if (ch == null) return;
    final callId = ch['call_id']! as String;
    final String parkedIn;
    try {
      parkedIn = await resources!.pbx.park(
        callId,
        parkCaller: ch['role'] == 'caller',
        slot: slot as String?,
      );
    } on CallControlRefused catch (e) {
      _audit(req, key, 'park $id refused: ${e.status} ${e.reason}');
      return _refused(req, e);
    }
    _audit(req, key, 'park $id ($callId) in $parkedIn');
    return _json(req, {'call_id': callId, 'slot': parkedIn});
  }

  /// `DELETE /channels/{id}`: ends the channel's call.
  Future<void> _hangup(HttpRequest req, AriKey? key, String id) async {
    final ch = resources!.calls.channel(id, tenant: key?.tenant);
    if (ch == null) {
      return _problem(req, HttpStatus.notFound, detail: 'no such channel');
    }
    final callId = ch['call_id']! as String;
    await resources!.pbx.hangup(callId);
    _audit(req, key, 'hang up $id ($callId)');
    req.response.statusCode = HttpStatus.noContent;
    await req.response.close();
  }

  /// The lamp a `custom:<name>` device state names; `null` otherwise.
  static String? _lampName(String deviceState) {
    if (!deviceState.startsWith('custom:')) return null;
    final name = deviceState.substring('custom:'.length);
    return CustomLamps.isValidName(name) ? name : null;
  }

  /// `PUT /deviceStates/custom:{name}`.
  Future<void> _setLamp(HttpRequest req, AriKey? key, String id) async {
    final name = _lampName(id);
    if (name == null) {
      return _problem(req, HttpStatus.badRequest,
          detail: 'only custom:<name> lamps can be set (a letter, then '
              'letters, digits, ., _ or -; at most 40)');
    }
    final Map<String, Object?> params;
    try {
      params = await _params(req);
    } on FormatException catch (e) {
      return _problem(req, HttpStatus.badRequest, detail: e.message);
    }
    final raw = params['state'];
    final state = raw is String ? LampState.fromWire(raw) : null;
    if (state == null) {
      return _problem(req, HttpStatus.badRequest,
          detail: 'state is one of '
              '${LampState.values.map((s) => s.wire).join(', ')}');
    }
    resources!.pbx.lamps.set(name, state);
    _audit(req, key, 'set $id to ${state.wire}');
    events.add(AriEvent.deviceState(id, state.wire, at: _clock()));
    return _json(req, {'name': id, 'state': state.wire});
  }

  /// `DELETE /deviceStates/custom:{name}`.
  Future<void> _removeLamp(HttpRequest req, AriKey? key, String id) async {
    final name = _lampName(id);
    if (name == null || !resources!.pbx.lamps.remove(name)) {
      return _problem(req, HttpStatus.notFound, detail: 'no such lamp');
    }
    _audit(req, key, 'remove $id');
    events.add(AriEvent.deviceState(
      id,
      LampState.notInUse.wire,
      removed: true,
      at: _clock(),
    ));
    req.response.statusCode = HttpStatus.noContent;
    await req.response.close();
  }

  /// `PATCH /endpoints/extension/{n}`: DND, call waiting, forwarding.
  Future<void> _setFeatures(HttpRequest req, AriKey? key, String id) async {
    final res = resources!;
    final number = ExtensionNumber.tryParse(id);
    final current = number == null
        ? null
        : (await res.pbx.extensions())
            .where((e) => e.number == number)
            .firstOrNull;
    if (number == null || current == null) {
      return _problem(req, HttpStatus.notFound, detail: 'no such extension');
    }
    final ({bool? dnd, bool? callWaiting, CallForwarding? forward}) change;
    try {
      change = _features(await _params(req), current.forward);
    } on FormatException catch (e) {
      return _problem(req, HttpStatus.badRequest, detail: e.message);
    }
    final updated = await res.pbx.setExtensionFeatures(
      number,
      dnd: change.dnd,
      callWaiting: change.callWaiting,
      forward: change.forward,
    );
    if (updated == null) {
      return _problem(req, HttpStatus.notFound, detail: 'no such extension');
    }
    final endpoint = (await res.endpoint('extension', id))!;
    _audit(
      req,
      key,
      'set extension/$id: dnd ${updated.dnd}, call waiting '
      '${updated.callWaiting}, forward ${jsonEncode(endpoint['forward'])}',
    );
    events.add(AriEvent.endpoint(
      updated,
      forward: endpoint['forward']! as Map<String, Object?>,
      at: _clock(),
    ));
    return _json(req, endpoint);
  }

  /// The change a `PATCH` body asks for; [forward] is the current one.
  static ({bool? dnd, bool? callWaiting, CallForwarding? forward}) _features(
    Map<String, Object?> body,
    CallForwarding forward,
  ) {
    void only(Map<String, Object?> m, Set<String> allowed, String where) {
      final unknown = m.keys.where((k) => !allowed.contains(k));
      if (unknown.isNotEmpty) {
        throw FormatException('unknown $where field "${unknown.first}"');
      }
    }

    only(body, const {'dnd', 'call_waiting', 'forward'}, 'body');
    bool? flag(String name) => switch (body[name]) {
          null => null,
          final bool b => b,
          _ => throw FormatException('$name must be true or false'),
        };
    CallForwarding? newForward;
    if (body.containsKey('forward')) {
      switch (body['forward']) {
        case null:
          newForward = CallForwarding.none;
        case final Map<String, Object?> f:
          only(
              f,
              const {
                'always',
                'busy',
                'no_answer',
                'no_answer_after_seconds',
                'unreachable',
              },
              'forward');
          String? pick(String name, String? old) {
            if (!f.containsKey(name)) return old;
            return switch (f[name]) {
              null => null,
              final String s => s,
              _ => throw FormatException('forward.$name must be a string'),
            };
          }

          final after = switch (f['no_answer_after_seconds']) {
            null => forward.noAnswerAfter,
            final int s when s >= 1 && s <= 600 => Duration(seconds: s),
            _ => throw const FormatException(
                'forward.no_answer_after_seconds must be 1..600'),
          };
          newForward = CallForwarding(
            always: pick('always', forward.always),
            busy: pick('busy', forward.busy),
            noAnswer: pick('no_answer', forward.noAnswer),
            noAnswerAfter: after,
            unreachable: pick('unreachable', forward.unreachable),
          );
        default:
          throw const FormatException('forward must be an object or null');
      }
    }
    final change = (
      dnd: flag('dnd'),
      callWaiting: flag('call_waiting'),
      forward: newForward,
    );
    if (change.dnd == null &&
        change.callWaiting == null &&
        change.forward == null) {
      throw const FormatException('nothing to change');
    }
    return change;
  }

  /// Query parameters, overridden by a JSON object body (at most 16 KiB).
  static Future<Map<String, Object?>> _params(HttpRequest req) async {
    final params = <String, Object?>{...req.uri.queryParameters};
    final bytes = <int>[];
    await for (final chunk in req) {
      bytes.addAll(chunk);
      if (bytes.length > 16384) throw const FormatException('body too large');
    }
    if (bytes.isEmpty) return params;
    final Object? body;
    try {
      body = jsonDecode(utf8.decode(bytes));
    } on FormatException {
      throw const FormatException('the body is not JSON');
    }
    if (body is! Map<String, Object?>) {
      throw const FormatException('the body must be a JSON object');
    }
    return params..addAll(body);
  }

  void _audit(HttpRequest req, AriKey? key, String what) {
    final peer = req.connectionInfo?.remoteAddress.address ?? '?';
    onLog?.call('info', 'ari: key "${key?.name}" from $peer: $what');
  }

  Future<void> _cdrs(HttpRequest req, AriKey? key) {
    final q = req.uri.queryParameters;
    DateTime? time(String name) =>
        q[name] == null ? null : DateTime.tryParse(q[name]!);
    final limit = q['limit'] == null ? 100 : int.tryParse(q['limit']!);
    if ((q['since'] != null && time('since') == null) ||
        (q['until'] != null && time('until') == null)) {
      return _problem(req, HttpStatus.badRequest,
          detail: 'since and until are ISO 8601 times');
    }
    if (limit == null || limit < 1 || limit > 1000) {
      return _problem(req, HttpStatus.badRequest, detail: 'limit is 1..1000');
    }
    return _json(req, [
      for (final r in cdrs!.query(
        since: time('since'),
        until: time('until'),
        number: q['number'],
        limit: limit,
        tenant: key?.tenant,
      ))
        r.toJson(),
    ]);
  }

  static Future<void> _found(
    HttpRequest req,
    Map<String, Object?>? value,
    String missing,
  ) =>
      value == null
          ? _problem(req, HttpStatus.notFound, detail: missing)
          : _json(req, value);

  Future<void> _health(HttpRequest req, AriKey? key) =>
      _json(req, {'status': 'ok'});

  Future<void> _system(HttpRequest req, AriKey? key) => _json(req, {
        ...system(),
        'server': events.server,
        'event_clients': _clients.length,
      });

  Future<void> _metrics(HttpRequest req, AriKey? key) async {
    final out = PrometheusText()
      ..gauge('pabx_ari_event_clients', 'Connected event stream clients.',
          _clients.length)
      ..counter('pabx_ari_events_total', 'Events published since start.',
          events.lastSequence)
      ..counter('pabx_ari_frames_sent_total',
          'Event frames sent to clients since start.', _framesSent)
      ..counter(
          'pabx_ari_requests_total', 'API requests since start.', _requests);
    metrics(out);
    req.response
      ..statusCode = HttpStatus.ok
      ..headers.contentType =
          ContentType('text', 'plain', parameters: {'version': '0.0.4'})
      ..write(out);
    await req.response.close();
  }

  Future<void> _events(HttpRequest req, AriKey? key) async {
    final q = req.uri.queryParameters;
    final Set<String>? subscribe;
    if (q['subscribe'] case final s?) {
      subscribe = {
        for (final c in s.split(',').map((c) => c.trim()))
          if (c.isNotEmpty) c,
      };
      final unknown = subscribe.difference(AriCategories.all);
      if (unknown.isNotEmpty) {
        return _problem(req, HttpStatus.badRequest,
            detail: 'unknown categories: ${unknown.join(', ')}');
      }
    } else {
      subscribe = null;
    }
    final sinceText = q['since'];
    final since = sinceText == null ? null : int.tryParse(sinceText);
    if (sinceText != null && (since == null || since < 0)) {
      return _problem(req, HttpStatus.badRequest,
          detail: 'since must be a sequence number');
    }
    if (!WebSocketTransformer.isUpgradeRequest(req)) {
      return _problem(req, HttpStatus.upgradeRequired,
          detail: 'connect with a WebSocket');
    }
    if (_clients.length >= maxClients) {
      return _problem(req, HttpStatus.serviceUnavailable,
          detail: 'too many event clients');
    }
    final name = key!.name;
    final ws = await WebSocketTransformer.upgrade(req);
    _clients.add(ws);
    final peer = req.connectionInfo?.remoteAddress.address ?? '?';
    onLog?.call(
      'info',
      'ari: events client "$name" from $peer connected'
          '${subscribe == null ? '' : ' (${subscribe.join(',')})'}'
          '${since == null ? '' : ' since $since'}',
    );
    final client = key;
    bool wanted(AriFrame f) =>
        f.category == AriCategories.system ||
        (client.sees(f.tenant) &&
            (subscribe == null || subscribe.contains(f.category)));
    var open = true;
    void send(AriFrame f) {
      if (!open || !wanted(f)) return;
      try {
        ws.add(f.json);
        _framesSent++;
      } on StateError {
        // Closed under us (client gone, or the server closing): events
        // are published on the PBX's own path, so never throw back.
        open = false;
      }
    }

    // Replay, then live, with nothing lost or repeated in between: both
    // run in this turn of the event loop.
    for (final f in events.replay(since: since, from: q['server'])) {
      send(f);
    }
    final last = events.lastSequence;
    final sub = events.live.listen((f) {
      if (f.sequence > last) send(f);
    });
    await ws.drain<void>().catchError((Object _) {});
    await sub.cancel();
    _clients.remove(ws);
    onLog?.call('info', 'ari: events client "$name" disconnected');
  }

  static String? _presentedKey(HttpRequest req) {
    final auth = req.headers.value(HttpHeaders.authorizationHeader);
    if (auth != null && auth.toLowerCase().startsWith('bearer ')) {
      return auth.substring(7).trim();
    }
    return req.uri.queryParameters['api_key'];
  }

  bool _lockedOut(String peer) {
    final now = _clock();
    final list = _failures[peer];
    list?.removeWhere((t) => now.difference(t) > lockout);
    if (list != null && list.isEmpty) _failures.remove(peer);
    return (list?.length ?? 0) >= maxFailures;
  }

  /// A token from [name]'s bucket ([rate] a second, up to [burst]).
  bool _take(String name) {
    final now = _clock();
    final b = _buckets[name] ?? (tokens: burst.toDouble(), at: now);
    final elapsed = now.difference(b.at).inMicroseconds / 1e6;
    final tokens = (b.tokens + elapsed * rate).clamp(0, burst).toDouble();
    if (tokens < 1) {
      _buckets[name] = (tokens: tokens, at: now);
      return false;
    }
    _buckets[name] = (tokens: tokens - 1, at: now);
    return true;
  }

  static Future<void> _json(
    HttpRequest req,
    Object body, {
    int status = HttpStatus.ok,
  }) async {
    req.response
      ..statusCode = status
      ..headers.contentType = ContentType.json
      ..write(jsonEncode(body));
    await req.response.close();
  }

  static Future<void> _problem(
    HttpRequest req,
    int status, {
    String? detail,
  }) async {
    req.response
      ..statusCode = status
      ..headers.contentType =
          ContentType('application', 'problem+json', charset: 'utf-8')
      ..write(jsonEncode({
        'type': 'about:blank',
        'title': _titles[status] ?? 'Error',
        'status': status,
        if (detail != null) 'detail': detail,
      }));
    await req.response.close();
  }

  static const _titles = {
    400: 'Bad Request',
    401: 'Unauthorized',
    403: 'Forbidden',
    404: 'Not Found',
    405: 'Method Not Allowed',
    409: 'Conflict',
    426: 'Upgrade Required',
    429: 'Too Many Requests',
    500: 'Internal Server Error',
    503: 'Service Unavailable',
  };
}
