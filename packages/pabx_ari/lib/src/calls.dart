import 'package:pabx_core/pabx_core.dart';

/// Calls in progress as ARI channels and bridges, kept from the PBX's call
/// events ([onEvent]), so it shows calls on every call worker.
///
/// Each call has a caller channel (`ch<n>a`, state `Ring` until
/// answered) and, once answered, a callee channel (`ch<n>b`) and a
/// `mixing` bridge (`br<n>`) joining them. A parked call keeps only the
/// waiting party's channel, in a `holding` bridge named after the slot.
/// A transfer changes the endpoint of the side that was replaced. IDs are
/// opaque; `call_id` is the A-leg SIP Call-ID, as in events.
final class AriCalls {
  final Map<String, _Call> _byCallId = {};
  var _next = 0;

  int get count => _byCallId.length;

  /// Calls in progress per tenant.
  Map<TenantId, int> countByTenant() {
    final out = <TenantId, int>{};
    for (final c in _byCallId.values) {
      out[c.tenant] = (out[c.tenant] ?? 0) + 1;
    }
    return out;
  }

  void onEvent(PabxEvent e) {
    switch (e) {
      case CallStarted():
        _byCallId[e.callId] = _Call(++_next, e.callId, e.at, e.to, e.tenant)
          ..caller = _Party(
            endpoint: switch ((e.callerExtension, e.fromTrunk)) {
              (final x?, _) => 'extension/${x.value}',
              (null, final t?) => 'trunk/${t.value}',
              _ => null,
            },
            number: e.callerExtension?.value ?? _user(e.from) ?? e.from,
          )
          ..toTrunk = e.toTrunk;
      case CallAnswered():
        final c = _byCallId[e.callId];
        if (c == null) return;
        c
          ..answeredAt = e.at
          ..callee = _Party(
            endpoint: switch ((e.answeredBy, c.toTrunk)) {
              (final x?, _) => 'extension/${x.value}',
              (null, final t?) => 'trunk/${t.value}',
              _ => null,
            },
            number: e.answeredBy?.value ?? c.dialled,
          );
      case CallParked():
        final c = _byCallId[e.callId];
        if (c == null) return;
        c
          ..parkSlot = e.slot
          ..parkedAt = e.at;
        // The waiting party keeps its channel; the parker left.
        if (e.callerParked) {
          c.callee = null;
        } else {
          c.caller = null;
        }
      case CallTransferred():
        final c = _byCallId[e.callId];
        if (c == null) return;
        final party = _Party(
          endpoint: e.connectedTo == null
              ? null
              : 'extension/${e.connectedTo!.value}',
          number: e.connectedTo?.value ?? 'external',
        );
        c
          ..parkSlot = null
          ..parkedAt = null;
        if (e.callerReplaced) {
          c.caller = party;
        } else {
          c.callee = party;
        }
      case CallEnded():
        _byCallId.remove(e.callId);
      case DeviceRegistered() || DeviceUnregistered() || DtmfReceived():
        break;
    }
  }

  static String? _user(String uri) =>
      RegExp(r'^sips?:([^@;>]+)@').firstMatch(uri)?.group(1);

  /// Every channel, oldest call first; only [tenant]'s when given.
  List<Map<String, Object?>> channels({String? callId, TenantId? tenant}) => [
        for (final c in _byCallId.values)
          if ((callId == null || c.callId == callId) &&
              (tenant == null || c.tenant == tenant))
            ...c.channels(),
      ];

  Map<String, Object?>? channel(String id, {TenantId? tenant}) {
    for (final c in _byCallId.values) {
      if (tenant != null && c.tenant != tenant) continue;
      for (final ch in c.channels()) {
        if (ch['id'] == id) return ch;
      }
    }
    return null;
  }

  List<Map<String, Object?>> bridges({TenantId? tenant}) => [
        for (final c in _byCallId.values)
          if (tenant == null || c.tenant == tenant)
            if (c.bridge() case final b?) b,
      ];

  Map<String, Object?>? bridge(String id, {TenantId? tenant}) {
    for (final b in bridges(tenant: tenant)) {
      if (b['id'] == id) return b;
    }
    return null;
  }

  /// The ID of [callId]'s caller or callee channel, while it has one.
  String? channelIdOf(String callId, {required bool caller}) {
    final c = _byCallId[callId];
    if (c == null || (caller ? c.caller : c.callee) == null) return null;
    return 'ch${c.n}${caller ? 'a' : 'b'}';
  }

  /// IDs of the channels at [endpoint] (`extension/100`, `trunk/teams`).
  List<String> channelIdsAt(String endpoint) => [
        for (final ch in channels())
          if (ch['endpoint'] == endpoint) ch['id']! as String,
      ];
}

final class _Party {
  _Party({required this.endpoint, required this.number});

  /// `extension/<number>` or `trunk/<id>`; null for outside parties.
  final String? endpoint;
  final String number;
}

final class _Call {
  _Call(this.n, this.callId, this.startedAt, this.dialled, this.tenant);

  final int n;
  final TenantId tenant;
  final String callId;
  final DateTime startedAt;
  final String dialled;
  TrunkId? toTrunk;
  _Party? caller;
  _Party? callee;
  DateTime? answeredAt;
  String? parkSlot;
  DateTime? parkedAt;

  String get _bridgeId => 'br$n';
  bool get _bridged => answeredAt != null || parkSlot != null;

  List<Map<String, Object?>> channels() => [
        if (caller case final p?) _channel('ch${n}a', 'caller', p, startedAt),
        if (callee case final p?)
          _channel('ch${n}b', 'callee', p, answeredAt ?? startedAt),
      ];

  Map<String, Object?> _channel(
    String id,
    String role,
    _Party party,
    DateTime created,
  ) =>
      {
        'id': id,
        if (!tenant.isDefault) 'tenant': tenant.value,
        'name': '${party.endpoint ?? 'external'}/$id',
        'state': answeredAt == null ? 'Ring' : 'Up',
        'call_id': callId,
        'role': role,
        if (party.endpoint != null) 'endpoint': party.endpoint,
        'caller': {'number': caller?.number ?? ''},
        'connected': {'number': callee?.number ?? dialled},
        'dialplan': {'exten': dialled},
        'creationtime': created.toUtc().toIso8601String(),
        if (_bridged) 'bridge_id': _bridgeId,
      };

  Map<String, Object?>? bridge() {
    if (!_bridged) return null;
    final parked = parkSlot != null;
    return {
      'id': _bridgeId,
      if (!tenant.isDefault) 'tenant': tenant.value,
      'technology': 'b2bua',
      'bridge_type': parked ? 'holding' : 'mixing',
      'bridge_class': parked ? 'park' : 'call',
      if (parked) 'name': parkSlot,
      'call_id': callId,
      'channels': [for (final ch in channels()) ch['id']],
      'creationtime': ((parked ? parkedAt : answeredAt) ?? startedAt)
          .toUtc()
          .toIso8601String(),
    };
  }
}
