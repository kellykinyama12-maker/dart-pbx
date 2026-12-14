import 'dart:async';

import 'package:pabx_core/pabx_core.dart';
import 'package:sip_b2bua/sip_b2bua.dart';
import 'package:sip_core/sip_core.dart';

/// What busy lamps read: each extension's calls and the park slots.
/// [ExtensionActivity] for one isolate's calls; `MergedActivity` for
/// calls spread over call workers.
abstract interface class ActivityView {
  /// Fires (coalesced) after any change.
  Stream<void> get changes;

  /// What [number] is doing, one entry per call it is in or ringing for.
  List<ExtensionDialog> dialogsOf(ExtensionNumber number);

  /// The call parked in [slot], if any.
  String? parkedAt(String slot);

  /// Who waits in parked call [callId] (the side that didn't park it).
  NameAddr? parkedIdentity(String callId);

  /// Call [callId]'s parties now; `null` for an unknown call.
  CallState? callState(String callId);
}

/// The parties of a call, as [ActivityView] queries see them.
abstract interface class CallState {
  ExtensionNumber? get caller;
  NameAddr? get callerIdentity;
  bool get answered;
  ExtensionNumber? get answeredBy;
  NameAddr? get calleeIdentity;

  /// The extensions rung for the call (while unanswered).
  Iterable<ExtensionNumber> get ringingAt;
}

/// One call's [CallState] at a moment, with its park slot: what a call
/// worker reports to the main isolate (it can be sent between isolates).
final class CallSnapshot implements CallState {
  const CallSnapshot({
    this.caller,
    this.callerIdentity,
    this.answered = false,
    this.answeredBy,
    this.calleeIdentity,
    this.ringingAt = const [],
    this.parkedIn,
    this.parkedIdentity,
  });

  @override
  final ExtensionNumber? caller;
  @override
  final NameAddr? callerIdentity;
  @override
  final bool answered;
  @override
  final ExtensionNumber? answeredBy;
  @override
  final NameAddr? calleeIdentity;
  @override
  final List<ExtensionNumber> ringingAt;

  /// The park slot the call waits in, if parked.
  final String? parkedIn;

  /// Who waits in it, when parked.
  final NameAddr? parkedIdentity;
}

/// [number]'s dialogs among [calls] (Call-ID, state), for busy lamps.
List<ExtensionDialog> dialogsIn(
  Iterable<(String, CallState)> calls,
  ExtensionNumber number,
) =>
    [
      for (final (id, c) in calls)
        if (c.caller == number)
          ExtensionDialog(
            callId: id,
            outgoing: true,
            answered: c.answered,
            remote: c.answered ? c.calleeIdentity : null,
          )
        else if (c.answered && c.answeredBy == number)
          ExtensionDialog(
            callId: id,
            outgoing: false,
            answered: true,
            remote: c.callerIdentity,
          )
        else if (!c.answered && c.ringingAt.contains(number))
          ExtensionDialog(
            callId: id,
            outgoing: false,
            answered: false,
            remote: c.callerIdentity,
          ),
    ];

/// The first (oldest) unanswered call among [calls] ringing an extension
/// [at] accepts, not placed by [notFrom].
String? ringingCallIn(
  Iterable<(String, CallState)> calls,
  bool Function(ExtensionNumber number) at, {
  ExtensionNumber? notFrom,
}) {
  for (final (id, call) in calls) {
    if (call.answered || (notFrom != null && call.caller == notFrom)) {
      continue;
    }
    if (call.ringingAt.any(at)) return id;
  }
  return null;
}

/// Which extensions are in an answered call.
///
/// The router records, per call, the calling extension and which
/// extension each dialled target belongs to; the B2BUA's call events then
/// say which target answered, who replaced whom in a transfer, and when
/// the call ended. Used for "busy" when call waiting is off, for
/// transfers, BLF and pickup.
///
/// On a call worker it knows only that worker's calls: [trackChanges]
/// collects which calls changed ([takeChanges]) for the main isolate,
/// and [setBusyElsewhere] tells [isInCall] about the other workers'.
final class ExtensionActivity implements ActivityView {
  ExtensionActivity({this.trackChanges = false});

