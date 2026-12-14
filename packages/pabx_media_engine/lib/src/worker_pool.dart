import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:pabx_media/pabx_media.dart';
import 'package:pabx_rtp/pabx_rtp.dart';
import 'package:sip_media/sip_media.dart';

import 'engine.dart';

/// A media engine the PBX drives through [RtpengineTransport]: the
/// single-isolate [InProcessMediaEngine] or a [MediaWorkerPool].
abstract interface class MediaEngine implements RtpengineTransport {
  /// Call-IDs whose media timed out.
  Stream<String> get mediaTimeouts;

  /// RFC 4733 digits the parties of relayed calls send, one per digit.
  Stream<MediaDtmf> get dtmf;

  /// Call-IDs the engine is relaying.
  Iterable<String> get callIds;
}

/// A DTMF digit a party sent in its media (RFC 4733 telephone-event).
final class MediaDtmf {
  const MediaDtmf({
    required this.callId,
    required this.caller,
    required this.digit,
    required this.duration,
    required this.at,
    this.inband = false,
  });

  /// The call's Call-ID (as in the engine's requests).
  final String callId;

  /// The caller sent it; otherwise the callee.
  final bool caller;

  /// `0`-`9`, `*`, `#`, `A`-`D`.
  final String digit;
  final Duration duration;
  final DateTime at;

  /// Heard as a tone in the audio, not sent as an RFC 4733 event.
  final bool inband;

  @override
  String toString() =>
      'DTMF $digit (${duration.inMilliseconds} ms${inband ? ', in-band' : ''}) '
      'from the ${caller ? 'caller' : 'callee'} of $callId';
}

/// Media workers for a server with [cores] CPU cores: one per core but
/// one, left to signalling, between 1 and 8.
int autoMediaWorkers(int cores) => (cores - 1).clamp(1, 8);

/// Splits `rtpPorts` [min]..[max] into [n] slices of whole RTP/RTCP pairs
/// (even RTP port, RTCP + 1), one per worker. The last slice takes the
/// remainder. Throws [ArgumentError] when a slice would hold fewer than
/// two pairs.
List<(int, int)> splitPortRange(int min, int max, int n) {
  if (n < 1) throw ArgumentError.value(n, 'n', 'must be >= 1');
  final first = min.isEven ? min : min + 1;
  final pairs = (max - first + 1) ~/ 2;
  final per = pairs ~/ n;
  if (per < 2) {
    throw ArgumentError(
      'rtpPorts $min-$max has $pairs port pairs: too few for $n media '
      'workers (at least 2 each)',
    );
  }
  return [
    for (var i = 0; i < n; i++)
      (
        first + i * per * 2,
        i == n - 1 ? first + pairs * 2 - 1 : first + (i + 1) * per * 2 - 1,
      ),
  ];
}

/// The in-process media engine spread over worker isolates started up
/// front, so media relaying, SRTP and transcoding run beside signalling
/// instead of on its event loop (docs/plans/CONCURRENCY.md, C1/C2).
///
/// Each worker runs an [InProcessMediaEngine] on its own slice of the RTP
/// port range ([splitPortRange]). A call's media lives on one worker for
/// its whole life: the first offer for a Call-ID goes to the worker with
/// the fewest calls, and every later request for it to the same worker.
/// The pool implements [RtpengineTransport] like the engine itself, so
/// `MediaAnchor` and the B2BUA don't know the difference.
///
/// [codecPolicy] and [srtpPolicy] are evaluated here, on the caller's
/// isolate, when an offer is sent, and travel with it: the worker's engine
/// reads them back when it negotiates that offer, as it would call them
/// in a single isolate.
///
/// Workers don't die of errors: an exception in a request becomes a 500
/// reply, and uncaught asynchronous errors are logged through [onLog].
/// A worker that dies anyway (killed, out of memory) is logged; its
/// calls' requests get 503 and new calls go to the others. Its sockets
/// are not closed when its isolate ends (the VM keeps them until they
/// are garbage collected), so its slice of the port range is unusable
/// until the PBX restarts.
final class MediaWorkerPool implements MediaEngine {
  MediaWorkerPool._(this.codecPolicy, this.srtpPolicy, this.onLog);

  final CodecPolicy? codecPolicy;
  final MediaSecurityPolicy? srtpPolicy;
  final void Function(String level, String message)? onLog;

