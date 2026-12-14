import 'dart:async';

import 'package:pabx_core/pabx_core.dart';
import 'package:sip_core/sip_core.dart';

import 'activity.dart';

/// A change in whether [number] is in an answered call on a call worker
/// other than [worker], to push to [worker]
/// (`ExtensionActivity.setBusyElsewhere`).
typedef BusyChange = ({int worker, ExtensionNumber number, bool busy});

/// The calls of every call worker, merged on the main isolate from the
/// workers' [CallSnapshot]s (docs/plans/CONCURRENCY.md, C4 S2).
///
/// It is what busy lamps read ([ActivityView]), and what the main
/// isolate dispatches new INVITEs by: the worker that has a ringing call
/// ([ringingCall], pickup), a parked call ([workerOfParked], retrieve), or
/// an extension's latest call ([workerOf], so an attended transfer's two
/// calls meet on one worker). [apply] returns, per worker, the
/// extensions whose "in a call on another worker" changed.
final class MergedActivity implements ActivityView {
  MergedActivity(this.workers);

  final int workers;

  /// In the order calls were first reported: oldest first.
  final Map<String, ({int worker, CallSnapshot call})> _calls = {};

  /// Answered calls per extension, per worker.
  final Map<ExtensionNumber, List<int>> _answered = {};

  /// An extension's calls (as caller or answerer) and their workers, in
  /// the order they were reported.
  final Map<ExtensionNumber, Map<String, int>> _partyOf = {};

  final Map<String, String> _parked = {};

  int get callCount => _calls.length;

  Iterable<(String, CallState)> get _states =>
      _calls.entries.map((e) => (e.key, e.value.call));

  /// Worker [worker]'s state of [callId] now; `null`: the call ended.
  List<BusyChange> apply(int worker, String callId, CallSnapshot? call) {
    final old = _calls[callId];
    final touched = {
      ..._answeredParties(old?.call),
      ..._answeredParties(call),
    };
    final before = {for (final n in touched) n: _elsewhere(n)};
    if (old != null) {
      _count(old.worker, old.call, -1);
      _parked.removeWhere((_, id) => id == callId);
      for (final n in _parties(old.call)) {
        final m = _partyOf[n];
        m?.remove(callId);
        if (m != null && m.isEmpty) _partyOf.remove(n);
      }
    }
    if (call == null) {
      _calls.remove(callId);
    } else {
      _calls[callId] = (worker: worker, call: call);
      _count(worker, call, 1);
      if (call.parkedIn case final slot?) _parked[slot] = callId;
      for (final n in _parties(call)) {
        (_partyOf[n] ??= {})[callId] = worker;
      }
    }
    _changed();
    final changes = <BusyChange>[];
    for (final n in touched) {
      final after = _elsewhere(n);
      for (var w = 0; w < workers; w++) {
        if (before[n]![w] != after[w]) {
          changes.add((worker: w, number: n, busy: after[w]));
        }
      }
    }
    return changes;
  }

  /// Worker [worker] is gone: its calls are.
  List<BusyChange> dropWorker(int worker) => [
        for (final id in [
          for (final e in _calls.entries)
            if (e.value.worker == worker) e.key,
        ])
          ...apply(worker, id, null),
      ];

  static Set<ExtensionNumber> _answeredParties(CallSnapshot? c) =>
      c == null || !c.answered ? const {} : _parties(c);

  static Set<ExtensionNumber> _parties(CallSnapshot c) =>
      {if (c.caller case final n?) n, if (c.answeredBy case final n?) n};

  void _count(int worker, CallSnapshot call, int delta) {
    for (final n in _answeredParties(call)) {
      final counts = _answered[n] ??= List.filled(workers, 0);
      counts[worker] += delta;
      if (counts.every((c) => c == 0)) _answered.remove(n);
    }
  }

  /// Per worker: whether [n] is in an answered call on another worker.
  List<bool> _elsewhere(ExtensionNumber n) {
    final counts = _answered[n];
    if (counts == null) return List.filled(workers, false);
    final total = counts.fold(0, (a, b) => a + b);
    return [for (final c in counts) total - c > 0];
  }

  /// The worker that has call [callId], if it has reported it.
  int? workerOfCall(String callId) => _calls[callId]?.worker;

  /// Whether [number] is in an answered call on any worker.
  bool isInCall(ExtensionNumber number) => _answered.containsKey(number);

  /// The worker of [number]'s latest call (as caller or answerer).
  int? workerOf(ExtensionNumber number) => _partyOf[number]?.values.last;

  /// The oldest unanswered call ringing an extension [at] accepts, not
  /// placed by [notFrom], and its worker.
  ({String callId, int worker})? ringingCall(
    bool Function(ExtensionNumber number) at, {
    ExtensionNumber? notFrom,
  }) {
    final id = ringingCallIn(_states, at, notFrom: notFrom);
    return id == null ? null : (callId: id, worker: _calls[id]!.worker);
  }

  /// The worker of the call parked in [slot].
  int? workerOfParked(String slot) {
    final id = _parked[slot];
    return id == null ? null : _calls[id]?.worker;
  }

  @override
  List<ExtensionDialog> dialogsOf(ExtensionNumber number) =>
      dialogsIn(_states, number);

  @override
  String? parkedAt(String slot) => _parked[slot];

  @override
  CallState? callState(String callId) => _calls[callId]?.call;

  @override
  NameAddr? parkedIdentity(String callId) =>
      _calls[callId]?.call.parkedIdentity;

  @override
  Stream<void> get changes => _changes.stream;
  final StreamController<void> _changes = StreamController<void>.broadcast();
  bool _changePending = false;

  void _changed() {
    if (_changePending || _changes.isClosed) return;
    _changePending = true;
    scheduleMicrotask(() {
      _changePending = false;
      if (!_changes.isClosed) _changes.add(null);
    });
  }

  Future<void> close() => _changes.close();
}
