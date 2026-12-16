import 'dart:async';

import 'package:pabx_core/pabx_core.dart';

import 'record.dart';
import 'sinks.dart';

/// Builds a [CdrRecord] per call from the [EventBus] and hands each
/// finished one to every sink.
///
/// A call is recorded from [CallStarted] (calls refused before routing,
/// e.g. digest challenges, never start) to [CallEnded]. Calls still in
/// progress when the recorder closes are not written.
final class CdrRecorder {
  CdrRecorder(
    EventBus bus, {
    List<CdrSink> sinks = const [],
    this.onError,
  }) : _sinks = List.of(sinks) {
    _sub = bus.events.listen(_onEvent);
  }

  final List<CdrSink> _sinks;

  /// Sink failures; they never stop recording.
  final void Function(Object error, StackTrace stack)? onError;
  late final StreamSubscription<PabxEvent> _sub;
  final Map<String, _Open> _open = {};
  final StreamController<CdrRecord> _records =
      StreamController<CdrRecord>.broadcast(sync: true);
  final Set<Future<void>> _writes = {};

  /// Every finished record, as it is handed to the sinks.
  Stream<CdrRecord> get records => _records.stream;

  /// Calls started and not yet ended.
  int get inProgress => _open.length;

  void _onEvent(PabxEvent event) {
    switch (event) {
      case CallStarted():
        _open[event.callId] = _Open(event);
      case CallAnswered(:final callId, :final answeredBy):
        final call = _open[callId];
        if (call == null || call.answeredAt != null) return;
        call
          ..answeredAt = event.at
          ..answeredBy = answeredBy
          ..pickedUp = event.pickedUp;
      case CallTransferred(:final callId, :final joinedCallId):
        final call = _open[callId];
        if (call == null) return;
        call.transfers.add(
          CdrTransfer(
            at: event.at,
            callerReplaced: event.callerReplaced,
            connectedTo: event.connectedTo,
            joinedCallId: joinedCallId,
          ),
        );
        if (joinedCallId != null) _open[joinedCallId]?.mergedInto = callId;
      case CallParked(:final callId, :final slot):
        _open[callId]?.transfers.add(
              CdrTransfer(
                at: event.at,
                callerReplaced: !event.callerParked,
                parkSlot: slot,
              ),
            );
      case CallEnded(:final callId):
        final call = _open.remove(callId);
        if (call != null) _write(call.finish(event));
      case DeviceRegistered() || DeviceUnregistered() || DtmfReceived():
        break;
    }
  }

  void _write(CdrRecord record) {
    if (!_records.isClosed) _records.add(record);
    for (final sink in _sinks) {
      late final Future<void> write;
      write = Future.sync(() => sink.write(record))
          .catchError((Object e, StackTrace st) => onError?.call(e, st))
          .whenComplete(() => _writes.remove(write));
      _writes.add(write);
    }
  }

  /// Stops recording, waits for pending writes, and closes the sinks.
  Future<void> close() async {
    await _sub.cancel();
    await Future.wait(_writes.toList());
    for (final sink in _sinks) {
      try {
        await sink.close();
      } on Object catch (e, st) {
        onError?.call(e, st);
      }
    }
    await _records.close();
  }
}

final class _Open {
  _Open(this.started);

  final CallStarted started;
  DateTime? answeredAt;
  ExtensionNumber? answeredBy;
  bool pickedUp = false;
  final List<CdrTransfer> transfers = [];
  String? mergedInto;

  CdrRecord finish(CallEnded ended) => CdrRecord(
        callId: started.callId,
        startedAt: started.at,
        answeredAt: answeredAt,
        endedAt: ended.at,
        from: started.from,
        dialled: started.to,
        callerExtension: started.callerExtension,
        fromTrunk: started.fromTrunk,
        toTrunk: started.toTrunk,
        answeredBy: answeredBy,
        pickedUp: pickedUp,
        disposition: ended.disposition,
        sipStatus: ended.sipStatus,
        transfers: List.unmodifiable(transfers),
        mergedInto: mergedInto,
        tenant: started.tenant,
      );
}