  /// Collect changed calls for [takeChanges].
  final bool trackChanges;

  final Map<String, _Call> _calls = {};

  Iterable<(String, CallState)> get _states =>
      _calls.entries.map((e) => (e.key, e.value));

  final Set<String> _dirty = {};

  void _touch(String callId) {
    if (trackChanges) _dirty.add(callId);
  }

  /// The calls changed since the last call, with their state now (`null`:
  /// ended). Only with [trackChanges].
  List<(String, CallSnapshot?)> takeChanges() {
    final out = [for (final id in _dirty) (id, snapshot(id))];
    _dirty.clear();
    return out;
  }

  /// [callId]'s state now; `null` for an unknown call.
  CallSnapshot? snapshot(String callId) {
    final c = _calls[callId];
    if (c == null) return null;
    return CallSnapshot(
      caller: c.caller,
      callerIdentity: c.callerIdentity,
      answered: c.answered,
      answeredBy: c.answeredBy,
      calleeIdentity: c.calleeIdentity,
      ringingAt: c.answered ? const [] : c.targets.values.toSet().toList(),
      parkedIn: c.parking?.slot,
      parkedIdentity: c.parking == null ? null : parkedIdentity(callId),
    );
  }

  final Set<ExtensionNumber> _busyElsewhere = {};

  /// Whether [number] is in an answered call on another call worker.
  void setBusyElsewhere(ExtensionNumber number, {required bool busy}) =>
      busy ? _busyElsewhere.add(number) : _busyElsewhere.remove(number);

  /// Fires (asynchronously, coalesced per microtask) after any change, for
  /// busy lamps.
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

  @override
  List<ExtensionDialog> dialogsOf(ExtensionNumber number) =>
      dialogsIn(_states, number);

  @override
  CallState? callState(String callId) => _calls[callId];

  /// Called by the router for every call it routes. [callerIdentity] is
  /// who the callee sees.
  void routed(
    String callId, {
    ExtensionNumber? caller,
    NameAddr? callerIdentity,
    Map<B2buaRoute, ExtensionNumber> targets = const {},
    List<String>? callerCodecs,
    List<String>? calleeCodecs,
    SrtpPolicy callerSrtp = SrtpPolicy.optional,
    SrtpPolicy calleeSrtp = SrtpPolicy.optional,
  }) {
    _calls[callId] = _Call(Map.of(targets))
      ..caller = caller
      ..callerIdentity = callerIdentity
      ..callerCodecs = callerCodecs
      ..calleeCodecs = calleeCodecs
      ..callerSrtp = callerSrtp
      ..calleeSrtp = calleeSrtp;
    _touch(callId);
    _changed();
  }

  /// An originated call ([CallRouter.originate]): its caller answered
  /// and the PBX now rings [targets].
  void dialling(String callId, Map<B2buaRoute, ExtensionNumber> targets) {
    final call = _calls[callId];
    if (call == null) return;
    call.targets.addAll(targets);
    _touch(callId);
    _changed();
  }

  /// The codecs the caller's or the callee's side of [callId] may use
  /// ([Extension.codecs]); `null` for no restriction.
  List<String>? codecsFor(String callId, {required bool caller}) {
    final call = _calls[callId];
    return caller ? call?.callerCodecs : call?.calleeCodecs;
  }

  /// The SRTP policy of the caller's or the callee's side of [callId]
  /// ([Extension.srtp], [Trunk.srtp]); `null` for an unknown call.
  SrtpPolicy? srtpFor(String callId, {required bool caller}) {
    final call = _calls[callId];
    return caller ? call?.callerSrtp : call?.calleeSrtp;
  }

