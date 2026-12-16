import 'package:pabx_core/pabx_core.dart';

/// One transfer during a call ([CallTransferred]).
final class CdrTransfer {
  const CdrTransfer({
    required this.at,
    required this.callerReplaced,
    this.connectedTo,
    this.joinedCallId,
    this.parkSlot,
  });

  final DateTime at;

  /// The caller's side was replaced; otherwise the callee's side was.
  final bool callerReplaced;

  /// The extension that took the replaced party's place, when it is one.
  final ExtensionNumber? connectedTo;

  /// Attended transfer: the consultation call merged into this one.
  final String? joinedCallId;

  /// The replaced party parked the call in this slot (nobody took its
  /// place yet; the next transfer entry says who retrieved it).
  final String? parkSlot;

  Map<String, Object?> toJson() => {
        'at': _iso(at),
        'replaced': callerReplaced ? 'caller' : 'callee',
        if (connectedTo != null) 'connectedTo': connectedTo!.value,
        if (joinedCallId != null) 'joinedCallId': joinedCallId,
        if (parkSlot != null) 'parkSlot': parkSlot,
      };
}

/// A call detail record: one per A-leg call, written when it ends.
final class CdrRecord {
  const CdrRecord({
    required this.callId,
    required this.startedAt,
    required this.endedAt,
    required this.from,
    required this.dialled,
    required this.disposition,
    this.answeredAt,
    this.callerExtension,
    this.fromTrunk,
    this.toTrunk,
    this.answeredBy,
    this.pickedUp = false,
    this.sipStatus,
    this.transfers = const [],
    this.mergedInto,
    this.tenant = TenantId.defaultTenant,
  });

  /// The tenant the call was in.
  final TenantId tenant;

  /// A-leg Call-ID.
  final String callId;
  final DateTime startedAt;
  final DateTime? answeredAt;
  final DateTime endedAt;

  /// The caller's URI as it arrived.
  final String from;

  /// What the caller dialled.
  final String dialled;
  final ExtensionNumber? callerExtension;
  final TrunkId? fromTrunk;
  final TrunkId? toTrunk;

  /// The extension that answered (forwarding and ring groups can make it
  /// differ from [dialled]).
  final ExtensionNumber? answeredBy;

  /// [answeredBy] picked the call up from the phone it rang.
  final bool pickedUp;
  final CallDisposition disposition;

  /// Final SIP status of an unanswered call.
  final int? sipStatus;
  final List<CdrTransfer> transfers;

  /// An attended transfer merged this (consultation) call into another
  /// call, which carries on under that call's Call-ID.
  final String? mergedInto;

  bool get answered => answeredAt != null;

  /// Until answered, or until the end for an unanswered call.
  Duration get ringDuration => (answeredAt ?? endedAt).difference(startedAt);

  /// Answered to ended (the billable time); zero when never answered.
  Duration get talkDuration =>
      answeredAt == null ? Duration.zero : endedAt.difference(answeredAt!);

  /// The extensions on each side when the call ended, after transfers;
  /// `null` for a party that is not an extension (trunk, external).
  ({ExtensionNumber? caller, ExtensionNumber? callee}) get finalParties {
    var caller = callerExtension;
    var callee = answeredBy;
    for (final t in transfers) {
      if (t.callerReplaced) {
        caller = t.connectedTo;
      } else {
        callee = t.connectedTo;
      }
    }
    return (caller: caller, callee: callee);
  }

  Map<String, Object?> toJson() {
    final last = finalParties;
    return {
      // Only beside other tenants: single-tenant records stay as they were.
      if (!tenant.isDefault) 'tenant': tenant.value,
      'callId': callId,
      'startedAt': _iso(startedAt),
      if (answeredAt != null) 'answeredAt': _iso(answeredAt!),
      'endedAt': _iso(endedAt),
      'from': from,
      'dialled': dialled,
      if (callerExtension != null) 'callerExtension': callerExtension!.value,
      if (fromTrunk != null) 'fromTrunk': fromTrunk!.value,
      if (toTrunk != null) 'toTrunk': toTrunk!.value,
      if (answeredBy != null) 'answeredBy': answeredBy!.value,
      if (pickedUp) 'pickedUp': true,
      'disposition': disposition.name,
      if (sipStatus != null) 'sipStatus': sipStatus,
      'ringSeconds': _seconds(ringDuration),
      'talkSeconds': _seconds(talkDuration),
      if (last.caller != null) 'finalCaller': last.caller!.value,
      if (last.callee != null) 'finalCallee': last.callee!.value,
      'transfers': [for (final t in transfers) t.toJson()],
      if (mergedInto != null) 'mergedInto': mergedInto,
    };
  }

  /// Column names of [toCsvRow], in order.
  static const csvHeader = [
    'call_id',
    'started_at',
    'answered_at',
    'ended_at',
    'from',
    'dialled',
    'caller_extension',
    'from_trunk',
    'to_trunk',
    'answered_by',
    'picked_up',
    'disposition',
    'sip_status',
    'ring_seconds',
    'talk_seconds',
    'transfers',
    'final_caller',
    'final_callee',
    'merged_into',
  ];

  /// One CSV row; empty cells for absent values.
  List<String> toCsvRow() {
    final last = finalParties;
    return [
      callId,
      _iso(startedAt),
      answeredAt == null ? '' : _iso(answeredAt!),
      _iso(endedAt),
      from,
      dialled,
      callerExtension?.value ?? '',
      fromTrunk?.value ?? '',
      toTrunk?.value ?? '',
      answeredBy?.value ?? '',
      pickedUp ? 'yes' : '',
      disposition.name,
      sipStatus?.toString() ?? '',
      '${_seconds(ringDuration)}',
      '${_seconds(talkDuration)}',
      '${transfers.length}',
      last.caller?.value ?? '',
      last.callee?.value ?? '',
      mergedInto ?? '',
    ];
  }

  @override
  String toString() => '$callId: $from -> $dialled ${disposition.name}'
      '${sipStatus == null ? '' : ' ($sipStatus)'}'
      '${answeredBy == null ? '' : ' by $answeredBy'}'
      ', ring ${_seconds(ringDuration)}s, talk ${_seconds(talkDuration)}s'
      '${transfers.isEmpty ? '' : ', ${transfers.length} transfer(s), '
          'ended ${finalParties.caller ?? 'external'} <-> '
          '${finalParties.callee ?? 'external'}'}'
      '${mergedInto == null ? '' : ', merged into $mergedInto'}';
}

String _iso(DateTime t) => t.toUtc().toIso8601String();

/// Whole seconds, or seconds with millisecond precision.
num _seconds(Duration d) {
  final ms = d.inMilliseconds;
  return ms % 1000 == 0 ? ms ~/ 1000 : ms / 1000;
}