  final ReceivePort _inbox = ReceivePort();
  final List<_Worker> _workers = [];
  final Map<String, _Worker> _assigned = {};
  final Map<int, (_Worker, Completer<RtpengineResponse>)> _pending = {};
  final StreamController<String> _timeouts = StreamController.broadcast();
  var _nextRequest = 0;
  var _closed = false;

  /// Starts [workers] isolates, each with its slice of [minPort]..[maxPort],
  /// and completes when all are ready.
  static Future<MediaWorkerPool> start({
    required int workers,
    required InternetAddress bindAddress,
    required InternetAddress advertisedAddress,
    required int minPort,
    required int maxPort,
    Duration mediaTimeout = const Duration(seconds: 60),
    Duration timeoutCheckInterval = const Duration(seconds: 5),
    CodecPolicy? codecPolicy,
    MediaSecurityPolicy? srtpPolicy,
    void Function(String level, String message)? onLog,
  }) async {
    final slices = splitPortRange(minPort, maxPort, workers);
    final pool = MediaWorkerPool._(codecPolicy, srtpPolicy, onLog);
    final ready = <int, Completer<SendPort>>{
      for (var i = 0; i < workers; i++) i: Completer<SendPort>(),
    };
    pool._inbox.listen((msg) => pool._onMessage(msg, ready));
    try {
      for (var i = 0; i < workers; i++) {
        final (lo, hi) = slices[i];
        final isolate = await Isolate.spawn(
          _workerMain,
          _WorkerConfig(
            index: i,
            toPool: pool._inbox.sendPort,
            bindAddress: bindAddress.address,
            advertisedAddress: advertisedAddress.address,
            minPort: lo,
            maxPort: hi,
            mediaTimeoutMs: mediaTimeout.inMilliseconds,
            checkIntervalMs: timeoutCheckInterval.inMilliseconds,
            codecs: codecPolicy != null,
            srtp: srtpPolicy != null,
          ),
          debugName: 'media-$i',
          paused: true,
          errorsAreFatal: false,
        );
        // Listeners before it runs, so even an immediate exit is seen.
        isolate
          ..addOnExitListener(pool._inbox.sendPort, response: ['exit', i])
          ..addErrorListener(pool._inbox.sendPort)
          ..resume(isolate.pauseCapability!);
        pool._workers.add(_Worker(i, isolate, lo, hi));
      }
      for (final w in pool._workers) {
        w.port = await ready[w.index]!.future.timeout(
              const Duration(seconds: 30),
            );
      }
    } catch (_) {
      await pool.close();
      rethrow;
    }
    return pool;
  }

  /// Number of worker isolates (alive or not).
  int get workerCount => _workers.length;

  /// Calls per worker, by worker index.
  List<int> get callsPerWorker => [for (final w in _workers) w.calls];

  /// Kills worker [index] at once, as a crash would (tests, drills).
  void killWorker(int index) =>
      _workers[index].isolate.kill(priority: Isolate.immediate);

  @override
  Stream<String> get mediaTimeouts => _timeouts.stream;

  final StreamController<MediaDtmf> _dtmf = StreamController.broadcast();

  @override
  Stream<MediaDtmf> get dtmf => _dtmf.stream;

  @override
  Iterable<String> get callIds => _assigned.keys;

  void _onMessage(Object? msg, Map<int, Completer<SendPort>> ready) {
    switch (msg) {
      case (final int id, final int status, final Uint8List body):
        _pending.remove(id)?.$2.complete(
              RtpengineResponse(statusCode: status, bodyBytes: body),
            );
      case ('ready', final int index, final SendPort port):
        ready[index]?.complete(port);
      case ('timeout', final String callId):
        if (!_timeouts.isClosed) _timeouts.add(callId);
      case (
          'dtmf',
          final String callId,
          final bool caller,
          final String digit,
          final int ms,
          final int at,
          final bool inband,
        ):
        if (!_dtmf.isClosed) {
          _dtmf.add(MediaDtmf(
            callId: callId,
            caller: caller,
            digit: digit,
            duration: Duration(milliseconds: ms),
            at: DateTime.fromMicrosecondsSinceEpoch(at),
            inband: inband,
          ));
        }
      case ('closed', final int index):
        _workers.elementAtOrNull(index)?.closed.complete();
      case ['exit', final int index]:
        _died(index);
      case [final Object? error, final Object? stack]:
        onLog?.call('error', 'media worker: $error\n$stack');
    }
  }

