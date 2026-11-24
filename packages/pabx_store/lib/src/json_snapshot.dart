import 'dart:convert';
import 'dart:io';

import 'package:pabx_core/pabx_core.dart';

import 'in_memory_store.dart';
import 'repositories.dart';

/// Saves and loads a whole [PabxStore] as one JSON document.
///
/// ```json
/// {"version": 1, "extensions": [...], "trunks": [...], "inboundRoutes": [...]}
/// ```
///
/// Writes go to a temporary file that is then renamed over the target,
/// so a crash never leaves a half-written snapshot.
final class JsonSnapshot {
  const JsonSnapshot(this.file);

  final File file;

  static const version = 1;

  Future<void> save(PabxStore store) async {
    final doc = <String, Object?>{
      'version': version,
      'extensions': [
        for (final e in await store.extensions.all()) e.toJson(),
      ],
      'trunks': [for (final t in await store.trunks.all()) t.toJson()],
      'inboundRoutes': [
        for (final r in await store.inboundRoutes.all()) r.toJson(),
      ],
    };
    await file.parent.create(recursive: true);
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsString(
      const JsonEncoder.withIndent('  ').convert(doc),
      flush: true,
    );
    await tmp.rename(file.path);
  }

  /// Load the snapshot. A missing file yields an empty store.
  Future<InMemoryPabxStore> load() async {
    final store = InMemoryPabxStore();
    if (!await file.exists()) return store;
    final decoded = jsonDecode(await file.readAsString());
    if (decoded is! Map<String, Object?>) {
      throw const FormatException('snapshot must be a JSON object');
    }
    if (decoded['version'] != version) {
      throw FormatException(
        'unsupported snapshot version ${decoded['version']}',
      );
    }
    for (final json in _objects(decoded, 'extensions')) {
      await store.extensions.put(Extension.fromJson(json));
    }
    for (final json in _objects(decoded, 'trunks')) {
      await store.trunks.put(Trunk.fromJson(json));
    }
    for (final json in _objects(decoded, 'inboundRoutes')) {
      await store.inboundRoutes.put(InboundRoute.fromJson(json));
    }
    return store;
  }

  static Iterable<Map<String, Object?>> _objects(
    Map<String, Object?> doc,
    String key,
  ) {
    final list = doc[key] ?? const <Object?>[];
    if (list is! List<Object?> || list.any((e) => e is! Map<String, Object?>)) {
      throw FormatException('"$key" must be a list of objects');
    }
    return list.cast<Map<String, Object?>>();
  }
}
