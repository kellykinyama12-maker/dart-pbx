import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:math';

import 'package:pabx_call/pabx_call.dart';
import 'package:pabx_cdr/pabx_cdr.dart';
import 'package:pabx_core/pabx_core.dart';

import 'calls.dart';

/// Event categories clients subscribe to (`/events?subscribe=`).
abstract final class AriCategories {
  static const registrations = 'registrations';
  static const calls = 'calls';
  static const cdr = 'cdr';
  static const trunks = 'trunks';
  static const security = 'security';
  static const system = 'system';
  static const endpoints = 'endpoints';

  static const all = {
    registrations,
    calls,
    cdr,
    trunks,
    security,
    system,
    endpoints,
  };
}

/// One event for the stream, before it is numbered: its ARI [type], the
/// [category] it is subscribed by, when it happened, and its fields
/// (snake_case, as in ARI; nulls are left out).
final class AriEvent {
  AriEvent(
    this.type,
    this.category,
    this.at,
    Map<String, Object?> fields, {
    TenantId? tenant,
  })  : tenant = tenant == null || tenant.isDefault ? null : tenant,
        fields = {
          if (tenant != null && !tenant.isDefault) 'tenant': tenant.value,
          for (final MapEntry(:key, :value) in fields.entries)
            if (value != null) key: value,
        };

  /// The tenant it is about (`tenant` in the JSON); `null` for the
  /// default tenant and the platform (trunks, security, system).
  final TenantId? tenant;

  final String type;
  final String category;
  final DateTime at;
  final Map<String, Object?> fields;

  /// The event as sent: envelope (`type`, `timestamp`, `sequence`,
  /// `server`, `category`) and fields.
  Map<String, Object?> toJson(int sequence, String server) => {
        'type': type,
        'timestamp': at.toUtc().toIso8601String(),
        'sequence': sequence,
        'server': server,
        'category': category,
        ...fields,
      };

  /// A PBX event ([EventBus]); [calls] names a DTMF digit's channel.
  factory AriEvent.of(PabxEvent e, {AriCalls? calls}) {
    final x = _of(e, calls);
    return AriEvent(x.type, x.category, x.at, x.fields, tenant: e.tenant);
  }

  static AriEvent _of(PabxEvent e, AriCalls? calls) => switch (e) {
        DeviceRegistered(:final extension, :final contact, :final expires) =>
          AriEvent('DeviceRegistered', AriCategories.registrations, e.at, {
            'extension': extension.value,
            'contact': contact,
            'expires_seconds': expires.inSeconds,
          }),
        DeviceUnregistered(:final extension, :final contact) =>
          AriEvent('DeviceUnregistered', AriCategories.registrations, e.at, {
            'extension': extension.value,
            'contact': contact,
          }),
        CallStarted() => AriEvent('CallStarted', AriCategories.calls, e.at, {
            'call_id': e.callId,
            'from': e.from,
            'to': e.to,
            'caller_extension': e.callerExtension?.value,
            'from_trunk': e.fromTrunk?.value,
            'to_trunk': e.toTrunk?.value,
          }),
        CallAnswered() => AriEvent('CallAnswered', AriCategories.calls, e.at, {
            'call_id': e.callId,
            'answered_by': e.answeredBy?.value,
            'picked_up': e.pickedUp,
          }),
        CallTransferred() =>
          AriEvent('CallTransferred', AriCategories.calls, e.at, {
            'call_id': e.callId,
            'caller_replaced': e.callerReplaced,
            'connected_to': e.connectedTo?.value,
            'joined_call_id': e.joinedCallId,
          }),
        CallParked() => AriEvent('CallParked', AriCategories.calls, e.at, {
            'call_id': e.callId,
            'slot': e.slot,
            'caller_parked': e.callerParked,
            'parked_by': e.parkedBy?.value,
          }),
        CallEnded() => AriEvent('CallEnded', AriCategories.calls, e.at, {
            'call_id': e.callId,
            'disposition': e.disposition.name,
            'sip_status': e.sipStatus,
          }),
        DtmfReceived() =>
          AriEvent('ChannelDtmfReceived', AriCategories.calls, e.at, {
            'call_id': e.callId,
            'channel': calls?.channelIdOf(e.callId, caller: e.fromCaller),
            'role': e.fromCaller ? 'caller' : 'callee',
            'digit': e.digit,
            'duration_ms': e.duration.inMilliseconds,
            'source': e.source.name,
          }),
      };