  /// Worker [index] exited: unless the pool is closing, its calls lose
  /// media and its pending requests fail.
  void _died(int index) {
    final w = _workers.elementAtOrNull(index);
    if (w == null || !w.alive) return;
    w.alive = false;
    if (!w.closed.isCompleted) w.closed.complete();
    if (_closed) return;
    onLog?.call(
      'error',
      'media worker $index exited; its ${w.calls} calls lose media',
    );
    for (final MapEntry(key: id, value: (worker, done))
        in _pending.entries.toList()) {
      if (worker == w) {
        _pending.remove(id);
        done.complete(_unavailable);
      }
    }
  }

  static final _unavailable = RtpengineResponse(
    statusCode: 503,
    bodyBytes: Uint8List.fromList(
      utf8.encode(jsonEncode({'error': 'media worker unavailable'})),
    ),
  );

  static RtpengineResponse _json(Map<String, Object?> body, [int code = 200]) =>
      RtpengineResponse(
        statusCode: code,
        bodyBytes: Uint8List.fromList(utf8.encode(jsonEncode(body))),
      );

  Future<RtpengineResponse> _send(
    _Worker w,
    RtpengineRequest req, {
    String? callId,
    Map<String, Object?>? policy,
  }) {
    final port = w.port;
    if (!w.alive || port == null) return Future.value(_unavailable);
    final id = _nextRequest++;
    final done = Completer<RtpengineResponse>();
    _pending[id] = (w, done);
    port.send((id, req.method, req.path, req.body, callId, policy));
    return done.future;
  }

  _Worker? _leastLoaded() {
    _Worker? best;
    for (final w in _workers) {
      if (!w.alive) continue;
      if (best == null || w.calls < best.calls) best = w;
    }
    return best;
  }

  Map<String, Object?> _policyFor(String callId) {
    Map<String, Object?> side(bool caller) => {
          'codecs': codecPolicy
              ?.call(callId, caller: caller)
              ?.map((c) => c.name)
              .toList(),
          'srtp': srtpPolicy?.call(callId, caller: caller)?.name,
        };
    return {'caller': side(true), 'callee': side(false)};
  }

  @override
  Future<RtpengineResponse> request(RtpengineRequest req) async {
    if (_closed) return _json({'error': 'engine closed'}, 503);
    final segs = req.path.split('/').where((s) => s.isNotEmpty).toList();
    switch (segs) {
      case ['ping'] when req.method == 'GET':
        return RtpengineResponse(
          statusCode: 200,
          bodyBytes: Uint8List.fromList(utf8.encode('pong')),
        );
      case ['stats'] when req.method == 'GET':
        var calls = 0, legs = 0, ports = 0;
        for (final w in _workers.where((w) => w.alive)) {
          final s = (await _send(w, req)).decodeJson() ?? const {};
          calls += (s['calls'] as int?) ?? 0;
          legs += (s['legs'] as int?) ?? 0;
          ports += (s['portsInUse'] as int?) ?? 0;
        }
        return _json({
          'calls': calls,
          'legs': legs,
          'portsInUse': ports,
          'workers': _workers.where((w) => w.alive).length,
        });
      case ['calls'] when req.method == 'GET':
        return _json({'calls': _assigned.keys.toList()});
      case ['calls', final id, ...]:
        final callId = Uri.decodeComponent(id);
        final offer =
            req.method == 'POST' && segs.length == 3 && segs[2] == 'offer';
        var w = _assigned[callId];
        if (w == null) {
          if (!offer) {
            return req.method == 'DELETE'
                ? _json({'deleted': <String>[]})
                : _json({'error': 'Unknown call'}, 404);
          }
          w = _leastLoaded();
          if (w == null) return _unavailable;
          _assigned[callId] = w;
          w.calls++;
        }
        final r = await _send(
          w,
          req,
          callId: callId,
          policy: offer && (codecPolicy != null || srtpPolicy != null)
              ? _policyFor(callId)
              : null,
        );
        if (req.method == 'DELETE' && segs.length == 2) {
          if (_assigned.remove(callId) != null) w.calls--;
        }
        return r;
    }
    return _json({'error': 'Not Found'}, 404);
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    for (final w in _workers) {
      if (w.alive && w.port != null) {
        w.port!.send('close');
        await w.closed.future
            .timeout(const Duration(seconds: 5), onTimeout: () {});
      }
      w.alive = false;
      w.isolate.kill(priority: Isolate.immediate);
    }
    for (final (_, done) in _pending.values) {
      if (!done.isCompleted) done.complete(_unavailable);
    }
    _pending.clear();
    _assigned.clear();
    _inbox.close();
    await _timeouts.close();
    await _dtmf.close();
  }
}

