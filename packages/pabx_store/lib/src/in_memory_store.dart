import 'package:pabx_core/pabx_core.dart';

import 'repositories.dart';

/// Process-local [PabxStore]. Used directly in tests and single-node
/// deployments, and as the in-memory side of [JsonSnapshot]. Its own
/// repositories are the default tenant's.
final class InMemoryPabxStore implements PabxStore {
  InMemoryPabxStore() {
    _scopes[TenantId.defaultTenant] = this;
    inboundRoutes = InMemoryInboundRouteRepository(
      tenant: TenantId.defaultTenant,
      owners: _didOwners,
    );
  }

  /// DID → owning tenant, across all tenants.
  final Map<E164Number, TenantId> _didOwners = {};
  final Map<TenantId, TenantStore> _scopes = {};

  @override
  TenantId get id => TenantId.defaultTenant;

  @override
  final InMemoryExtensionRepository extensions = InMemoryExtensionRepository();

  @override
  final InMemoryTrunkRepository trunks = InMemoryTrunkRepository();

  @override
  late final InMemoryInboundRouteRepository inboundRoutes;

  @override
  late final InMemoryTenantRepository tenants =
      InMemoryTenantRepository._(this);

  @override
  TenantStore tenant(TenantId id) =>
      _scopes[id] ??= _InMemoryTenantStore(id, _didOwners);

  @override
  Future<TenantId?> didOwner(E164Number number) async => _didOwners[number];
}

final class _InMemoryTenantStore implements TenantStore {
  _InMemoryTenantStore(this.id, Map<E164Number, TenantId> owners)
      : inboundRoutes =
            InMemoryInboundRouteRepository(tenant: id, owners: owners);

  @override
  final TenantId id;

  @override
  final InMemoryExtensionRepository extensions = InMemoryExtensionRepository();

  @override
  final InMemoryTrunkRepository trunks = InMemoryTrunkRepository();

  @override
  final InMemoryInboundRouteRepository inboundRoutes;
}

final class InMemoryTenantRepository implements TenantRepository {
  InMemoryTenantRepository._(this._store);

  final InMemoryPabxStore _store;
  final Map<TenantId, Tenant> _byId = {};

  @override
  Future<Tenant?> byId(TenantId id) async => _byId[id];

  @override
  Future<Tenant?> byDomain(String host) async {
    final h = host.toLowerCase();
    for (final t in _byId.values) {
      if (t.domains.contains(h)) return t;
    }
    return null;
  }

  @override
  Future<List<Tenant>> all() async =>
      _byId.values.toList()..sort((a, b) => a.id.compareTo(b.id));

  @override
  Future<void> put(Tenant tenant) async {
    for (final d in tenant.domains) {
      final owner = await byDomain(d);
      if (owner != null && owner.id != tenant.id) {
        throw StoreConflict('domain $d already belongs to ${owner.id}');
      }
    }
    _byId[tenant.id] = tenant;
  }

  @override
  Future<bool> remove(TenantId id) async {
    final removed = _byId.remove(id) != null;
    if (!id.isDefault) {
      final scope = _store._scopes.remove(id);
      if (scope != null) {
        _store._didOwners.removeWhere((_, owner) => owner == id);
      }
    }
    return removed;
  }
}

final class InMemoryExtensionRepository implements ExtensionRepository {
  final Map<ExtensionNumber, Extension> _byNumber = {};

  @override
  Future<Extension?> byNumber(ExtensionNumber number) async =>
      _byNumber[number];

  @override
  Future<Extension?> bySipUser(SipUser user) async {
    for (final e in _byNumber.values) {
      if (e.sipUser == user) return e;
    }
    return null;
  }

  @override
  Future<List<Extension>> all() async =>
      _byNumber.values.toList()..sort((a, b) => a.number.compareTo(b.number));

  @override
  Future<void> put(Extension extension) async {
    final owner = await bySipUser(extension.sipUser);
    if (owner != null && owner.number != extension.number) {
      throw StoreConflict(
        'SIP user ${extension.sipUser} already belongs to extension '
        '${owner.number}',
      );
    }
    _byNumber[extension.number] = extension;
  }

  @override
  Future<bool> remove(ExtensionNumber number) async =>
      _byNumber.remove(number) != null;
}

final class InMemoryTrunkRepository implements TrunkRepository {
  final Map<TrunkId, Trunk> _byId = {};

  @override
  Future<Trunk?> byId(TrunkId id) async => _byId[id];

  @override
  Future<List<Trunk>> byHost(String host) async {
    final h = host.toLowerCase();
    return (_byId.values.where((t) => t.host.toLowerCase() == h).toList()
      ..sort((a, b) => a.id.compareTo(b.id)));
  }

  @override
  Future<List<Trunk>> all() async =>
      _byId.values.toList()..sort((a, b) => a.id.compareTo(b.id));

  @override
  Future<void> put(Trunk trunk) async => _byId[trunk.id] = trunk;

  @override
  Future<bool> remove(TrunkId id) async => _byId.remove(id) != null;
}

final class InMemoryInboundRouteRepository implements InboundRouteRepository {
  /// [owners] is shared by the tenants of one store, so that a DID
  /// belongs to one tenant only.
  InMemoryInboundRouteRepository({
    this.tenant = TenantId.defaultTenant,
    Map<E164Number, TenantId>? owners,
  }) : _owners = owners ?? {};

  final TenantId tenant;
  final Map<E164Number, TenantId> _owners;
  final Map<E164Number, InboundRoute> _byNumber = {};

  @override
  Future<InboundRoute?> byNumber(E164Number number) async => _byNumber[number];

  @override
  Future<List<InboundRoute>> all() async =>
      _byNumber.values.toList()..sort((a, b) => a.number.compareTo(b.number));

  @override
  Future<void> put(InboundRoute route) async {
    final owner = _owners[route.number];
    if (owner != null && owner != tenant) {
      throw StoreConflict('${route.number} already belongs to $owner');
    }
    _owners[route.number] = tenant;
    _byNumber[route.number] = route;
  }

  @override
  Future<bool> remove(E164Number number) async {
    final removed = _byNumber.remove(number) != null;
    if (removed) _owners.remove(number);
    return removed;
  }
}
