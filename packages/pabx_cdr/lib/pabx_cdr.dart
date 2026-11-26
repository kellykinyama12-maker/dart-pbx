/// Call detail records for dart_pabx.
///
/// [CdrRecorder] turns the PBX's call events into one [CdrRecord] per
/// call (start, answer, end, disposition, who answered, transfers) and
/// writes each finished record to its sinks: a CSV file
/// ([CsvCdrSink]), a JSON webhook ([WebhookCdrSink]) or a callback.
library;

export 'src/record.dart';
export 'src/recorder.dart';
export 'src/sinks.dart';
