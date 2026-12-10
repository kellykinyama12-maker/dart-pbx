/// ARI for dart_pabx: a REST and WebSocket interface modelled on the
/// Asterisk REST Interface (docs/plans/ARI.md, docs/api/openapi.yaml).
///
/// [AriServer] serves it; [AriKeyring] holds the API keys and their
/// roles; [AriEventLog] numbers and buffers events for replay.
library;

export 'src/events.dart';
export 'src/keys.dart';
export 'src/metrics.dart';
export 'src/server.dart';
