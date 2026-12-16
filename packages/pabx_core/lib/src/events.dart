import 'dart:async';

import 'values.dart';

/// Something that happened in the PBX. Consumed by CDRs, the admin API
/// and presence.
sealed class PabxEvent {
  const PabxEvent(this.at, {this.tenant = TenantId.defaultTenant});
  final DateTime at;

  /// The tenant it happened in.
  final TenantId tenant;
}

final class DeviceRegistered extends PabxEvent {
  const DeviceRegistered(
    super.at, {
    super.tenant,
    required this.extension,
    required this.contact,
    required this.expires,
  });

  final ExtensionNumber extension;
  final String contact;
  final Duration expires;
}

final class DeviceUnregistered extends PabxEvent {
  const DeviceUnregistered(
    super.at, {
    super.tenant,
    required this.extension,
    required this.contact,
  });

  final ExtensionNumber extension;
  final String contact;
}

final class CallStarted extends PabxEvent {
  const CallStarted(
    super.at, {
    super.tenant,
    required this.callId,
    required this.from,
    required this.to,
    this.callerExtension,
    this.fromTrunk,
    this.toTrunk,
  });

  /// A-leg Call-ID.
  final String callId;

  /// The caller's URI as it arrived.
  final String from;

  /// What the caller dialled.
  final String to;

  /// The calling extension, for calls from a device.
  final ExtensionNumber? callerExtension;

  /// The trunk an inbound call arrived on.
  final TrunkId? fromTrunk;

  /// The trunk the dial plan sent the call out on (forwarding and ring
  /// group overflow to a trunk are not reflected here).
  final TrunkId? toTrunk;
}

final class CallAnswered extends PabxEvent {
  const CallAnswered(
    super.at, {
    super.tenant,
    required this.callId,
    this.answeredBy,
    this.pickedUp = false,
  });
  final String callId;

  /// [answeredBy] picked the call up from another phone (call pickup).
  final bool pickedUp;

  /// The extension that answered, when it was one (not a trunk). With
  /// forwarding or a ring group it can differ from the dialled number.
  final ExtensionNumber? answeredBy;
}

/// A party of an answered call was replaced by a transfer; the call
/// keeps [callId].
final class CallTransferred extends PabxEvent {
  const CallTransferred(
    super.at, {
    super.tenant,
    required this.callId,
    required this.callerReplaced,
    this.connectedTo,
    this.joinedCallId,
  });

  final String callId;

  /// The caller's side was replaced; otherwise the callee's side was.
  final bool callerReplaced;

  /// The extension now in the replaced party's place, when it is one.
  final ExtensionNumber? connectedTo;

  /// Attended transfer: the consultation call that was merged in.
  final String? joinedCallId;
}

/// A party of an answered call was parked in [slot]; [CallTransferred]
/// follows when someone retrieves it (or it rings back).
final class CallParked extends PabxEvent {
  const CallParked(
    super.at, {
    super.tenant,
    required this.callId,
    required this.slot,
    required this.callerParked,
    this.parkedBy,
  });

  final String callId;
  final String slot;

  /// The caller waits in the slot; otherwise the callee does.
  final bool callerParked;

  /// The extension that parked the call.
  final ExtensionNumber? parkedBy;
}

enum CallDisposition { answered, busy, noAnswer, cancelled, rejected, failed }

/// How a DTMF digit reached the PBX.
enum DtmfSource {
  /// RFC 4733 telephone-event in the party's media.
  rfc4733,

  /// SIP INFO (`application/dtmf-relay`, `application/dtmf`).
  info,

  /// A tone in the party's audio, heard by the PBX.
  inband,
}

/// A party of a call pressed a key. RFC 4733 and in-band digits need the
/// PBX's media engine (`media: inprocess`); SIP INFO digits don't.
final class DtmfReceived extends PabxEvent {
  const DtmfReceived(
    super.at, {
    super.tenant,
    required this.callId,
    required this.fromCaller,
    required this.digit,
    required this.duration,
    this.source = DtmfSource.rfc4733,
  });

  final String callId;

  /// The caller pressed it; otherwise the callee.
  final bool fromCaller;

  /// `0`-`9`, `*`, `#`, `A`-`D`.
  final String digit;
  final Duration duration;
  final DtmfSource source;
}

/// The digit of a SIP INFO DTMF body: `application/dtmf-relay`
/// (`Signal=5`, `Duration=160` ms) or `application/dtmf` (the digit
/// alone); `null` for anything else.
({String digit, Duration duration})? dtmfFromInfo(
  String? contentType,
  String body,
) {
  final type = contentType?.split(';').first.trim().toLowerCase();
  String? signal;
  var ms = 250;
  switch (type) {
    case 'application/dtmf-relay':
      for (final line in body.split(RegExp(r'\r?\n'))) {
        final eq = line.indexOf('=');
        if (eq < 0) continue;
        final key = line.substring(0, eq).trim().toLowerCase();
        final value = line.substring(eq + 1).trim();
        if (key == 'signal') signal = value;
        if (key == 'duration') ms = int.tryParse(value) ?? ms;
      }
    case 'application/dtmf':
      signal = body.trim();
    default:
      return null;
  }
  final digit = switch (signal?.toUpperCase()) {
    // Some phones send events by number (RFC 4733's codes).
    '10' => '*',
    '11' => '#',
    '12' => 'A',
    '13' => 'B',
    '14' => 'C',
    '15' => 'D',
    final s? when RegExp(r'^[0-9*#A-D]$').hasMatch(s) => s,
    _ => null,
  };
  return digit == null
      ? null
      : (digit: digit, duration: Duration(milliseconds: ms.clamp(0, 60000)));
}

final class CallEnded extends PabxEvent {
  const CallEnded(
    super.at, {
    super.tenant,
    required this.callId,
    required this.disposition,
    this.sipStatus,
  });

  final String callId;
  final CallDisposition disposition;

  /// Final SIP status of an unanswered call.
  final int? sipStatus;
}

/// In-process broadcast bus for [PabxEvent]s. Events emitted with no
/// listeners are dropped.
final class EventBus {
  final StreamController<PabxEvent> _controller =
      StreamController<PabxEvent>.broadcast(sync: true);

  Stream<PabxEvent> get events => _controller.stream;

  /// Events of type [T] only.
  Stream<T> on<T extends PabxEvent>() => events.where((e) => e is T).cast<T>();

  void emit(PabxEvent event) {
    if (!_controller.isClosed) _controller.add(event);
  }

  Future<void> close() => _controller.close();
}
