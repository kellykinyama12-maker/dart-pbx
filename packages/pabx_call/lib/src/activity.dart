import 'package:pabx_core/pabx_core.dart';
import 'package:sip_b2bua/sip_b2bua.dart';
import 'package:sip_core/sip_core.dart';

/// Which extensions are in an answered call.
///
/// The router records, per call, the calling extension and which
/// extension each dialled target belongs to; the B2BUA's call events then
/// say which target answered, who replaced whom in a transfer, and when
/// the call ended. Used for "busy" when call waiting is off, for
/// transfers, and later for BLF and pickup.
final class ExtensionActivity {
  final Map<String, _Call> _calls = {};

  /// Called by the router for every call it routes. [callerIdentity] is
  /// who the callee sees.
  void routed(
    String callId, {
    ExtensionNumber? caller,
    NameAddr? callerIdentity,
    Map<B2buaRoute, ExtensionNumber> targets = const {},
    List<String>? callerCodecs,
    List<String>? calleeCodecs,
  }) {
    _calls[callId] = _Call(Map.of(targets))
      ..caller = caller
      ..callerIdentity = callerIdentity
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
      ..answeredBy = target == null ? null : call.targets[target]
      ..calleeIdentity = target?.to;
    return call.answeredBy;
  }

  /// The parties of answered [callId] as seen by a transfer requested
  /// by the caller's side ([fromCaller]) or the callee's; `null` when
  /// the call is unknown or unanswered.
  ({ExtensionNumber? transferor, NameAddr? transferee})? transferParties(
    String callId, {
    required bool fromCaller,
  }) {
    final call = _calls[callId];
    if (call == null || !call.answered) return null;
    return fromCaller
        ? (transferor: call.caller, transferee: call.calleeIdentity)
        : (transferor: call.answeredBy, transferee: call.callerIdentity);
  }

  /// The router accepted a blind transfer of [callId] to [targets];
  /// [codecs] are the target's [Extension.codecs].
  void referred(
    String callId,
    Map<B2buaRoute, ExtensionNumber> targets, {
    List<String>? codecs,
  }) {
    _calls[callId]?.referral = (targets: Map.of(targets), codecs: codecs);
  }

  /// Applies a completed transfer; returns the extension now in the
  /// replaced party's place, if any.
  ExtensionNumber? transferred(
    String callId, {
    required bool callerReplaced,
    B2buaRoute? target,
    String? joinedCallId,
  }) {
    final call = _calls[callId];
    if (call == null) return null;
    final ExtensionNumber? number;
    final NameAddr? identity;
    final List<String>? codecs;
    if (joinedCallId != null) {
      // The joined call's party that isn't the transferor.
      final transferor = callerReplaced ? call.caller : call.answeredBy;
      final joined = _calls[joinedCallId];
      final callerStays = joined != null && joined.caller != transferor;
      number = joined == null
          ? null
          : callerStays
              ? joined.caller
              : joined.answeredBy;
      identity = joined == null
          ? null
          : callerStays
              ? joined.callerIdentity
              : joined.calleeIdentity;
      codecs = joined == null
          ? null
          : callerStays
              ? joined.callerCodecs
              : joined.calleeCodecs;
    } else {
      final referral = call.referral;
      number = target == null ? null : referral?.targets[target];
      identity = target?.to;
      codecs = referral?.codecs;
    }
    call.referral = null;
    if (callerReplaced) {
      call
        ..caller = number
        ..callerIdentity = identity
        ..callerCodecs = codecs;
    } else {
      call
        ..answeredBy = number
        ..calleeIdentity = identity
        ..calleeCodecs = codecs;
    }
    return number;
  }

  void ended(String callId) => _calls.remove(callId);

  /// The extension is a party to an answered call.
  bool isInCall(ExtensionNumber number) => _calls.values.any(
        (c) => c.answered && (c.caller == number || c.answeredBy == number),
      );
}

final class _Call {
  _Call(this.targets);

  final Map<B2buaRoute, ExtensionNumber> targets;
  ExtensionNumber? caller;
  NameAddr? callerIdentity;
  bool answered = false;
  ExtensionNumber? answeredBy;
  NameAddr? calleeIdentity;
  List<String>? callerCodecs;
  List<String>? calleeCodecs;
  ({Map<B2buaRoute, ExtensionNumber> targets, List<String>? codecs})? referral;
}
