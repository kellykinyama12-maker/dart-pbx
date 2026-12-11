import 'client.dart';
import 'models.dart';

/// A text wallboard of a PBX, from the ARI alone: extensions with their
/// lamps and devices, trunks with their hosts, and calls in progress.
Future<String> renderWallboard(AriClient ari, {DateTime? now}) async {
  final endpoints = await ari.endpoints();
  final lamps = {for (final s in await ari.deviceStates()) s.name: s.state};
  final channels = await ari.channels();
  final bridges = await ari.bridges();
  final at = (now ?? DateTime.now()).toLocal();
  final out = StringBuffer()
    ..writeln('dart_pabx wallboard, ${_time(at)}')
    ..writeln()
    ..writeln('EXTENSIONS');
  for (final e in endpoints.where((e) => e.isExtension)) {
    final lamp = lamps['extension:${e.resource}'] ?? '?';
    final devices = [
      for (final d in e.devices)
        '${d['transport'] ?? '?'} ${d['address'] ?? ''}'.trim(),
    ];
    out.writeln(
      '  ${e.resource.padRight(6)} ${(e.displayName ?? '').padRight(14)} '
      '${_lamp(lamp).padRight(12)} '
      '${devices.isEmpty ? e.state : devices.join(', ')}',
    );
  }
  final trunks = endpoints.where((e) => !e.isExtension).toList();
  if (trunks.isNotEmpty) {
    out
      ..writeln()
      ..writeln('TRUNKS');
    for (final t in trunks) {
      final hosts = [
        for (final h in t.hosts)
          '${h['host']} ${h['state']}'
              '${h['reason'] == null ? '' : ' (${h['reason']})'}',
      ];
      out.writeln('  ${t.resource.padRight(12)} ${t.state.padRight(8)} '
          '${hosts.join(', ')}');
    }
  }
  out
    ..writeln()
    ..writeln('CALLS (${channels.map((c) => c.callId).toSet().length})');
  final byCall = <String, List<AriChannel>>{};
  for (final c in channels) {
    (byCall[c.callId] ??= []).add(c);
  }
  for (final calls in byCall.values) {
    final first = calls.first;
    final bridge = bridges.where((b) => b.callId == first.callId).firstOrNull;
    final since = bridge?.created ?? first.created;
    final status = switch (bridge) {
      null => 'ringing',
      AriBridge(bridgeClass: 'park') => 'parked in ${bridge.name}',
      _ => 'talking',
    };
    final parties = '${first.callerNumber} -> ${first.connectedNumber}';
    out.writeln(
      '  ${parties.padRight(34)} $status, '
      '${_duration(at.difference(since.toLocal()))}',
    );
  }
  return '$out';
}

String _lamp(String state) => switch (state) {
      'NOT_INUSE' => 'idle',
      'INUSE' => 'busy',
      'RINGING' => 'ringing',
      'RINGINUSE' => 'busy+ringing',
      'UNAVAILABLE' => 'unavailable',
      _ => state,
    };

String _two(int n) => n.toString().padLeft(2, '0');

String _time(DateTime t) => '${t.year}-${_two(t.month)}-${_two(t.day)} '
    '${_two(t.hour)}:${_two(t.minute)}:${_two(t.second)}';

String _duration(Duration d) {
  final s = d.inSeconds < 0 ? 0 : d.inSeconds;
  return '${s ~/ 60}:${_two(s % 60)}';
}
