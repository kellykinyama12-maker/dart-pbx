// A live text wallboard of a dart_pabx, built on its ARI alone:
// extensions with lamps and devices, trunks with host states, calls in
// progress. Redraws when anything happens.
//
//   dart run pabx_ari_client:ari_wallboard --url https://pbx.example.com:8088/ari \
//       --key KEY [--once] [--insecure]
//
// The key can also come from ARI_KEY. It needs the read and events roles
// (--once: read only).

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
    stderr.writeln('usage: ari_wallboard --url https://host:8088/ari '
        '--key KEY [--once] [--insecure]');
    exitCode = 64;
    return;
  }
  final ari = AriClient(
    Uri.parse(url),
    apiKey: key,
    allowBadCertificates: args.contains('--insecure'),
  );
  try {
    if (args.contains('--once')) {
      stdout.write(await renderWallboard(ari));
      return;
    }
    Future<void> draw() async {
      final board = await renderWallboard(ari);
      // Clear the screen and draw from the top left.
      stdout.write('\x1B[2J\x1B[H$board');
    }

    await draw();
    final done = Completer<void>();
    Timer? pending;
    final sub = ari.events().listen(
      (_) {
        // Several events usually come together: draw once after them.
        pending?.cancel();
        pending = Timer(const Duration(milliseconds: 200), () {
          unawaited(draw().catchError((Object e) => stderr.writeln('$e')));
        });
      },
      onError: (Object e) {
        stderr.writeln('ari_wallboard: $e');
        exitCode = 1;
        if (!done.isCompleted) done.complete();
      },
    );
    // Durations change even when nothing happens.
    final tick = Timer.periodic(const Duration(seconds: 5), (_) {
      unawaited(draw().catchError((Object e) => stderr.writeln('$e')));
    });
    final sigint = ProcessSignal.sigint.watch().listen((_) {
      if (!done.isCompleted) done.complete();
    });
    await done.future;
    tick.cancel();
    pending?.cancel();
    await sub.cancel();
    await sigint.cancel();
  } on AriException catch (e) {
    stderr.writeln('ari_wallboard: $e');
    exitCode = 1;
  } finally {
    ari.close();
  }
}