  /// A trunk host went up or down (`TrunkMonitor.changes`).
  factory AriEvent.trunk(TrunkHostChange c, {DateTime? at}) =>
      AriEvent('TrunkHostChanged', AriCategories.trunks, at ?? DateTime.now(), {
        'trunk': c.trunk.value,
        'host': c.host,
        'up': c.up,
        'reason': c.reason,
      });

  /// An extension's features were changed ([forward] as in
  /// `/endpoints`).
  factory AriEvent.endpoint(
    Extension e, {
    required Map<String, Object?> forward,
    required DateTime at,
  }) =>
      AriEvent('EndpointChanged', AriCategories.endpoints, at, {
        'endpoint': 'extension/${e.number.value}',
        'dnd': e.dnd,
        'call_waiting': e.callWaiting,
        'forward': forward,
      });

  /// A custom lamp was set ([state]) or removed.
  factory AriEvent.deviceState(
    String name,
    String state, {
    bool removed = false,
    required DateTime at,
  }) =>
      AriEvent('DeviceStateChanged', AriCategories.endpoints, at, {
        'name': name,
        'state': state,
        if (removed) 'removed': true,
      });

  /// A finished call's record, in the CDR webhook's format.
  factory AriEvent.cdr(CdrRecord r) => AriEvent(
        'CallRecord',
        AriCategories.cdr,
        r.endedAt,
        {'cdr': r.toJson()},
        tenant: r.tenant,
      );

  /// The SIP guard saw a scanner or a failed authentication.
  factory AriEvent.guard({
    required String kind,
    required String address,
    required int port,
    required String detail,
    DateTime? at,
  }) =>
      AriEvent('GuardDetection', AriCategories.security, at ?? DateTime.now(), {
        'kind': kind,
        'address': address,
        'port': port,
        'detail': detail,
      });
}

/// A numbered event, encoded once for every client.
typedef AriFrame = ({
  int sequence,
  String category,
  String json,
  TenantId? tenant,
});

/// Numbers events, keeps the last [capacity] for clients that reconnect,
/// and streams new ones ([live]).
///
/// [server] is a random boot ID: sequence numbers restart with the PBX,
/// so a client's `since` only means something with the boot ID it came
/// from.
final class AriEventLog {
  AriEventLog({this.capacity = 10000, String? server})
      : server = server ?? _bootId() {
    if (capacity < 1) throw ArgumentError.value(capacity, 'capacity');
  }

  final int capacity;
  final String server;

  final Queue<AriFrame> _buffer = Queue();
  final StreamController<AriFrame> _live = StreamController.broadcast(
    sync: true,
  );
  var _sequence = 0;

  /// The last sequence number given (0: none yet).
  int get lastSequence => _sequence;

  /// New events, as they are added.
  Stream<AriFrame> get live => _live.stream;

  void add(AriEvent event) {
    final seq = ++_sequence;
    final frame = (
      sequence: seq,
      category: event.category,
      json: jsonEncode(event.toJson(seq, server)),
      tenant: event.tenant,
    );
    _buffer.add(frame);
    if (_buffer.length > capacity) _buffer.removeFirst();
    if (!_live.isClosed) _live.add(frame);
  }

  /// What a client that saw events up to [since] (from boot [from]) has
  /// missed: an `EventsLost` frame when some can't be replayed, then the
  /// buffered events after [since]. Nothing for a new client ([since]
  /// null).
  List<AriFrame> replay({int? since, String? from}) {
    if (since == null) return const [];
    final first = _buffer.isEmpty ? _sequence + 1 : _buffer.first.sequence;
    final otherBoot = from != null && from != server;
    if (otherBoot) {
      return [_lost(first - 1, null, null), ..._buffer];
    }
    if (since >= _sequence) return const [];
    return [
      if (since + 1 < first) _lost(first - 1, since + 1, first - 1),
      for (final f in _buffer)
        if (f.sequence > since) f,
    ];
  }

  AriFrame _lost(int sequence, int? firstLost, int? lastLost) => (
        sequence: sequence,
        tenant: null,
        category: AriCategories.system,
        json: jsonEncode(
          AriEvent('EventsLost', AriCategories.system, DateTime.now(), {
            'first_lost': firstLost,
            'last_lost': lastLost,
          }).toJson(sequence, server),
        ),
      );

  Future<void> close() => _live.close();

  static String _bootId() {
    final r = Random.secure();
    return [for (var i = 0; i < 8; i++) r.nextInt(256)]
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
  }
}
