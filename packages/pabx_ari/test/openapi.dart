import 'dart:io';

import 'package:yaml/yaml.dart';

/// docs/api/openapi.yaml, and a validator for what the server sends.
final class OpenApi {
  OpenApi()
      : spec = loadYaml(
          File('../../docs/api/openapi.yaml').readAsStringSync(),
        ) as YamlMap;

  final YamlMap spec;

  YamlMap get paths => spec['paths'] as YamlMap;
  YamlMap get schemas => (spec['components'] as YamlMap)['schemas'] as YamlMap;

  YamlMap schema(String name) => schemas[name] as YamlMap;

  /// The 200 response schema of `GET [path]`.
  YamlMap okSchema(String path) => responseSchema(path, 'get', '200');

  /// The JSON schema of [method] [path]'s [status] response.
  YamlMap responseSchema(String path, String method, String status) {
    YamlMap at(YamlMap m, String key) => m[key] as YamlMap;
    final op = at(at(paths, path), method);
    final res = _resolveResponse(at(at(op, 'responses'), status));
    return at(at(at(res, 'content'), 'application/json'), 'schema');
  }

  /// Whether [method] [path] documents a [status] response.
  bool documents(String path, String method, int status) =>
      (((paths[path] as YamlMap)[method] as YamlMap)['responses'] as YamlMap)
          .containsKey('$status');

  YamlMap _resolveResponse(YamlMap r) {
    final ref = r[r'$ref'] as String?;
    if (ref == null) return r;
    return ((spec['components'] as YamlMap)['responses']
        as YamlMap)[ref.split('/').last] as YamlMap;
  }

  YamlMap _resolve(YamlMap s) {
    final ref = s[r'$ref'] as String?;
    return ref == null ? s : schema(ref.split('/').last);
  }

  /// Problems with [value] against [schemaNode]: missing required
  /// fields, wrong types or enum values, and undocumented fields, at any
  /// depth. `oneOf` branches are chosen by the discriminator: a branch
  /// named like the value, or whose property's enum has it.
  List<String> validate(Object? value, YamlMap schemaNode, String where) {
    final s = _resolve(schemaNode);
    final problems = <String>[];
    final type = s['type'];
    if (s['enum'] case final YamlList allowed? when !allowed.contains(value)) {
      problems.add('$where: $value not in $allowed');
    }
    switch (type) {
      case 'array':
        if (value is! List) return ['$where: not an array'];
        for (final (i, v) in value.indexed) {
          problems.addAll(validate(v, s['items'] as YamlMap, '$where[$i]'));
        }
        return problems;
      case 'string':
        return value is String ? problems : ['$where: not a string'];
      case 'integer':
        return value is int ? problems : ['$where: not an integer'];
      case 'number':
        return value is num ? problems : ['$where: not a number'];
      case 'boolean':
        return value is bool ? problems : ['$where: not a boolean'];
    }
    if (type != 'object' && s['oneOf'] == null) return problems;
    if (value is! Map) return ['$where: not an object'];
    final props = <String, YamlMap>{};
    final required = <String>{};
    void take(YamlMap m) {
      for (final MapEntry(:key, :value)
          in ((m['properties'] as YamlMap?) ?? YamlMap()).entries) {
        props[key as String] = value as YamlMap;
      }
      required.addAll(((m['required'] as YamlList?) ?? YamlList()).cast());
    }

    take(s);
    if (s['oneOf'] case final YamlList branches?) {
      final prop = (s['discriminator'] as YamlMap)['propertyName'] as String;
      final tag = value[prop];
      final branch = [
        for (final b in branches) _resolve(b as YamlMap),
      ].where((b) {
        final name = ((branches.firstWhere((x) => _resolve(x as YamlMap) == b)
                as YamlMap)[r'$ref'] as String)
            .split('/')
            .last;
        final e = (((b['properties'] as YamlMap?)?[prop]) as YamlMap?)?['enum']
            as YamlList?;
        return name == tag || (e?.contains(tag) ?? false);
      }).firstOrNull;
      if (branch == null) return ['$where: no schema for $prop "$tag"'];
      take(branch);
    }
    final m = value.cast<String, Object?>();
    for (final r in required) {
      if (!m.containsKey(r)) problems.add('$where: missing required "$r"');
    }
    for (final MapEntry(:key, :value) in m.entries) {
      final p = props[key];
      if (p == null) {
        problems.add('$where: "$key" is not documented');
      } else {
        problems.addAll(validate(value, p, '$where.$key'));
      }
    }
    return problems;
  }
}
