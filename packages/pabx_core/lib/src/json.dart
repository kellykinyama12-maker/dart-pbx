/// Small helpers for reading untyped JSON maps with useful errors.
library;

Never _bad(String key, String expected, Object? got) =>
    throw FormatException('"$key": expected $expected, got ${got.runtimeType}');

String readString(Map<String, Object?> json, String key) {
  final v = json[key];
  return v is String ? v : _bad(key, 'string', v);
}

String? readOptionalString(Map<String, Object?> json, String key) {
  final v = json[key];
  if (v == null) return null;
  return v is String ? v : _bad(key, 'string', v);
}

int readInt(Map<String, Object?> json, String key, {required int fallback}) {
  final v = json[key];
  if (v == null) return fallback;
  return v is int ? v : _bad(key, 'integer', v);
}

bool readBool(Map<String, Object?> json, String key, {required bool fallback}) {
  final v = json[key];
  if (v == null) return fallback;
  return v is bool ? v : _bad(key, 'boolean', v);
}

Map<String, Object?>? readOptionalMap(Map<String, Object?> json, String key) {
  final v = json[key];
  if (v == null) return null;
  return v is Map<String, Object?> ? v : _bad(key, 'object', v);
}

List<String> readStringList(Map<String, Object?> json, String key) {
  final v = json[key];
  if (v == null) return const [];
  if (v is! List<Object?> || v.any((e) => e is! String)) {
    _bad(key, 'list of strings', v);
  }
  return v.cast<String>();
}
