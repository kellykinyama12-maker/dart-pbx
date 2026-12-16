import 'package:pabx_core/pabx_core.dart';

/// Thrown when a write would break a store invariant (for example two
/// extensions with the same SIP user).
final class StoreConflict implements Exception {
  const StoreConflict(this.message);
  final String message;

  @override
  String toString() => 'StoreConflict: $message';
}

abstract interface class ExtensionRepository {
  Future<Extension?> byNumber(ExtensionNumber number);

  /// The extension whose devices authenticate as [user].
  Future<Extension?> bySipUser(SipUser user);

  /// All extensions ordered by number.
  Future<List<Extension>> all();

  /// Insert, or replace the extension with the same number. Throws
  /// [StoreConflict] if another extension already uses its SIP user.
  Future<void> put(Extension extension);

  Future<bool> remove(ExtensionNumber number);
}

abstract interface class TrunkRepository {
  Future<Trunk?> byId(TrunkId id);

  /// Trunks whose `host` equals [host] (case-insensitive), used to
  /// recognise inbound carrier traffic.
  Future<List<Trunk>> byHost(String host);

  /// All trunks ordered by id.
  Future<List<Trunk>> all();

  /// Insert, or replace the trunk with the same id.
  Future<void> put(Trunk trunk);

  Future<bool> remove(TrunkId id);
}

/// A tenant's DIDs. A number belongs to one tenant only: putting another
/// tenant's number throws [StoreConflict].
abstract interface class InboundRouteRepository {
  Future<InboundRoute?> byNumber(E164Number number);

  /// All routes ordered by number.
  Future<List<InboundRoute>> all();

  /// Insert, or replace the route for the same number.
  Future<void> put(InboundRoute route);

  Future<bool> remove(E164Number number);
}

/// The tenants the PBX serves (not their data: [PabxStore.tenant]).
abstract interface class TenantRepository {
  Future<Tenant?> byId(TenantId id);

  /// The tenant one of whose domains is [host] (case-insensitive).
  Future<Tenant?> byDomain(String host);

  /// All tenants ordered by id.
  Future<List<Tenant>> all();

  /// Insert, or replace the tenant with the same id. Throws
  /// [StoreConflict] if another tenant already has one of its domains.
  Future<void> put(Tenant tenant);

  /// Removes the tenant and everything it owns.
  Future<bool> remove(TenantId id);
}

/// One tenant's data. Lookups never reach another tenant's.
abstract interface class TenantStore {
  TenantId get id;
  ExtensionRepository get extensions;
  TrunkRepository get trunks;
  InboundRouteRepository get inboundRoutes;
}

/// Everything the PBX persists. Itself the default tenant's
/// [TenantStore] ([TenantId.defaultTenant]), so a deployment without
/// tenants uses it as before.
abstract interface class PabxStore implements TenantStore {
  TenantRepository get tenants;

  /// Tenant [id]'s data (the default tenant's is this store itself).
  TenantStore tenant(TenantId id);

  /// The tenant that owns DID [number], if any.
  Future<TenantId?> didOwner(E164Number number);
}
