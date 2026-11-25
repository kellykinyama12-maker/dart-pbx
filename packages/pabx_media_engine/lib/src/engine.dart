import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:pabx_rtp/pabx_rtp.dart';
import 'package:sip_media/sip_media.dart';

import 'sdp.dart';

/// An rtpengine-compatible media relay running inside the PBX process
/// (decision D-002): [RtpengineClient] and [MediaAnchor] talk to it
/// through the [RtpengineTransport] interface instead of HTTP.
///
/// Each call has two parties, identified by the rtpengine tags. Every
/// request carries the SDP of the party that sent it: `offer` the
/// `fromTag`'s, `answer` the `toTag`'s. The engine points that party's
/// [RelayLeg]s at the addresses in its SDP and returns the SDP rewritten
/// to the legs facing the *other* party, so both send their media to the
/// PBX. Streams are relayed byte for byte, so codecs are never changed
/// and end-to-end SDES-SRTP keeps working.
///
/// Supported: `GET /ping`, `/stats`, `/calls`, `/calls/{id}`;
/// `POST /calls/{id}/offer|answer`; `DELETE /calls/{id}` (the whole
/// call); `POST /calls/{id}/legs/{tag}/block|unblock/media`. DTMF
/// control, recording, ICE, DTLS and profile changes get 501.
///
/// **Media timeout.** An answered call whose media stops for
/// [mediaTimeout] (and is not on hold) is reported once on
/// [mediaTimeouts].
final class InProcessMediaEngine implements RtpengineTransport {
  InProcessMediaEngine({
    required this.pool,
    required this.advertisedAddress,
    this.mediaTimeout = const Duration(seconds: 60),
    Duration checkInterval = const Duration(seconds: 5),
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now {
    _timer = Timer.periodic(checkInterval, (_) => checkTimeouts());
  }

  final RtpPortPool pool;

  /// The address put into rewritten SDP: where parties send media.
  final InternetAddress advertisedAddress;
  final Duration mediaTimeout;
  final DateTime Function() _clock;
  late final Timer _timer;

  final Map<String, _Call> _calls = {};
  final StreamController<String> _timeouts = StreamController.broadcast();
  bool _closed = false;

  /// Call-IDs whose media timed out.
  Stream<String> get mediaTimeouts => _timeouts.stream;

  /// Call-IDs the engine is relaying.
  Iterable<String> get callIds => _calls.keys;

  @override
  Future<RtpengineResponse> request(RtpengineRequest req) async {
    if (_closed) return _error(503, 'engine closed');
    final segs = req.path.split('/').where((s) => s.isNotEmpty).toList();
    final method = req.method;
    try {
      switch (segs) {
        case ['ping'] when method == 'GET':
          return RtpengineResponse(
            statusCode: 200,
            bodyBytes: Uint8List.fromList(utf8.encode('pong')),
          );
        case ['stats'] when method == 'GET':
          return _json({
            'calls': _calls.length,
            'legs': _calls.values.fold<int>(0, (n, c) => n + c.legCount),
            'portsInUse': pool.inUse,
          });
        case ['calls'] when method == 'GET':
          return _json({'calls': _calls.keys.toList()});
        case ['calls', final id] when method == 'GET':
          final call = _calls[Uri.decodeComponent(id)];
          if (call == null) return _error(404, 'Unknown call');
          return _json(call.toJson(Uri.decodeComponent(id)));
        case ['calls', final id] when method == 'DELETE':
          final callId = Uri.decodeComponent(id);
          final call = _calls.remove(callId);
          await call?.close();
          return _json({
            'deleted': [if (call != null) callId],
          });
        case ['calls', final id, final op]
            when method == 'POST' && (op == 'offer' || op == 'answer'):
          return await _offerAnswer(
            Uri.decodeComponent(id),
            op,
            req.body ?? {},
          );
        case ['calls', final id, 'legs', final tag, final action, 'media']
            when method == 'POST' && (action == 'block' || action == 'unblock'):
          final party = _calls[Uri.decodeComponent(id)]
              ?.parties[Uri.decodeComponent(tag)];
          if (party == null) return _error(404, 'Unknown leg');
          for (final leg in party.legs.whereType<RelayLeg>()) {
            leg.blocked = action == 'block';
          }
          return _json({'ok': true});
        case ['calls', _, 'legs', _, _, 'dtmf'] ||
              ['calls', _, 'dtmf'] ||
              ['calls', _, 'recording', ...]:
          return _error(501, 'not supported by the in-process engine');
      }
    } on StateError catch (e) {
      // Port pool exhausted.
      return _error(503, e.message);
    }
    return _error(404, 'Not Found');
  }

  Future<RtpengineResponse> _offerAnswer(
    String callId,
    String op,
    Map<String, Object?> body,
  ) async {
    final fromTag = body['fromTag'];
    final toTag = body['toTag'];
    final sdp = body['sdp'];
    if (fromTag is! String || sdp is! String) {
      return _error(400, 'fromTag and sdp are required');
    }
    if (op == 'answer' && toTag is! String) {
      return _error(400, 'toTag is required');
    }
    final flags = (body['flags'] as Map?)?.cast<String, Object?>() ?? {};
    final unsupported = [
      if (flags['iceLite'] == true) 'iceLite',
      if (flags['rtcpMux'] == true) 'rtcpMux',
      if (flags['transportProtocol'] != null) 'transportProtocol',
    ];
    if (unsupported.isNotEmpty) {
      return _error(501, 'unsupported flags: ${unsupported.join(', ')}');
    }

    final _Call call;
    final _Party sender;
    final _Party peer;
    if (op == 'offer') {
      call = _calls.putIfAbsent(callId, () => _Call(_clock()));
      sender = call.party(fromTag);
      peer = call.otherThan(sender);
    } else {
      final existing = _calls[callId];
      final offerer = existing?.parties[fromTag];
      if (existing == null || offerer == null) {
        return _error(404, 'Unknown call');
      }
      call = existing;
      sender = call.answerer(toTag! as String, offerer);
      peer = offerer;
    }

    final media = parseSdpMedia(sdp);
    final ports = <(int, int)?>[];
    for (var i = 0; i < media.length; i++) {
      final m = media[i];
      if (m.port == 0) {
        ports.add(null);
        continue;
      }
      final mine = await sender.leg(i, pool, _clock);
      final theirs = await peer.leg(i, pool, _clock);
      bridgeLegs(mine, theirs);
      final address = m.address;
      mine.setTarget(
        address == null ? null : MediaTarget(address, m.port, m.rtcpPort),
      );
      ports.add((theirs.rtpPort, theirs.rtcpPort));
    }
    sender
      ..held = media.any((m) => m.port != 0 && m.isHold)
      ..srtp = media.any((m) => m.hasCrypto);
    if (op == 'answer' && !call.answered) {
      call
        ..answered = true
        ..answeredAt = _clock();
    }

    return _json({
      'sdp': rewriteSdp(
        sdp,
        address: advertisedAddress,
        ports: ports,
        replaceOrigin: flags['replaceOrigin'] != false,
      ),
    });
  }

  /// Reports answered, un-held calls without media for [mediaTimeout].
  /// Runs periodically; public for tests.
  void checkTimeouts() {
    final now = _clock();
    for (final MapEntry(key: id, value: call) in _calls.entries) {
      if (call.timedOut || !call.answered || call.held) continue;
      final since = call.lastPacketAt ?? call.answeredAt!;
      if (now.difference(since) >= mediaTimeout) {
        call.timedOut = true;
        if (!_timeouts.isClosed) _timeouts.add(id);
      }
    }
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _timer.cancel();
    for (final call in _calls.values) {
      await call.close();
    }
    _calls.clear();
    await _timeouts.close();
  }

  static RtpengineResponse _json(Map<String, Object?> body, [int code = 200]) =>
      RtpengineResponse(
        statusCode: code,
        bodyBytes: Uint8List.fromList(utf8.encode(jsonEncode(body))),
      );

  static RtpengineResponse _error(int code, String message) =>
      _json({'error': message}, code);
}

final class _Call {
  _Call(this.createdAt);

  final DateTime createdAt;
  final Map<String, _Party> parties = {};

  /// The side an offer is heading to, before its answer names it.
  _Party? pending;
  bool answered = false;
  DateTime? answeredAt;
  bool timedOut = false;

  _Party party(String tag) => parties.putIfAbsent(tag, () => _Party(tag));

  _Party otherThan(_Party sender) =>
      parties.values.where((p) => p != sender).firstOrNull ??
      (pending ??= _Party(null));

  /// The party answering [offerer]'s offer as [tag]: takes over the
  /// pending side the offer allocated.
  _Party answerer(String tag, _Party offerer) {
    final known = parties[tag];
    if (known != null) return known;
    final p = pending ?? _Party(null);
    pending = null;
    p.tag = tag;
    return parties[tag] = p;
  }

  bool get held => parties.values.any((p) => p.held);

  Iterable<RelayLeg> get _legs {
    final pending = this.pending;
    return [
      for (final p in [...parties.values, if (pending != null) pending])
        ...p.legs.whereType<RelayLeg>(),
    ];
  }

  int get legCount => _legs.length;

  DateTime? get lastPacketAt {
    DateTime? last;
    for (final leg in _legs) {
      final t = leg.counters.lastPacketAt;
      if (t != null && (last == null || t.isAfter(last))) last = t;
    }
    return last;
  }

  Map<String, Object?> toJson(String callId) => {
        'callId': callId,
        'createdAt': createdAt.toUtc().toIso8601String(),
        'legStats': {
          for (final p in parties.values) p.tag!: p.statsJson(),
        },
      };

  Future<void> close() async {
    for (final leg in _legs.toList()) {
      await leg.close();
    }
  }
}

final class _Party {
  _Party(this.tag);

  String? tag;

  /// One leg per `m=` index; `null` for streams with port 0.
  final List<RelayLeg?> legs = [];
  bool held = false;
  bool srtp = false;

  Future<RelayLeg> leg(
    int index,
    RtpPortPool pool,
    DateTime Function() clock,
  ) async {
    while (legs.length <= index) {
      legs.add(null);
    }
    return legs[index] ??= await RelayLeg.open(pool, clock: clock);
  }

  Map<String, Object?> statsJson() {
    final live = legs.whereType<RelayLeg>().toList();
    int sum(int Function(LegCounters c) f) =>
        live.fold(0, (n, l) => n + f(l.counters));
    final first = live.firstOrNull?.target;
    DateTime? last;
    for (final l in live) {
      final t = l.counters.lastPacketAt;
      if (t != null && (last == null || t.isAfter(last))) last = t;
    }
    return {
      'packetsIn': sum((c) => c.packetsIn),
      'packetsOut': sum((c) => c.packetsOut),
      'packetsDropped': sum((c) => c.packetsDropped),
      'bytesIn': sum((c) => c.bytesIn),
      'bytesOut': sum((c) => c.bytesOut),
      if (first != null) 'peerAddress': first.address.address,
      if (first != null) 'peerRtpPort': first.rtpPort,
      if (first != null) 'peerRtcpPort': first.rtcpPort,
      if (last != null) 'lastPacketAt': last.toUtc().toIso8601String(),
      'srtp': srtp,
    };
  }
}
