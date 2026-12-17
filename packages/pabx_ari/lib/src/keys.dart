import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:pabx_core/pabx_core.dart';

/// SHA-256 of an API key in lower-case hex: what the config stores.
String hashAriKey(String key) => sha256.convert(utf8.encode(key)).toString();

/// Roles a key can have. `admin` allows everything; `apps:<name>` (stage
/// A3) lets a key register the application `<name>`.
abstract final class AriRoles {
  static const read = 'read';
  static const events = 'events';
  static const calls = 'calls';
  static const provision = 'provision';
  static const admin = 'admin';

  static const fixed = {read, events, calls, provision, admin};

  static bool isValid(String role) =>
      fixed.contains(role) || RegExp(r'^apps:[A-Za-z0-9_.-]+$').hasMatch(role);
}

/// An API key: a [name] for logs and audit, the SHA-256 of the key, and
/// its [roles] ([AriRoles]). A key of a [tenant] sees and controls only
/// that tenant's calls, events and records (docs/plans/MULTITENANCY.md,
/// T3); a key without one is the platform's and sees everything.
final class AriKey {
  AriKey({
    required this.name,
    required String sha256,
    required Set<String> roles,
    this.tenant,
  })  : sha256 = sha256.toLowerCase(),
        roles = Set.unmodifiable(roles) {
    if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(this.sha256)) {
      throw ArgumentError.value(sha256, 'sha256', 'must be 64 hex digits');
    }
    for (final r in roles) {
      if (!AriRoles.isValid(r)) {
        throw ArgumentError.value(r, 'roles', 'unknown role');
      }
    }
  }

  final String name;
  final String sha256;
  final Set<String> roles;

  /// The tenant the key belongs to; `null`: the platform's.
  final TenantId? tenant;

  /// Whether the key may see something of [owner] (`null`: the
  /// platform's, e.g. trunks).
  bool sees(TenantId? owner) => tenant == null || owner == tenant;

  bool allows(String role) =>
      roles.contains(AriRoles.admin) || roles.contains(role);
}

/// The configured keys. [lookup] compares hashes in constant time and
/// checks every key, so timing reveals neither a key nor which one
/// matched.
final class AriKeyring {
  AriKeyring(Iterable<AriKey> keys) : keys = List.unmodifiable(keys) {
    if (this.keys.isEmpty) throw ArgumentError('ARI needs at least one key');
    final names = {for (final k in this.keys) k.name};
    if (names.length != this.keys.length) {
      throw ArgumentError('ARI key names must be unique');
    }
  }

  final List<AriKey> keys;

  /// The key [presented] is, if any.
  AriKey? lookup(String presented) {
    final hash = hashAriKey(presented);
    AriKey? found;
    for (final k in keys) {
      if (_equal(k.sha256, hash)) found = k;
    }
    return found;
  }

  static bool _equal(String a, String b) {
    if (a.length != b.length) return false;
    var d = 0;
    for (var i = 0; i < a.length; i++) {
      d |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
    }
    return d == 0;
  }
}
