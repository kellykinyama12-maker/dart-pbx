/// Validated string value types. Each throws [FormatException] from its
/// constructor and offers a non-throwing `tryParse`.
library;

abstract base class _Token implements Comparable<_Token> {
  const _Token(this.value);

  final String value;

  @override
  bool operator ==(Object other) =>
      other.runtimeType == runtimeType &&
      other is _Token &&
      other.value == value;

  @override
  int get hashCode => Object.hash(runtimeType, value);

  @override
  int compareTo(_Token other) => value.compareTo(other.value);

  @override
  String toString() => value;
}

String _check(RegExp pattern, String value, String what) {
  if (!pattern.hasMatch(value)) {
    throw FormatException('invalid $what', value);
  }
  return value;
}

/// An internal extension number: 2 to 10 digits, e.g. `100` or `2001`.
final class ExtensionNumber extends _Token {
  ExtensionNumber(String value) : super(_check(_re, value, 'extension number'));
  const ExtensionNumber._(super.value);

  static final _re = RegExp(r'^\d{2,10}$');

  static ExtensionNumber? tryParse(String value) =>
      _re.hasMatch(value) ? ExtensionNumber._(value) : null;
}

/// A number in E.164 form: `+`, a non-zero country code digit, and up to
/// 15 digits in total.
final class E164Number extends _Token {
  E164Number(String value) : super(_check(_re, value, 'E.164 number'));
  const E164Number._(super.value);

  static final _re = RegExp(r'^\+[1-9]\d{1,14}$');

  static E164Number? tryParse(String value) =>
      _re.hasMatch(value) ? E164Number._(value) : null;

  /// Digits without the leading `+`.
  String get digits => value.substring(1);
}

/// The user part a device authenticates and registers with
/// (`sip:<user>@domain`). Letters, digits and `.`, `_`, `-`, `+`;
/// 1 to 64 characters.
final class SipUser extends _Token {
  SipUser(String value) : super(_check(_re, value, 'SIP user'));
  const SipUser._(super.value);

  static final _re = RegExp(r'^[A-Za-z0-9._+\-]{1,64}$');

  static SipUser? tryParse(String value) =>
      _re.hasMatch(value) ? SipUser._(value) : null;
}

/// Identifier of a SIP trunk: lower-case letters, digits, `-` and `_`,
/// starting with a letter or digit, at most 32 characters.
final class TrunkId extends _Token {
  TrunkId(String value) : super(_check(_re, value, 'trunk id'));
  const TrunkId._(super.value);

  static final _re = RegExp(r'^[a-z0-9][a-z0-9_\-]{0,31}$');

  static TrunkId? tryParse(String value) =>
      _re.hasMatch(value) ? TrunkId._(value) : null;
}

/// Identifier of a tenant: lower-case letters, digits and `-`, starting
/// with a letter or digit, at most 63 characters, so that it can be the
/// first label of the tenant's derived-trunk FQDN (`<id>.<base domain>`).
final class TenantId extends _Token {
  TenantId(String value) : super(_check(_re, value, 'tenant id'));
  const TenantId._(super.value);

  static final _re = RegExp(r'^[a-z0-9](?:[a-z0-9\-]{0,61}[a-z0-9])?$');

  /// The tenant of a deployment that defines none: today's configuration.
  static const defaultTenant = TenantId._('default');

  static TenantId? tryParse(String value) =>
      _re.hasMatch(value) ? TenantId._(value) : null;

  bool get isDefault => this == defaultTenant;
}
