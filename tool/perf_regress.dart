// Performance regression gate for the media relay.
//
//   dart run tool/perf_regress.dart            compare with tool/perf_baseline.json
//   dart run tool/perf_regress.dart --update   record a new baseline (median of 3 runs)
//   dart run tool/perf_regress.dart --add      record only scenarios the baseline
//                                              lacks, keeping the others
//
// Builds the relay benchmark (packages/pabx_media_engine/benchmark/
// relay_bench.dart) and the SIP signalling benchmark (packages/
// pabx_server/benchmark/sip_bench.dart) as Linux AOT binaries and runs
// each baseline scenario. For SIP scenarios "loss" is the share of
// failed calls and latency is call setup (first INVITE to its 200). On Windows it runs the
// binary in WSL (distro from PERF_WSL_DISTRO, default Ubuntu-24.04). A
// scenario fails when it loses packets or its latency grows past the
// tolerance; a failing scenario is re-run twice and its best run counts,
// so one noisy run doesn't fail the gate. Baselines are per machine:
// record one on the machine you compare on.

import 'dart:convert';
import 'dart:io';

const _baselineFile = 'tool/perf_baseline.json';
const _binaries = {
  'relay': (
    'build/linux/relay_bench',
    'packages/pabx_media_engine/benchmark/relay_bench.dart',
  ),
  'sip': (
    'build/linux/sip_bench',
    'packages/pabx_server/benchmark/sip_bench.dart',
  ),
};

/// Latency may grow by this factor plus a fixed slack before failing.
const _p50Factor = 1.25, _p50SlackUs = 300;
const _p99Factor = 1.5, _p99SlackUs = 1500;
const _maxLoss = 0.001;

const _defaultScenarios = [
  {'name': 'bare', 'mode': 'bare', 'calls': 200, 'seconds': 10, 'load': 0},
  {'name': 'engine', 'mode': 'engine', 'calls': 200, 'seconds': 10, 'load': 0},
  {
    'name': 'engine+sip20k',
    'mode': 'engine',
    'calls': 200,
    'seconds': 10,
    'load': 20000,
  },
  {
    'name': 'transcode',
    'mode': 'transcode',
    'calls': 200,
    'seconds': 10,
    'load': 0,
  },
  {
    'name': 'pool4',
    'mode': 'pool',
    'workers': 4,
    'calls': 200,
    'seconds': 10,
    'load': 0,
  },
  {
    'name': 'pool4+sip20k',
    'mode': 'pool',
    'workers': 4,
    'calls': 200,
    'seconds': 10,
    'load': 20000,
  },
  {
    'name': 'sip300cps',
    'bench': 'sip',
    'cps': 300,
    'seconds': 10,
    'hold': 1000,
  },
  // C4: one isolate fails ~20 % of calls at 1200 cps.
  {
    'name': 'sip1000cps+w4',
    'bench': 'sip',
    'cps': 1000,
    'seconds': 10,
    'hold': 1000,
    'sipWorkers': 4,
  },
];

final class Run {
  Run(this.loss, this.p50, this.p99, this.lagP99);
  final double loss;
  final int p50;
  final int p99;
  final int lagP99;

  static final _re = RegExp(
    r'(?:loss|failed) ([\d.]+) %.*?p50 (\d+) p90 \d+ p99 (\d+).*loop lag .*?p99 ([\d.]+) max',
  );

  static Run parse(String line) {
    final m = _re.firstMatch(line);
    if (m == null) throw FormatException('unexpected benchmark output', line);
    return Run(
      double.parse(m[1]!) / 100,
      int.parse(m[2]!),
      int.parse(m[3]!),
      (double.parse(m[4]!) * 1000).round(),
    );
  }

  Map<String, Object> toJson() =>
      {'loss': loss, 'p50Us': p50, 'p99Us': p99, 'loopLagP99Us': lagP99};
}

