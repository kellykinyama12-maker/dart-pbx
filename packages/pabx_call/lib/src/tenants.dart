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

/// Tenant [id]'s view of [platform], as its call router sees it: its own
/// extensions and DIDs; its own trunks, then the platform's (the default
/// tenant's, shared by every tenant). It can't reach another tenant.
final class TenantStoreView implements PabxStore {
  TenantStoreView(this.platform, this.id)
      : _scope = platform.tenant(id),
        trunks = _TenantTrunks(platform.tenant(id).trunks, platform.trunks);

  final PabxStore platform;
  final TenantStore _scope;

  @override
  final TenantId id;

  @override
  ExtensionRepository get extensions => _scope.extensions;

  @override
  InboundRouteRepository get inboundRoutes => _scope.inboundRoutes;

  @override
  final TrunkRepository trunks;

  @override
  TenantRepository get tenants => platform.tenants;

  @override
  TenantStore tenant(TenantId other) => other == id
      ? this
      : throw StateError('tenant $id cannot reach tenant $other');

  @override
  Future<TenantId?> didOwner(E164Number number) => platform.didOwner(number);
}

/// A tenant's trunks, then the platform's; writes go to the tenant's.
final class _TenantTrunks implements TrunkRepository {
  _TenantTrunks(this._own, this._shared);
  final TrunkRepository _own;
  final TrunkRepository _shared;

  @override
  Future<Trunk?> byId(TrunkId id) async =>
      await _own.byId(id) ?? await _shared.byId(id);

  @override
  Future<List<Trunk>> byHost(String host) async =>
      [...await _own.byHost(host), ...await _shared.byHost(host)];

  @override
  Future<List<Trunk>> all() async {
    final own = await _own.all();
    return [
      ...own,
      for (final t in await _shared.all())
        if (!own.any((o) => o.id == t.id)) t,
    ];
  }

  @override
  Future<void> put(Trunk trunk) => _own.put(trunk);

  @override
  Future<bool> remove(TrunkId id) => _own.remove(id);
}
