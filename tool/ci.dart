// CI gate for the dart_pabx workspace.
//
//   dart run tool/ci.dart             format check, analyze, unit tests
//   dart run tool/ci.dart --all       also loopback tests
//   dart run tool/ci.dart --interop   also the flutter_sip_ua interop suite
//                                     (needs the Flutter SDK)
//
// Run from the workspace root. Exits non-zero on the first failing step.

import 'dart:io';

Future<void> main(List<String> args) async {
  final all = args.contains('--all');
  final interop = args.contains('--interop');
  final packages = Directory('packages')
      .listSync()
      .whereType<Directory>()
      .toList()
    ..sort((a, b) => a.path.compareTo(b.path));

  await _step('format', 'dart', [
    'format',
    '--output=none',
    '--set-exit-if-changed',
    'packages',
    'tool',
  ]);
  await _step('analyze', 'dart', ['analyze', '--fatal-infos', 'packages']);

  final excluded = [
    if (!all) ...['-x', 'loopback'],
    ...['-x', 'interop', '-x', 'soak', '-x', 'perf'],
  ];
  for (final pkg in packages) {
    if (!Directory('${pkg.path}/test').existsSync()) continue;
    final name = pkg.uri.pathSegments.where((s) => s.isNotEmpty).last;
    await _step(
        'test $name',
        'dart',
        [
          'test',
          ...excluded,
        ],
        workingDirectory: pkg.path);
  }
  if (interop) {
    // Real flutter_sip_ua phones against the real server; needs Flutter.
    await _step('interop flutter_sip_ua', 'flutter', ['test'],
        workingDirectory: 'interop/flutter_sip_ua');
  }
  stdout.writeln('CI passed.');
}

Future<void> _step(
  String label,
  String exe,
  List<String> args, {
  String? workingDirectory,
}) async {
  stdout.writeln('==> $label');
  final proc = await Process.start(
    exe,
    args,
    workingDirectory: workingDirectory,
    runInShell: true,
    mode: ProcessStartMode.inheritStdio,
  );
  final code = await proc.exitCode;
  if (code != 0) {
    stderr.writeln('FAILED: $label (exit $code)');
    exit(code);
  }
}
