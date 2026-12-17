import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:pabx_core/pabx_core.dart';

import 'record.dart';

/// Where finished [CdrRecord]s go. [write] failures are reported through
/// [CdrRecorder.onError] and don't stop the recorder.
abstract interface class CdrSink {
  Future<void> write(CdrRecord record);

  /// Finishes pending writes and releases resources.
  Future<void> close();
}

/// Passes on only [tenant]'s records to [inner]: a tenant's own CSV or
/// webhook (docs/plans/MULTITENANCY.md, T3).
final class TenantCdrSink implements CdrSink {
  TenantCdrSink(this.tenant, this.inner);

  final TenantId tenant;
  final CdrSink inner;

  @override
  Future<void> write(CdrRecord record) async {
    if (record.tenant == tenant) await inner.write(record);
  }

  @override
  Future<void> close() => inner.close();
}

/// Calls [onRecord] for every record, e.g. to log it.
final class CallbackCdrSink implements CdrSink {
  CallbackCdrSink(this.onRecord);

  final FutureOr<void> Function(CdrRecord record) onRecord;

  @override
  Future<void> write(CdrRecord record) async => onRecord(record);

  @override
  Future<void> close() async {}
}

/// Appends one RFC 4180 row per record to [file], flushed to disk before
/// [write] completes. A header row ([CdrRecord.csvHeader]) starts a new or
/// empty file.
final class CsvCdrSink implements CdrSink {
  CsvCdrSink(this.file);

  final File file;
  Future<void> _tail = Future.value();

  @override
  Future<void> write(CdrRecord record) {
    final done = _tail.then((_) => _append(record));
    _tail = done.catchError((Object _) {});
    return done;
  }

  Future<void> _append(CdrRecord record) async {
    final fresh = !await file.exists() || await file.length() == 0;
    if (fresh) await file.parent.create(recursive: true);
    final text = StringBuffer();
    if (fresh) text.write(csvLine(CdrRecord.csvHeader));
    text.write(csvLine(record.toCsvRow()));
    await file.writeAsString(
      text.toString(),
      mode: FileMode.append,
      flush: true,
    );
  }

  @override
  Future<void> close() => _tail;

  /// [cells] as one CRLF-terminated CSV line, quoting cells that contain
  /// a comma, quote or line break.
  static String csvLine(List<String> cells) => '${[
        for (final c in cells)
          c.contains(RegExp(r'[",\r\n]')) ? '"${c.replaceAll('"', '""')}"' : c,
      ].join(',')}\r\n';
}

/// The webhook answered with a status that retrying won't fix.
final class CdrWebhookException implements Exception {
  const CdrWebhookException(this.message);
  final String message;

  @override
  String toString() => 'CdrWebhookException: $message';
}

/// POSTs each record as JSON ([CdrRecord.toJson]) to [url], one at a
/// time in order.
///
/// Network errors, timeouts, 429 and 5xx are retried with exponential
/// backoff, up to [maxAttempts] per record; other non-2xx statuses fail
/// the record at once. [close] waits up to [closeTimeout] for the queue.
final class WebhookCdrSink implements CdrSink {
  WebhookCdrSink(
    this.url, {
    HttpClient? client,
    this.headers = const {},
    this.maxAttempts = 5,
    this.initialBackoff = const Duration(seconds: 1),
    this.maxBackoff = const Duration(minutes: 1),
    this.timeout = const Duration(seconds: 10),
    this.closeTimeout = const Duration(seconds: 10),
  })  : assert(maxAttempts >= 1),
        _client = client ?? HttpClient();

  final Uri url;

  /// Extra request headers, e.g. `Authorization`.
  final Map<String, String> headers;
  final int maxAttempts;
  final Duration initialBackoff;
  final Duration maxBackoff;

  /// Per attempt.
  final Duration timeout;
  final Duration closeTimeout;
  final HttpClient _client;
  Future<void> _tail = Future.value();
  bool _closed = false;

  @override
  Future<void> write(CdrRecord record) {
    if (_closed) return Future.error(StateError('webhook sink is closed'));
    final done = _tail.then((_) => _deliver(record));
    _tail = done.catchError((Object _) {});
    return done;
  }

  Future<void> _deliver(CdrRecord record) async {
    final body = utf8.encode(jsonEncode(record.toJson()));
    var backoff = initialBackoff;
    for (var attempt = 1;; attempt++) {
      Object failure;
      try {
        final status = await _post(body).timeout(timeout);
        if (status >= 200 && status < 300) return;
        if (status != 429 && status < 500) {
          throw CdrWebhookException(
            'cdr ${record.callId}: $url answered $status',
          );
        }
        failure = CdrWebhookException('$url answered $status');
      } on CdrWebhookException {
        rethrow;
      } on Object catch (e) {
        failure = e;
      }
      if (attempt >= maxAttempts || _closed) {
        throw CdrWebhookException(
          'cdr ${record.callId}: gave up after $attempt attempt(s): $failure',
        );
      }
      await Future<void>.delayed(backoff);
      backoff = backoff * 2 > maxBackoff ? maxBackoff : backoff * 2;
    }
  }

  Future<int> _post(List<int> body) async {
    final request = await _client.postUrl(url);
    request.headers.contentType = ContentType.json;
    headers.forEach(request.headers.set);
    request.contentLength = body.length;
    request.add(body);
    final response = await request.close();
    await response.drain<void>();
    return response.statusCode;
  }

  @override
  Future<void> close() async {
    await _tail.timeout(closeTimeout, onTimeout: () {});
    _closed = true;
    _client.close(force: true);
  }
}