Future<void> main(List<String> args) async {
  final update = args.contains('--update');
  final add = args.contains('--add');
  await _build();

  if (update || add) {
    final existing = add && File(_baselineFile).existsSync()
        ? (jsonDecode(File(_baselineFile).readAsStringSync())
            as Map<String, Object?>)['scenarios']! as List
        : const <Object?>[];
    final scenarios = [
      for (final s in existing) (s as Map).cast<String, Object?>(),
    ];
    final have = {for (final s in scenarios) s['name']};
    for (final s in _defaultScenarios) {
      if (have.contains(s['name'])) continue;
      final runs = [for (var i = 0; i < 3; i++) await _run(s)];
      int median(int Function(Run) f) => (runs.map(f).toList()..sort())[1];
      final m = Run(
        (runs.map((r) => r.loss).toList()..sort())[1],
        median((r) => r.p50),
        median((r) => r.p99),
        median((r) => r.lagP99),
      );
      stdout.writeln('${s['name']}: ${m.toJson()}');
      scenarios.add({...s, 'baseline': m.toJson()});
    }
    File(_baselineFile).writeAsStringSync(
      '${const JsonEncoder.withIndent('  ').convert({
            'recordedAt': DateTime.now().toUtc().toIso8601String(),
            'host': _hostDescription(),
            'scenarios': scenarios,
          })}\n',
    );
    stdout.writeln('baseline written to $_baselineFile');
    return;
  }

  final file = File(_baselineFile);
  if (!file.existsSync()) {
    stderr.writeln('no $_baselineFile: run with --update first');
    exitCode = 2;
    return;
  }
  final baseline = jsonDecode(file.readAsStringSync()) as Map<String, Object?>;
  stdout.writeln('baseline: ${baseline['host']}, ${baseline['recordedAt']}');
  if (baseline['host'] != _hostDescription()) {
    stdout
        .writeln('warning: baseline from another host (${_hostDescription()})');
  }

  var failed = false;
  stdout.writeln(
    '${'scenario'.padRight(15)} ${'p50 µs'.padLeft(16)} ${'p99 µs'.padLeft(16)}'
    ' ${'loss'.padLeft(7)}  result',
  );
  for (final s
      in (baseline['scenarios']! as List).cast<Map<String, Object?>>()) {
    final b = s['baseline']! as Map<String, Object?>;
    final p50Max = ((b['p50Us']! as int) * _p50Factor).round() + _p50SlackUs;
    final p99Max = ((b['p99Us']! as int) * _p99Factor).round() + _p99SlackUs;
    bool ok(Run r) => r.loss <= _maxLoss && r.p50 <= p50Max && r.p99 <= p99Max;

    var run = await _run(s);
    for (var retry = 0; retry < 2 && !ok(run); retry++) {
      final again = await _run(s);
      if (again.p99 + again.p50 < run.p99 + run.p50) run = again;
    }
    final pass = ok(run);
    failed |= !pass;
    stdout.writeln(
      '${(s['name']! as String).padRight(15)} '
      '${'${b['p50Us']} → ${run.p50}'.padLeft(16)} '
      '${'${b['p99Us']} → ${run.p99}'.padLeft(16)} '
      '${'${(run.loss * 100).toStringAsFixed(2)}%'.padLeft(7)}  '
      '${pass ? 'ok' : 'REGRESSION (limits p50 $p50Max, p99 $p99Max, loss ${_maxLoss * 100}%)'}',
    );
  }
  if (failed) {
    stderr.writeln('performance regression');
    exitCode = 1;
  } else {
    stdout.writeln('perf gate passed');
  }
}

Future<void> _build() async {
  Directory('build/linux').createSync(recursive: true);
  for (final (binary, source) in _binaries.values) {
    final r = await Process.run(
        'dart',
        [
          'compile',
          'exe',
          '--target-os=linux',
          '--target-arch=x64',
          source,
          '-o',
          binary,
        ],
        runInShell: true);
    if (r.exitCode != 0) {
      stderr.writeln('${r.stdout}${r.stderr}');
      exit(1);
    }
  }
}

Future<Run> _run(Map<String, Object?> s) async {
  final bench = (s['bench'] as String?) ?? 'relay';
  final binary = _binaries[bench]!.$1;
  final benchArgs = bench == 'sip'
      ? [
          '--cps',
          '${s['cps']}',
          '--seconds',
          '${s['seconds']}',
          '--hold',
          '${s['hold']}',
          '--sip-workers',
          '${s['sipWorkers'] ?? 0}',
        ]
      : [
          '--mode',
          '${s['mode']}',
          '--calls',
          '${s['calls']}',
          '--seconds',
          '${s['seconds']}',
          '--load',
          '${s['load']}',
          '--workers',
          '${s['workers'] ?? 2}',
        ];
  final ProcessResult r;
  if (Platform.isLinux) {
    r = await Process.run(binary, benchArgs, stdoutEncoding: utf8);
  } else if (Platform.isWindows) {
    r = await Process.run(
        'wsl',
        [
          '-d',
          Platform.environment['PERF_WSL_DISTRO'] ?? 'Ubuntu-24.04',
          '-e',
          _wslPath(File(binary).absolute.path),
          ...benchArgs,
        ],
        stdoutEncoding: utf8);
  } else {
    stderr.writeln('run the perf gate on Linux, or on Windows with WSL');
    exit(2);
  }
  final line = '${r.stdout}'.split('\n').lastWhere(
        (l) => l.startsWith('relay bench') || l.startsWith('sip bench'),
        orElse: () => '',
      );
  if (r.exitCode != 0 || line.isEmpty) {
    stderr.writeln('benchmark failed:\n${r.stdout}${r.stderr}');
    exit(1);
  }
  return Run.parse(line);
}

String _wslPath(String windowsPath) {
  final p = windowsPath.replaceAll(r'\', '/');
  return '/mnt/${p[0].toLowerCase()}${p.substring(2)}';
}

String _hostDescription() =>
    '${Platform.isWindows ? 'WSL2 on Windows' : Platform.operatingSystem}, '
    '${Platform.numberOfProcessors} CPUs';
