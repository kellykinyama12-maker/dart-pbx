import 'package:pabx_core/pabx_core.dart';

import 'repositories.dart';

/// Process-local [PabxStore]. Used directly in tests and single-node
/// deployments, and as the in-memory side of [JsonSnapshot].
final class InMemoryPabxStore implements PabxStore {
  @override
  final InMemoryExtensionRepository extensions = InMemoryExtensionRepository();

  @override
  final InMemoryTrunkRepository trunks = InMemoryTrunkRepository();

  @override
  final InMemoryInboundRouteRepository inboundRoutes =
      InMemoryInboundRouteRepository();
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
  final Map<E164Number, InboundRoute> _byNumber = {};

  @override
  Future<InboundRoute?> byNumber(E164Number number) async => _byNumber[number];

  @override
  Future<List<InboundRoute>> all() async =>
      _byNumber.values.toList()..sort((a, b) => a.number.compareTo(b.number));

  @override
  Future<void> put(InboundRoute route) async => _byNumber[route.number] = route;

  @override
  Future<bool> remove(E164Number number) async =>
      _byNumber.remove(number) != null;
}
