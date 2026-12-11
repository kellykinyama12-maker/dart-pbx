import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:pabx_call/pabx_call.dart';
import 'package:pabx_core/pabx_core.dart';
import 'package:pabx_store/pabx_store.dart';

/// What the PBX changes at run time and keeps across restarts
/// (`store.state`): extension features (DND, call waiting, forwarding)
/// and custom lamps set through the ARI.
///
/// ```json
/// {"version": 1, "extensions": {"100": {"dnd": true, "callWaiting": true,
///   "forward": {"busy": "101", "noAnswerSeconds": 20}}},
///  "lamps": {"night": "INUSE"}}
/// ```
///
/// Applied after the config seeds the store, so these values win over
/// the config's for those fields. Writes go to a temporary file renamed
/// over the target, one at a time.
final class PabxStateFile {
  PabxStateFile(this.file);

  final File file;
  static const version = 1;

  final Map<String, Map<String, Object?>> _extensions = {};
  final Map<String, LampState> _lamps = {};
  Future<void> _writing = Future.value();

  /// The custom lamps saved.
  Map<String, LampState> get lamps => Map.unmodifiable(_lamps);

  /// Reads the file (a missing one is empty). Throws [FormatException].
  Future<void> load() async {
    _extensions.clear();
    _lamps.clear();
    if (!await file.exists()) return;
    final doc = jsonDecode(await file.readAsString());
    if (doc is! Map<String, Object?> || doc['version'] != version) {
      throw FormatException('${file.path}: not a version $version state file');
    }
    final exts = doc['extensions'] ?? const <String, Object?>{};
    if (exts is! Map<String, Object?>) {
      throw FormatException('${file.path}: "extensions" must be an object');
    }
    for (final MapEntry(:key, :value) in exts.entries) {
      if (value is! Map<String, Object?>) {
        throw FormatException('${file.path}: extensions.$key: not an object');
      }
      _extensions[key] = value;
    }
    final lamps = doc['lamps'] ?? const <String, Object?>{};
    if (lamps is! Map<String, Object?>) {
      throw FormatException('${file.path}: "lamps" must be an object');
    }
    for (final MapEntry(:key, :value) in lamps.entries) {
      final state = value is String ? LampState.fromWire(value) : null;
      if (state == null || !CustomLamps.isValidName(key)) {
        throw FormatException('${file.path}: lamps.$key: bad lamp');
      }
      _lamps[key] = state;
    }
  }

  /// Applies the saved features to the extensions in [store]; ones whose
  /// extension is gone are dropped. Returns the numbers applied.
  Future<List<String>> applyTo(PabxStore store) async {
    final applied = <String>[];
    for (final MapEntry(:key, :value) in _extensions.entries.toList()) {
      final number = ExtensionNumber.tryParse(key);
      final e = number == null ? null : await store.extensions.byNumber(number);
      if (e == null) {
        _extensions.remove(key);
        continue;
      }
      final forward = value['forward'];
      await store.extensions.put(e.copyWith(
        dnd: value['dnd'] as bool?,
        callWaiting: value['callWaiting'] as bool?,
        forward: forward is Map<String, Object?>
            ? CallForwarding.fromJson(forward)
            : null,
      ));
      applied.add(key);
    }
    return applied;
  }

  /// Remembers [e]'s features and writes the file.
  Future<void> record(Extension e) {
    _extensions[e.number.value] = {
      'dnd': e.dnd,
      'callWaiting': e.callWaiting,
      'forward': e.forward.toJson(),
    };
    return _save();
  }

  /// Remembers the custom lamps as [lamps] has them and writes the file.
  Future<void> recordLamps(Map<String, LampState> lamps) {
    _lamps
      ..clear()
      ..addAll(lamps);
    return _save();
  }

  Future<void> _save() {
    final doc = const JsonEncoder.withIndent('  ').convert({
      'version': version,
      'extensions': _extensions,
      'lamps': {for (final e in _lamps.entries) e.key: e.value.wire},
    });
    return _writing = _writing.then((_) async {
      await file.parent.create(recursive: true);
      final tmp = File('${file.path}.tmp');
      await tmp.writeAsString(doc, flush: true);
      await tmp.rename(file.path);
    });
  }
}
