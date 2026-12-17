import 'dart:convert';
import 'dart:io';

import 'package:pabx_core/pabx_core.dart';

import 'in_memory_store.dart';
import 'repositories.dart';

/// Saves and loads a whole [PabxStore] as one JSON document.
///
/// ```json
/// {"version": 1, "extensions": [...], "trunks": [...], "inboundRoutes": [...],
///  "tenants": [{"id": "nexus", "domains": [...], "extensions": [...], ...}]}
/// ```
///
/// The top-level lists are the default tenant's; `tenants` (only written
/// when there are any) holds the others with their own lists.
///
/// Writes go to a temporary file that is then renamed over the target,
/// so a crash never leaves a half-written snapshot.
final class JsonSnapshot {
  const JsonSnapshot(this.file);

  final File file;

  static const version = 1;

  Future<void> save(PabxStore store) async {
    final tenants = await store.tenants.all();
    final doc = <String, Object?>{
      'version': version,
      ...await _data(store),
      if (tenants.isNotEmpty)
        'tenants': [
          for (final t in tenants)
            {
              ...t.toJson(),
              if (!t.id.isDefault) ...await _data(store.tenant(t.id)),
            },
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

  static Future<Map<String, Object?>> _data(TenantStore s) async => {
        'extensions': [for (final e in await s.extensions.all()) e.toJson()],
        'trunks': [for (final t in await s.trunks.all()) t.toJson()],
        'inboundRoutes': [
          for (final r in await s.inboundRoutes.all()) r.toJson(),
        ],
      };

  static Future<void> _load(TenantStore s, Map<String, Object?> doc) async {
    for (final json in _objects(doc, 'extensions')) {
      await s.extensions.put(Extension.fromJson(json));
    }
    for (final json in _objects(doc, 'trunks')) {
      await s.trunks.put(Trunk.fromJson(json));
    }
    for (final json in _objects(doc, 'inboundRoutes')) {
      await s.inboundRoutes.put(InboundRoute.fromJson(json));
    }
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
    await _load(store, decoded);
    for (final json in _objects(decoded, 'tenants')) {
      final tenant = Tenant.fromJson(json);
      await store.tenants.put(tenant);
      if (!tenant.id.isDefault) await _load(store.tenant(tenant.id), json);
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
