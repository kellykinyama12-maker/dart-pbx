// Watches a dart_pabx SIP trace.
//
//   SIP_TRACE_TOKEN=... dart run pabx_admin:sip_trace wss://sbc.example.com:8089 [--match TEXT] [--json]
//
// The token comes from the environment so it stays out of shell history.

import 'dart:convert';
import 'dart:io';

Future<void> main(List<String> args) async {
  String? option(String name) {
    final i = args.indexOf(name);
    return i >= 0 && i + 1 < args.length ? args[i + 1] : null;
  }

  final match = option('--match');
  final json = args.contains('--json');
  final positional = [
    for (final (i, a) in args.indexed)
      if (!a.startsWith('--') && (i == 0 || args[i - 1] != '--match')) a,
  ];
  final token = Platform.environment['SIP_TRACE_TOKEN'];
  if (positional.isEmpty || token == null || token.isEmpty) {
    stderr.writeln(
      'usage: SIP_TRACE_TOKEN=<token> sip_trace wss://host:port '
      '[--match TEXT] [--json]',
    );
    exitCode = 64;
    return;
  }
  final url = Uri.parse(positional.first).replace(
    path: '/sip-trace',
    queryParameters: match == null ? null : {'match': match},
  );

  final WebSocket ws;
  try {
    ws = await WebSocket.connect(
      '$url',
      headers: {'Authorization': 'Bearer $token'},
    );
  } on Object catch (e) {
    stderr.writeln('cannot connect to $url: $e');
    exitCode = 1;
    return;
  }
  stderr.writeln('connected to $url; Ctrl+C to stop');
  ProcessSignal.sigint.watch().listen((_) => ws.close());

  await for (final frame in ws) {
    if (json) {
      stdout.writeln(frame);
      continue;
    }
    final m = jsonDecode(frame as String) as Map<String, Object?>;
    final arrow = m['direction'] == 'out' ? '-->' : '<--';
    stdout
      ..writeln('${m['time']} ${m['transport']} ${m['local']} $arrow '
          '${m['remote']} (${m['size']} bytes)')
      ..writeln((m['message']! as String).replaceAll('\r\n', '\n'))
      ..writeln();
  }
  stderr.writeln('disconnected (${ws.closeCode ?? '-'})');
}
