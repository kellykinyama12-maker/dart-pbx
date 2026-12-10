// Click-to-dial through a dart_pabx's ARI: rings an extension's phones
// and, when one answers, dials a number as that extension. Or hangs a
// call up by one of its channel IDs.
//
//   dart run pabx_ari_client:ari_dial --url https://pbx.example.com:8088/ari \
//       --key KEY --from 100 --to 0977123456 [--insecure]
//   dart run pabx_ari_client:ari_dial --url ... --key KEY --hangup ch12a
//
// The key can also come from ARI_KEY. It needs the calls role.

import 'dart:io';

import 'package:pabx_ari_client/pabx_ari_client.dart';

Future<void> main(List<String> args) async {
  String? opt(String name) {
    final i = args.indexOf('--$name');
    return i >= 0 && i + 1 < args.length ? args[i + 1] : null;
  }

  final url = opt('url');
  final key = opt('key') ?? Platform.environment['ARI_KEY'];
  final from = opt('from');
  final to = opt('to');
  final hangup = opt('hangup');
  if (url == null ||
      key == null ||
      (hangup == null && (from == null || to == null))) {
    stderr
      ..writeln('usage: ari_dial --url https://host:8088/ari --key KEY '
          '--from EXTENSION --to NUMBER [--insecure]')
      ..writeln('       ari_dial --url ... --key KEY --hangup CHANNEL_ID');
    exitCode = 64;
    return;
  }
  final ari = AriClient(
    Uri.parse(url),
    apiKey: key,
    allowBadCertificates: args.contains('--insecure'),
  );
  try {
    if (hangup != null) {
      await ari.hangup(hangup);
      stdout.writeln('hanging up $hangup');
    } else {
      final callId = await ari.originate(from: from!, dial: to!);
      stdout.writeln('ringing $from, then $to: call $callId');
    }
  } on AriException catch (e) {
    stderr.writeln('ari_dial: $e');
    exitCode = 1;
  } finally {
    ari.close();
  }
}
