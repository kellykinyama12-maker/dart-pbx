import 'dart:io';

/// CPU time a process has used, and time its threads spent runnable but
/// waiting for a CPU, summed over all threads (nanoseconds). From Linux's
/// `/proc/<pid>/task/*/schedstat`: "time on CPU, time waiting on a
/// runqueue, timeslices".
final class SchedSample {
  const SchedSample({required this.onCpuNs, required this.waitNs});

  static const zero = SchedSample(onCpuNs: 0, waitNs: 0);

  final int onCpuNs;
  final int waitNs;

  SchedSample operator -(SchedSample earlier) => SchedSample(
        onCpuNs: onCpuNs - earlier.onCpuNs,
        waitNs: waitNs - earlier.waitNs,
      );
}

/// Reads [SchedSample]s for this process, or `null` where `/proc` has no
/// scheduler statistics (anything but Linux).
final class SchedSampler {
  SchedSampler({
    String taskDir = '/proc/self/task',
    this.relistEvery = const Duration(seconds: 5),
  }) : _dir = Directory(taskDir);

  final Directory _dir;

  /// How often the thread list is re-read; threads rarely come and go,
  /// and listing is most of a sample's cost.
  final Duration relistEvery;

  final Stopwatch _sinceList = Stopwatch();
  List<File> _files = const [];

  /// A sampler for this process, or `null` when unsupported.
  static SchedSampler? forThisProcess() {
    if (!Platform.isLinux) return null;
    final s = SchedSampler();
    return s.sample() == null ? null : s;
  }

  /// Sums every thread's line; threads that exit mid-read are skipped
  /// (and make the next sample re-list).
  SchedSample? sample() {
    if (_files.isEmpty || _sinceList.elapsed >= relistEvery) _list();
    var cpu = 0, wait = 0, threads = 0, missing = false;
    for (final f in _files) {
      final fields = _read(f);
      if (fields == null) {
        missing = true;
        continue;
      }
      if (fields.length < 2) continue;
      final c = int.tryParse(fields[0]), w = int.tryParse(fields[1]);
      if (c == null || w == null) continue;
      cpu += c;
      wait += w;
      threads++;
    }
    if (missing) _sinceList.reset();
    return threads == 0 ? null : SchedSample(onCpuNs: cpu, waitNs: wait);
  }

  void _list() {
    try {
      _files = [
        for (final t in _dir.listSync()) File('${t.path}/schedstat'),
      ];
    } on FileSystemException {
      _files = const [];
    }
    _sinceList
      ..reset()
      ..start();
  }

  static List<String>? _read(File f) {
    try {
      return f.readAsStringSync().trim().split(RegExp(r'\s+'));
    } on FileSystemException {
      return null;
    }
  }
}
