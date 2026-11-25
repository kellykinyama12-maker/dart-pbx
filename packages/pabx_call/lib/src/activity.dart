import 'package:pabx_core/pabx_core.dart';
import 'package:sip_b2bua/sip_b2bua.dart';

/// Which extensions are in an answered call.
///
/// The router records, per call, the calling extension and which
/// extension each dialled target belongs to; the B2BUA's call events then
/// say which target answered and when the call ended. Used for "busy"
/// when call waiting is off, and later for BLF and pickup.
final class ExtensionActivity {
  final Map<String, _Call> _calls = {};

  /// Called by the router for every call it routes.
  void routed(
    String callId, {
    ExtensionNumber? caller,
    Map<B2buaRoute, ExtensionNumber> targets = const {},
    List<String>? callerCodecs,
    List<String>? calleeCodecs,
  }) {
    _calls[callId] = _Call(caller, Map.of(targets))
      ..callerCodecs = callerCodecs
      ..calleeCodecs = calleeCodecs;
  }

  /// The codecs the caller's or the callee's side of [callId] may use
  /// ([Extension.codecs]); `null` for no restriction.
  List<String>? codecsFor(String callId, {required bool caller}) {
    final call = _calls[callId];
    return caller ? call?.callerCodecs : call?.calleeCodecs;
  }

  /// Records the answer; returns the extension that answered, if any.
  ExtensionNumber? answered(String callId, B2buaRoute? target) {
    final call = _calls[callId];
    if (call == null) return null;
    call
      ..answered = true
      ..answeredBy = target == null ? null : call.targets[target];
    return call.answeredBy;
  }

  void ended(String callId) => _calls.remove(callId);

  /// The extension is a party to an answered call.
  bool isInCall(ExtensionNumber number) => _calls.values.any(
        (c) => c.answered && (c.caller == number || c.answeredBy == number),
      );
}

final class _Call {
  _Call(this.caller, this.targets);

  final ExtensionNumber? caller;
  final Map<B2buaRoute, ExtensionNumber> targets;
  bool answered = false;
  ExtensionNumber? answeredBy;
  List<String>? callerCodecs;
  List<String>? calleeCodecs;
}
