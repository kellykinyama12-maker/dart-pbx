import 'dart:collection';

import 'package:pabx_cdr/pabx_cdr.dart';
import 'package:pabx_core/pabx_core.dart';

/// The last [capacity] call records, for `GET /ari/cdrs`. (Older ones are
/// in the CDR CSV and webhook; a queryable history comes with the SQL
/// store, P7.)
final class AriCdrLog {
  AriCdrLog({this.capacity = 10000}) {
    if (capacity < 1) throw ArgumentError.value(capacity, 'capacity');
  }

  final int capacity;
  final Queue<CdrRecord> _records = Queue();

  int get length => _records.length;

  void add(CdrRecord r) {
    _records.add(r);
    if (_records.length > capacity) _records.removeFirst();
  }

  /// Newest first: records that ended in [since]..[until] and involve
  /// [number] (caller or answering extension, dialled number, or in the
  /// caller's URI), of [tenant] when given, at most [limit].
  List<CdrRecord> query({
    DateTime? since,
    DateTime? until,
    String? number,
    int limit = 100,
    TenantId? tenant,
  }) {
    bool involves(CdrRecord r) =>
        number == null ||
        r.callerExtension?.value == number ||
        r.answeredBy?.value == number ||
        r.dialled == number ||
        r.from.contains(number);
    final out = <CdrRecord>[];
    for (final r in _records.toList().reversed) {
      if (out.length >= limit) break;
      if (since != null && r.endedAt.isBefore(since)) continue;
      if (until != null && r.endedAt.isAfter(until)) continue;
      if (tenant != null && r.tenant != tenant) continue;
      if (involves(r)) out.add(r);
    }
    return out;
  }
}
