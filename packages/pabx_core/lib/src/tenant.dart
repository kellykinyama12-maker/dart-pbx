import 'values.dart';

/// A customer the PBX serves: its own extensions, numbers, dial plan and
/// trunks, matched to SIP traffic by name, never by number
/// (docs/plans/MULTITENANCY.md, D-017).
final class Tenant {
  Tenant({
    required this.id,
    String? name,
    Iterable<String> domains = const [],
  })  : name = name ?? id.value,
        domains = List.unmodifiable(_checkDomains(domains));

  final TenantId id;

  /// Shown to people (ARI, logs, CDR exports).
  final String name;

  /// The host names its traffic is matched by, lower case: its phones'
  /// SIP domain (the digest realm) and aliases. Its derived-trunk FQDN
  /// for Teams follows from [id] and the platform's base domain.
  final List<String> domains;

  /// The SIP domain its phones register to and authenticate in (the
  /// first of [domains]); `null` for a tenant without phones.
  String? get realm => domains.firstOrNull;

  /// The derived-trunk FQDN under [baseDomain]: `<id>.<baseDomain>`.
  String derivedFqdn(String baseDomain) =>
      '${id.value}.${baseDomain.toLowerCase()}';

  static final _host = RegExp(
    r'^(?=.{1,253}$)[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?'
    r'(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)*$',
  );

  static List<String> _checkDomains(Iterable<String> domains) {
    final out = <String>[];
    for (final d in domains) {
      final h = d.trim().toLowerCase();
      if (!_host.hasMatch(h)) throw FormatException('invalid domain', d);
      if (out.contains(h)) throw FormatException('domain listed twice', d);
      out.add(h);
    }
    return out;
  }

  factory Tenant.fromJson(Map<String, Object?> json) {
    final id = json['id'];
    final name = json['name'];
    final domains = json['domains'] ?? const <Object?>[];
    if (id is! String) throw const FormatException('tenant: "id" missing');
    if (name != null && name is! String) {
      throw const FormatException('tenant: "name" must be a string');
    }
    if (domains is! List<Object?> || domains.any((d) => d is! String)) {
      throw const FormatException('tenant: "domains" must be a list of names');
    }
    return Tenant(
      id: TenantId(id),
      name: name as String?,
      domains: domains.cast<String>(),
    );
  }

  Map<String, Object?> toJson() => {
        'id': id.value,
        if (name != id.value) 'name': name,
        if (domains.isNotEmpty) 'domains': domains,
      };

  @override
  String toString() => 'tenant ${id.value}';
}
