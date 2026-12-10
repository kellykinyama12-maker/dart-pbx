// Tails a dart_pabx's ARI event stream, one JSON event per line.
//
//   dart run pabx_ari_client:ari_events --url https://pbx.example.com:8088/ari \
//       --key KEY [--subscribe calls,registrations] [--insecure]
//
// The key can also come from the ARI_KEY environment variable (keeps it
// out of the shell history). Reconnects by itself; missed events are
// replayed. Ctrl-C to stop.

import 'dart:async';
import 'dart:io';

import 'package:pabx_ari_client/pabx_ari_client.dart';

Future<void> main(List<String> args) async {
  String? opt(String name) {
    final i = args.indexOf('--$name');
    return i >= 0 && i + 1 < args.length ? args[i + 1] : null;
  }

  final url = opt('url');
  final key = opt('key') ?? Platform.environment['ARI_KEY'];
  if (url == null || key == null) {
    stderr.writeln('usage: ari_events --url https://host:8088/ari '
        '--key KEY [--subscribe calls,registrations] [--insecure]');
    exitCode = 64;
    return;
  }
  final client = AriClient(
    Uri.parse(url),
    apiKey: key,
    allowBadCertificates: args.contains('--insecure'),
  );
  final subscribe = opt('subscribe')?.split(',').toSet();
  final done = Completer<void>();
  final sub = client.events(subscribe: subscribe).listen(
    stdout.writeln,
    onError: (Object e) {
      stderr.writeln('ari_events: $e');
      exitCode = 1;
      if (!done.isCompleted) done.complete();
    },
    onDone: () {
      if (!done.isCompleted) done.complete();
    },
  );
  final sigint = ProcessSignal.sigint.watch().listen((_) {
    if (!done.isCompleted) done.complete();
  });
  await done.future;
  await sub.cancel();
  await sigint.cancel();
  client.close();
}