  /// Records the answer; returns the extension that answered, if any.
  /// [pickupCallId] names the INVITE that picked the call up
  /// ([pickupRequested]).
  ExtensionNumber? answered(
    String callId,
    B2buaRoute? target, {
    String? pickupCallId,
  }) {
    final call = _calls[callId];
    final pickup = pickupCallId == null ? null : _taking.remove(pickupCallId);
    if (call == null) return null;
    call.answered = true;
    if (pickup != null) {
      call
        ..answeredBy = pickup.number
        ..calleeIdentity = pickup.identity
        ..calleeCodecs = pickup.codecs
        ..calleeSrtp = pickup.srtp;
    } else {
      call
        ..answeredBy = target == null ? null : call.targets[target]
        ..calleeIdentity = target?.to;
    }
    _touch(callId);
    _changed();
    return call.answeredBy;
  }

  /// The oldest unanswered call ringing an extension [at] accepts, not
  /// placed by [notFrom]; `null` when there is none.
  String? ringingCall(
    bool Function(ExtensionNumber number) at, {
    ExtensionNumber? notFrom,
  }) =>
      ringingCallIn(_states, at, notFrom: notFrom);

  /// [number] is about to take call [targetCallId] with INVITE
  /// [callId]: a pickup, or a park retrieve.
  void taking(
    String callId, {
    required String targetCallId,
    required ExtensionNumber number,
    NameAddr? identity,
    List<String>? codecs,
    SrtpPolicy srtp = SrtpPolicy.optional,
  }) =>
      _taking[callId] = (
        target: targetCallId,
        number: number,
        identity: identity,
        codecs: codecs,
        srtp: srtp,
      );

  final Map<
      String,
      ({
        String target,
        ExtensionNumber number,
        NameAddr? identity,
        List<String>? codecs,
        SrtpPolicy srtp,
      })> _taking = {};

  @override
  String? parkedAt(String slot) => _parked[slot];
  final Map<String, String> _parked = {};

  /// Park slots in use, and their calls.
  Map<String, String> get parkedCalls => Map.unmodifiable(_parked);

  /// The router accepted parking [callId] in [slot]; [parkerIsCaller]
  /// says which side parked it.
  void parking(
    String callId, {
    required String slot,
    required bool parkerIsCaller,
  }) {
    final call = _calls[callId];
    if (call == null) return;
    call.parking = (
      slot: slot,
      parker: parkerIsCaller ? call.caller : call.answeredBy,
      parkerIsCaller: parkerIsCaller,
    );
    _parked[slot] = callId;
    _touch(callId);
  }

  /// A park the router accepted ([parking]) didn't happen: frees its
  /// slot.
  void notParking(String callId) {
    final call = _calls[callId];
    if (call != null) _unpark(call);
  }

  /// The B2BUA parked [callId]: the parker's side is empty until someone
  /// retrieves it. Returns the slot and who parked it.
  ({String slot, ExtensionNumber? parker})? parked(String callId) {
    final call = _calls[callId];
    final park = call?.parking;
    if (call == null || park == null) return null;
    if (park.parkerIsCaller) {
      call.caller = null;
    } else {
      call.answeredBy = null;
    }
    _touch(callId);
    _changed();
    return (slot: park.slot, parker: park.parker);
  }

  @override
  NameAddr? parkedIdentity(String callId) {
    final call = _calls[callId];
    final park = call?.parking;
    if (call == null || park == null) return null;
    return park.parkerIsCaller ? call.calleeIdentity : call.callerIdentity;
  }

