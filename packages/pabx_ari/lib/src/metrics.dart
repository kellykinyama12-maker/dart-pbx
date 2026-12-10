/// Builds Prometheus text exposition format (version 0.0.4).
final class PrometheusText {
  final StringBuffer _out = StringBuffer();

  void gauge(
    String name,
    String help,
    num value, {
    Map<String, String> labels = const {},
  }) =>
      _metric(name, 'gauge', help, value, labels);

  void counter(
    String name,
    String help,
    num value, {
    Map<String, String> labels = const {},
  }) =>
      _metric(name, 'counter', help, value, labels);

  final Set<String> _declared = {};

  void _metric(
    String name,
    String type,
    String help,
    num value,
    Map<String, String> labels,
  ) {
    if (_declared.add(name)) {
      _out
        ..writeln('# HELP $name ${help.replaceAll('\n', ' ')}')
        ..writeln('# TYPE $name $type');
    }
    final l = labels.isEmpty
        ? ''
        : '{${[
            for (final MapEntry(:key, :value) in labels.entries)
              '$key="${value.replaceAll(r'\', r'\\').replaceAll('"', r'\"')}"',
          ].join(',')}}';
    _out.writeln('$name$l $value');
  }

  /// Appends already formatted exposition text.
  void raw(String text) => _out.write(text);

  @override
  String toString() => _out.toString();
}
