import 'package:pabx_core/pabx_core.dart';

import 'calls.dart';
import 'pbx.dart';

/// JSON of the read-only resources (A1), from [pbx] and [calls].
final class AriResources {
  AriResources(this.pbx, this.calls);

  final AriPbx pbx;
  final AriCalls calls;

  Future<List<Map<String, Object?>>> endpoints({String? technology}) async => [
        if (technology == null || technology == 'extension')
          for (final e in await pbx.extensions()) await _extension(e),
        if (technology == null || technology == 'trunk')
          for (final t in await pbx.trunks()) _trunk(t),
      ];

  Future<Map<String, Object?>?> endpoint(String technology, String id) async {
    switch (technology) {
      case 'extension':
        for (final e in await pbx.extensions()) {
          if (e.number.value == id) return _extension(e);
        }
      case 'trunk':
        for (final t in await pbx.trunks()) {
          if (t.id.value == id) return _trunk(t);
        }
    }
    return null;
  }

  Future<Map<String, Object?>> _extension(Extension e) async {
    final devices = e.enabled ? await pbx.devicesOf(e) : const <AriDevice>[];
    final f = e.forward;
    return {
      'technology': 'extension',
      'resource': e.number.value,
      'state': !e.enabled
          ? 'disabled'
          : devices.isEmpty
              ? 'offline'
              : 'online',
      'sip_user': e.sipUser.value,
      if (e.displayName != null) 'display_name': e.displayName,
      'dnd': e.dnd,
      'call_waiting': e.callWaiting,
      'forward': {
        if (f.always != null) 'always': f.always,
        if (f.busy != null) 'busy': f.busy,
        if (f.noAnswer != null) 'no_answer': f.noAnswer,
        if (f.noAnswer != null)
          'no_answer_after_seconds': f.noAnswerAfter.inSeconds,
        if (f.unreachable != null) 'unreachable': f.unreachable,
      },
      if (e.pickupGroup != null) 'pickup_group': e.pickupGroup,
      'max_devices': e.maxDevices,
      'devices': [for (final d in devices) d.toJson()],
      'channel_ids': calls.channelIdsAt('extension/${e.number.value}'),
    };
  }

  Map<String, Object?> _trunk(Trunk t) {
    final hosts = [
      for (final h in t.hosts) (host: h, state: pbx.trunkHost(t, h)),
    ];
    return {
      'technology': 'trunk',
      'resource': t.id.value,
      'state': !t.enabled
          ? 'disabled'
          : hosts.any((h) => h.state?.up ?? false)
              ? 'online'
              : hosts.every((h) => h.state == null)
                  ? 'unknown'
                  : 'offline',
      'transport': t.transport.name,
      'port': t.port,
      'hosts': [
        for (final h in hosts)
          {
            'host': h.host,
            'state': switch (h.state) {
              null => 'unknown',
              (up: true, reason: _) => 'up',
              _ => 'down',
            },
            if (h.state?.reason case final r?) 'reason': r,
          },
      ],
      'channel_ids': calls.channelIdsAt('trunk/${t.id.value}'),
    };
  }

  /// Device states, ARI style: `extension:<number>` from registrations
  /// and calls, `park:<slot>` from parked calls.
  Future<List<Map<String, Object?>>> deviceStates() async => [
        for (final e in await pbx.extensions()) await _extensionState(e),
        for (final s in pbx.parkSlots) _parkState(s),
        for (final MapEntry(:key, :value) in pbx.lamps.all.entries)
          {'name': 'custom:$key', 'state': value.wire},
      ];

  Future<Map<String, Object?>?> deviceState(String name) async {
    final i = name.indexOf(':');
    if (i < 0) return null;
    final kind = name.substring(0, i);
    final id = name.substring(i + 1);
    switch (kind) {
      case 'extension':
        for (final e in await pbx.extensions()) {
          if (e.number.value == id) return _extensionState(e);
        }
      case 'park':
        if (pbx.parkSlots.contains(id)) return _parkState(id);
      case 'custom':
        if (pbx.lamps[id] case final state?) {
          return {'name': name, 'state': state.wire};
        }
    }
    return null;
  }

  Future<Map<String, Object?>> _extensionState(Extension e) async {
    final String state;
    if (!e.enabled || (await pbx.devicesOf(e)).isEmpty) {
      state = 'UNAVAILABLE';
    } else {
      final dialogs = pbx.activity.dialogsOf(e.number);
      final inUse = dialogs.any((d) => d.answered || d.outgoing);
      final ringing = dialogs.any((d) => !d.answered && !d.outgoing);
      state = switch ((inUse, ringing)) {
        (true, true) => 'RINGINUSE',
        (true, false) => 'INUSE',
        (false, true) => 'RINGING',
        (false, false) => 'NOT_INUSE',
      };
    }
    return {'name': 'extension:${e.number.value}', 'state': state};
  }

  Map<String, Object?> _parkState(String slot) => {
        'name': 'park:$slot',
        'state': pbx.activity.parkedAt(slot) == null ? 'NOT_INUSE' : 'INUSE',
      };
}