  void _unpark(_Call call) {
    final park = call.parking;
    if (park == null) return;
    call.parking = null;
    _parked.removeWhere((_, id) => identical(_calls[id], call));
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
  /// [codecs] and [srtp] are the target's.
  void referred(
    String callId,
    Map<B2buaRoute, ExtensionNumber> targets, {
    List<String>? codecs,
    SrtpPolicy srtp = SrtpPolicy.optional,
  }) {
    _calls[callId]?.referral =
        (targets: Map.of(targets), codecs: codecs, srtp: srtp);
  }

  /// Applies a completed transfer; returns the extension now in the
  /// replaced party's place, if any.
  ExtensionNumber? transferred(
    String callId, {
    required bool callerReplaced,
    B2buaRoute? target,
    String? joinedCallId,
    String? retrieveCallId,
  }) {
    final call = _calls[callId];
    final retrieve =
        retrieveCallId == null ? null : _taking.remove(retrieveCallId);
    if (call == null) return null;
    _unpark(call);
    final ExtensionNumber? number;
    final NameAddr? identity;
    final List<String>? codecs;
    final SrtpPolicy srtp;
    if (retrieve != null) {
      number = retrieve.number;
      identity = retrieve.identity;
      codecs = retrieve.codecs;
      srtp = retrieve.srtp;
    } else if (joinedCallId != null) {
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
      srtp = joined == null
          ? SrtpPolicy.optional
          : callerStays
              ? joined.callerSrtp
              : joined.calleeSrtp;
    } else {
      final referral = call.referral;
      number = target == null ? null : referral?.targets[target];
      identity = target?.to;
      codecs = referral?.codecs;
      srtp = referral?.srtp ?? SrtpPolicy.optional;
    }
    call.referral = null;
    if (callerReplaced) {
      call
        ..caller = number
        ..callerIdentity = identity
        ..callerCodecs = codecs
        ..callerSrtp = srtp;
    } else {
      call
        ..answeredBy = number
        ..calleeIdentity = identity
        ..calleeCodecs = codecs
        ..calleeSrtp = srtp;
    }
    _touch(callId);
    _changed();
    return number;
  }

  void ended(String callId) {
    final call = _calls.remove(callId);
    if (call != null) {
      call.parking = null;
      _parked.removeWhere((_, id) => id == callId);
    }
    _taking.removeWhere((id, t) => id == callId || t.target == callId);
    if (call != null) _touch(callId);
    _changed();
  }

  Future<void> close() => _changes.close();

  /// An INVITE that was going to take a call (pickup, retrieve) failed.
  void notTaking(String callId) => _taking.remove(callId);

  /// The extension is a party to an answered call (here or, on a call
  /// worker, on another worker).
  bool isInCall(ExtensionNumber number) =>
      _busyElsewhere.contains(number) ||
      _calls.values.any(
        (c) => c.answered && (c.caller == number || c.answeredBy == number),
      );
}

final class _Call implements CallState {
  _Call(this.targets);

  final Map<B2buaRoute, ExtensionNumber> targets;
  @override
  ExtensionNumber? caller;
  @override
  NameAddr? callerIdentity;
  @override
  bool answered = false;
  @override
  ExtensionNumber? answeredBy;
  @override
  NameAddr? calleeIdentity;
  @override
  Iterable<ExtensionNumber> get ringingAt => targets.values;
  List<String>? callerCodecs;
  List<String>? calleeCodecs;
  SrtpPolicy callerSrtp = SrtpPolicy.optional;
  SrtpPolicy calleeSrtp = SrtpPolicy.optional;
  ({
    Map<B2buaRoute, ExtensionNumber> targets,
    List<String>? codecs,
    SrtpPolicy srtp,
  })? referral;
  ({String slot, ExtensionNumber? parker, bool parkerIsCaller})? parking;
}

/// One of an extension's calls, as a busy lamp shows it.
final class ExtensionDialog {
  const ExtensionDialog({
    required this.callId,
    required this.outgoing,
    required this.answered,
    this.remote,
  });

  final String callId;

  /// The extension placed the call.
  final bool outgoing;

  /// Talking (else ringing, or calling out).
  final bool answered;

  /// The other party, when known.
  final NameAddr? remote;
}
