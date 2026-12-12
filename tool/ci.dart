// CI gate for the dart_pabx workspace.
//
//   dart run tool/ci.dart             format check, analyze, unit tests
//   dart run tool/ci.dart --all       also loopback tests
//   dart run tool/ci.dart --interop   also the flutter_sip_ua interop suite:
//                                     direct media, and in-process media on
//                                     worker isolates and on the main one
//                                     (needs the Flutter SDK)
//   dart run tool/ci.dart --perf      also the relay performance gate
//                                     (tool/perf_regress.dart; Linux or WSL)
//   dart run tool/ci.dart --full      everything: --all --interop --perf,
//                                     the regression protocol for every
//                                     concurrency change
//   dart run tool/ci.dart --linux     also cross-compile Linux x64 AOT
//                                     binaries into build/linux/: the server
//                                     and the relay benchmark
//
// Run from the workspace root. Exits non-zero on the first failing step.

import 'dart:io';

Future<void> main(List<String> args) async {
  final full = args.contains('--full');
  final all = full || args.contains('--all');
  final interop = full || args.contains('--interop');
  final perf = full || args.contains('--perf');
  final linux = args.contains('--linux');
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
        workingDirectory: pkg.path,
        // 79: no tests ran (e.g. a package with only loopback tests).
        okExitCodes: {0, 79});
  }
  if (interop) {
    // Every interop suite starts the server with `dart run`; after a
    // dependency change the first run rebuilds its snapshot, and several
    // suites doing that at once can miss their start-up timeout. Build it
    // once here (without a config it exits with 2 at once).
    await _step(
      'warm up pabx_server',
      'dart',
      ['run', 'pabx_server:pabx_server', '--config', 'does-not-exist.yaml'],
      okExitCodes: const {2},
    );
    // Real flutter_sip_ua phones against the real server; needs Flutter.
    // The PBX out of the media path; relaying it on worker isolates
    // (mediaWorkers: auto); relaying it on the main isolate; calls on two
    // call worker isolates (sipWorkers: 2), media relayed.
    for (final (media, workers, sipWorkers) in [
      ('direct', 'auto', '0'),
      ('inprocess', 'auto', '0'),
      ('inprocess', '0', '0'),
      ('inprocess', 'auto', '2'),
    ]) {
      await _step(
          'interop flutter_sip_ua (media $media, workers $workers, '
              'sipWorkers $sipWorkers)',
          'flutter',
          ['test'],
          workingDirectory: 'interop/flutter_sip_ua',
          environment: {
            'PBX_MEDIA': media,
            'PBX_MEDIA_WORKERS': workers,
            'PBX_SIP_WORKERS': sipWorkers,
          });
    }
  }
  if (perf) {
    await _step('perf gate', 'dart', ['run', 'tool/perf_regress.dart']);
  }
  if (linux) {
    // Dart cross-compiles AOT executables from any host (Dart >= 3.8).
    // dart compile does not create the output directory.
    Directory('build/linux').createSync(recursive: true);
    for (final (name, source) in [
      ('pabx_server', 'packages/pabx_server/bin/pabx_server.dart'),
      ('relay_bench', 'packages/pabx_media_engine/benchmark/relay_bench.dart'),
    ]) {
      await _step('linux $name', 'dart', [
        'compile',
        'exe',
        '--target-os=linux',
        '--target-arch=x64',
        source,
        '-o',
        'build/linux/$name',
      ]);
    }
  }
  stdout.writeln('CI passed.');
}

Future<void> _step(
  String label,
  String exe,
  List<String> args, {
  String? workingDirectory,
  Map<String, String>? environment,
  Set<int> okExitCodes = const {0},
}) async {
  stdout.writeln('==> $label');
  final proc = await Process.start(
    exe,
    args,
    workingDirectory: workingDirectory,
    environment: environment,
    runInShell: true,
    mode: ProcessStartMode.inheritStdio,
  );
  final code = await proc.exitCode;
  if (!okExitCodes.contains(code)) {
    stderr.writeln('FAILED: $label (exit $code)');
    exit(code);
  }
}