final class _Worker {
  _Worker(this.index, this.isolate, this.minPort, this.maxPort);

  final int index;
  final Isolate isolate;
  final int minPort;
  final int maxPort;
  SendPort? port;
  var alive = true;
  var calls = 0;
  final closed = Completer<void>();
}

final class _WorkerConfig {
  const _WorkerConfig({
    required this.index,
    required this.toPool,
    required this.bindAddress,
    required this.advertisedAddress,
    required this.minPort,
    required this.maxPort,
    required this.mediaTimeoutMs,
    required this.checkIntervalMs,
    required this.codecs,
    required this.srtp,
  });

  final int index;
  final SendPort toPool;
  final String bindAddress;
  final String advertisedAddress;
  final int minPort;
  final int maxPort;
  final int mediaTimeoutMs;
  final int checkIntervalMs;
  final bool codecs;
  final bool srtp;
}

/// A worker isolate: one [InProcessMediaEngine] serving requests in
/// order.
Future<void> _workerMain(_WorkerConfig c) async {
  final inbox = ReceivePort();
  // Per call, the policies that came with its latest offer.
  final policies = <String, Map<Object?, Object?>>{};
  Map<Object?, Object?>? side(String callId, bool caller) =>
      policies[callId]?[caller ? 'caller' : 'callee'] as Map<Object?, Object?>?;

  final engine = InProcessMediaEngine(
    pool: RtpPortPool(
      bindAddress: InternetAddress(c.bindAddress),
      minPort: c.minPort,
      maxPort: c.maxPort,
    ),
    advertisedAddress: InternetAddress(c.advertisedAddress),
    mediaTimeout: Duration(milliseconds: c.mediaTimeoutMs),
    checkInterval: Duration(milliseconds: c.checkIntervalMs),
    codecPolicy: !c.codecs
        ? null
        : (callId, {required caller}) =>
            (side(callId, caller)?['codecs'] as List<Object?>?)
                ?.map((n) => AudioCodec.byName(n! as String))
                .whereType<AudioCodec>()
                .toList(),
    srtpPolicy: !c.srtp
        ? null
        : (callId, {required caller}) {
            final name = side(callId, caller)?['srtp'] as String?;
            return name == null ? null : MediaSecurity.values.byName(name);
          },
  );
  engine.mediaTimeouts.listen((id) => c.toPool.send(('timeout', id)));
  engine.dtmf.listen(
    (d) => c.toPool.send((
      'dtmf',
      d.callId,
      d.caller,
      d.digit,
      d.duration.inMilliseconds,
      d.at.microsecondsSinceEpoch,
      d.inband,
    )),
  );
  c.toPool.send(('ready', c.index, inbox.sendPort));

  await for (final msg in inbox) {
    switch (msg) {
      case (
          final int id,
          final String method,
          final String path,
          final Map<Object?, Object?>? body,
          final String? callId,
          final Map<Object?, Object?>? policy,
        ):
        if (callId != null && policy != null) policies[callId] = policy;
        RtpengineResponse r;
        try {
          r = await engine.request(
            RtpengineRequest(
              method: method,
              path: path,
              body: body?.cast<String, Object?>(),
            ),
          );
        } catch (e) {
          r = RtpengineResponse(
            statusCode: 500,
            bodyBytes: Uint8List.fromList(
              utf8.encode(jsonEncode({'error': 'media worker: $e'})),
            ),
          );
        }
        if (method == 'DELETE' && callId != null) policies.remove(callId);
        c.toPool.send((id, r.statusCode, r.bodyBytes));
      case 'close':
        await engine.close();
        c.toPool.send(('closed', c.index));
        inbox.close();
    }
  }
}
