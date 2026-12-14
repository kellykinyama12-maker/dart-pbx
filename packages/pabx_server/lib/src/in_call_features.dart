import 'dart:async';

import 'package:pabx_call/pabx_call.dart';
import 'package:pabx_core/pabx_core.dart';
import 'package:pabx_dialplan/pabx_dialplan.dart';

/// Feature codes an extension presses during an answered call
/// ([FeatureCodes.inCallTransfer], [FeatureCodes.inCallPark]), from
/// [DtmfReceived] events of any source. Only an extension's side counts:
/// a trunk party's keys never drive features. The keys are still relayed
/// to the other party.
final class InCallFeatures {
  InCallFeatures({
    required this.codes,
    required this.callState,
    required this.transfer,
    required this.park,
    this.log,
    this.onError,
  });

  final FeatureCodes codes;

  /// Call [callId]'s parties now ([ActivityView.callState]).
  final CallState? Function(String callId) callState;

  /// Sends the party that stays to [dial]; the other leaves.
  final Future<void> Function(
    String callId, {
    required bool callerStays,
    required String dial,
  }) transfer;

  /// Parks the caller or the callee; returns the slot.
  final Future<String> Function(String callId, {required bool parkCaller}) park;

  final void Function(String message)? log;
  final void Function(Object error, StackTrace stack)? onError;

  final Map<(String, bool), _Keys> _keys = {};

  bool get enabled =>
      codes.inCallTransfer.isNotEmpty || codes.inCallPark.isNotEmpty;

  /// Calls with keys pressed toward a code, for tests.
  int get pending => _keys.length;

  void onEvent(PabxEvent event) {
    switch (event) {
      case DtmfReceived(:final callId, :final fromCaller, :final digit):
        _onDigit(callId, fromCaller, digit);
      case CallEnded(:final callId):
        _drop(callId, true);
        _drop(callId, false);
      default:
    }
  }

  void _onDigit(String callId, bool fromCaller, String digit) {
    if (!enabled) return;
    final state = callState(callId);
    final presser = state == null || !state.answered
        ? null
        : fromCaller
            ? state.caller
            : state.answeredBy;
    if (presser == null) return _drop(callId, fromCaller);
    final k = (callId, fromCaller);
    final keys = _keys[k] ??= _Keys();
    keys.timer?.cancel();
    if (keys.number case final number?) {
      if (digit == '#') {
        _drop(callId, fromCaller);
        if (number.isNotEmpty) _transfer(callId, fromCaller, presser, number);
        return;
      }
      if (number.length < 32 && RegExp(r'^[0-9*]$').hasMatch(digit)) {
        keys.number = '$number$digit';
      }
    } else {
      var code = '${keys.code}$digit';
      if (code == codes.inCallPark) {
        _drop(callId, fromCaller);
        return _park(callId, fromCaller, presser);
      }
      if (code == codes.inCallTransfer) {
        keys
          ..code = ''
          ..number = '';
      } else {
        bool prefix(String c) => c.isNotEmpty && c.startsWith(code);
        while (code.isNotEmpty &&
            !prefix(codes.inCallTransfer) &&
            !prefix(codes.inCallPark)) {
          code = code.substring(1);
        }
        if (code.isEmpty) return _drop(callId, fromCaller);
        keys.code = code;
      }
    }
    keys.timer = Timer(codes.inCallDigitTimeout, () {
      _drop(callId, fromCaller);
      if (keys.number case final n? when n.isNotEmpty) {
        _transfer(callId, fromCaller, presser, n);
      }
    });
  }

  void _drop(String callId, bool fromCaller) =>
      _keys.remove((callId, fromCaller))?.timer?.cancel();

  void _transfer(
    String callId,
    bool fromCaller,
    ExtensionNumber presser,
    String number,
  ) {
    log?.call('call $callId: ${presser.value} transfers the '
        '${fromCaller ? 'callee' : 'caller'} to $number (keys)');
    transfer(callId, callerStays: !fromCaller, dial: number)
        .catchError(_failed);
  }

  void _park(String callId, bool fromCaller, ExtensionNumber presser) {
    park(callId, parkCaller: !fromCaller).then(
      (slot) => log?.call('call $callId: ${presser.value} parked the '
          '${fromCaller ? 'callee' : 'caller'} in $slot (keys)'),
      onError: _failed,
    );
  }

  void _failed(Object e, StackTrace st) => onError?.call(e, st);

  void close() {
    for (final k in _keys.values) {
      k.timer?.cancel();
    }
    _keys.clear();
  }
}

final class _Keys {
  /// Keys toward a code.
  String code = '';

  /// After the transfer code: the number so far.
  String? number;

  Timer? timer;
}
