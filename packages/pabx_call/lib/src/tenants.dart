import 'package:pabx_core/pabx_core.dart';
import 'package:pabx_store/pabx_store.dart';
import 'package:sip_auth/sip_auth.dart';

/// Which tenant a SIP domain belongs to, answered synchronously from what
/// [refresh] last read (docs/plans/MULTITENANCY.md, D-017). The PBX
/// domain is the default tenant's; each tenant's [Tenant.domains] are its
/// own.
final class TenantDomains {
  TenantDomains(this.defaultDomain);

  /// The PBX's own SIP domain (`pbx.domain`): the default tenant's realm.
  final String defaultDomain;

  Map<String, TenantId> _byDomain = const {};
  Map<TenantId, String> _realms = const {};

  /// Reloads the tenants from [store].
  Future<void> refresh(PabxStore store) async {
    final byDomain = <String, TenantId>{};
    final realms = <TenantId, String>{};
    for (final t in await store.tenants.all()) {
      if (t.id.isDefault) continue;
      for (final d in t.domains) {
        byDomain[d] = t.id;
      }
      if (t.realm case final realm?) realms[t.id] = realm;
    }
    _byDomain = byDomain;
    _realms = realms;
  }

  /// The tenant SIP domain [host] belongs to; `null` when none.
  TenantId? tenantOf(String host) {
    final h = host.toLowerCase();
    if (h == defaultDomain.toLowerCase()) return TenantId.defaultTenant;
    return _byDomain[h];
  }

  /// Whether [host] is a domain the PBX serves (its own or a tenant's).
  bool serves(String host) => tenantOf(host) != null;

  /// [tenant]'s SIP domain (its phones' realm); `null` for a tenant
  /// without phones.
  String? realmOf(TenantId tenant) =>
      tenant.isDefault ? defaultDomain : _realms[tenant];
}

/// Digest credentials of extension devices in any tenant: the realm names
/// the tenant ([TenantDomains]), and only that tenant's extensions are
/// looked up.
PasswordLookup tenantPasswordLookup(PabxStore store, TenantDomains domains) =>
    (username, realm) async {
      final tenant = domains.tenantOf(realm);
      final user = SipUser.tryParse(username);
      if (tenant == null || user == null) return null;
      final extension = await store.tenant(tenant).extensions.bySipUser(user);
      if (extension == null || !extension.enabled) return null;
      return Credentials.ha1(extension.ha1);
    };
