import 'package:pabx_core/pabx_core.dart';
import 'package:pabx_store/pabx_store.dart';
import 'package:sip_auth/sip_auth.dart';
import 'package:sip_core/sip_core.dart';
import 'package:sip_registrar/sip_registrar.dart';

import 'tenants.dart';

/// Digest credentials for extension devices: the extension's HA1 when
/// [realm] matches the PBX domain and the extension is enabled.
PasswordLookup extensionPasswordLookup(
  ExtensionRepository extensions, {
  required String realm,
}) =>
    (username, requestRealm) async {
      if (requestRealm.toLowerCase() != realm.toLowerCase()) return null;
      final user = SipUser.tryParse(username);
      if (user == null) return null;
      final extension = await extensions.bySipUser(user);
      if (extension == null || !extension.enabled) return null;
      return Credentials.ha1(extension.ha1);
    };

/// Registrar admission for extensions: the AOR user must belong to an
/// extension (404), the extension must be enabled (403), and it may not
/// exceed `Extension.maxDevices` live bindings (403 Device Limit Reached).
RegistrationPolicy extensionRegistrationPolicy(
  ExtensionRepository extensions,
) =>
    (attempt) async {
      final extension = await extensionForAorUser(
        extensions,
        attempt.toUri.user,
      );
      if (extension == null) {
        return const RegistrationRejection(404, 'Not Found');
      }
      if (!extension.enabled) {
        return const RegistrationRejection(403, 'Forbidden');
      }
      final total = attempt.liveBindings.length + attempt.newContacts.length;
      if (total > extension.maxDevices) {
        return const RegistrationRejection(403, 'Device Limit Reached');
      }
      return null;
    };

/// [extensionRegistrationPolicy] in any tenant: the AOR's domain names
/// the tenant ([TenantDomains]); unknown domains get 404.
RegistrationPolicy tenantRegistrationPolicy(
  PabxStore store,
  TenantDomains domains,
) =>
    (attempt) {
      final tenant = domains.tenantOf(attempt.toUri.host);
      if (tenant == null) return const RegistrationRejection(404, 'Not Found');
      return extensionRegistrationPolicy(store.tenant(tenant).extensions)(
        attempt,
      );
    };

/// The extension whose SIP user is the user part of an AOR, if any.
Future<Extension?> extensionForAorUser(
  ExtensionRepository extensions,
  String? user,
) async {
  final sipUser = user == null ? null : SipUser.tryParse(user);
  return sipUser == null ? null : extensions.bySipUser(sipUser);
}

/// [LocationService] decorator that publishes [DeviceRegistered] when a
/// contact is first bound and [DeviceUnregistered] when it is removed or
/// expires. Refreshes of an existing binding publish nothing.
final class EventingLocationService implements LocationService {
  EventingLocationService({
    required this.inner,
    required this.extensions,
    required this.events,
    this.store,
    this.domains,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final LocationService inner;
  final ExtensionRepository extensions;

  /// With [domains]: an AOR's domain names its tenant, whose extension
  /// the events are about (else [extensions], the default tenant).
  final PabxStore? store;
  final TenantDomains? domains;
  final EventBus events;
  final DateTime Function() _clock;

  // LocationService cannot list AORs, so [sweep] reports expiries for
  // the AORs bound through this decorator.
  final Set<String> _boundAors = <String>{};

  @override
  Future<List<Binding>> get(String aor) => inner.get(aor);

  @override
  Future<void> upsert(Binding binding) async {
    final existing = await inner.get(binding.aor);
    final isNew =
        !existing.any((b) => b.contactUriKey == binding.contactUriKey);
    await inner.upsert(binding);
    _boundAors.add(binding.aor);
    if (!isNew) return;
    final found = await _numberFor(binding.aor);
    if (found == null) return;
    final (tenant, number) = found;
    final now = _clock();
    events.emit(
      DeviceRegistered(
        now,
        tenant: tenant,
        extension: number,
        contact: binding.contact.uri.toString(),
        expires: binding.expiresAt.difference(now),
      ),
    );
  }

  @override
  Future<bool> remove(String aor, String contactUriKey) async {
    final binding = (await inner.get(aor))
        .where((b) => b.contactUriKey == contactUriKey)
        .firstOrNull;
    final removed = await inner.remove(aor, contactUriKey);
    if (removed && binding != null) await _unregistered([binding]);
    return removed;
  }

  @override
  Future<void> removeAll(String aor) async {
    final bindings = await inner.get(aor);
    await inner.removeAll(aor);
    await _unregistered(bindings);
  }

  @override
  Future<void> sweep(DateTime now) async {
    final expired = <Binding>[];
    for (final aor in _boundAors) {
      expired.addAll(
        (await inner.get(aor)).where((b) => !b.expiresAt.isAfter(now)),
      );
    }
    await inner.sweep(now);
    await _unregistered(expired);
  }

  Future<void> _unregistered(List<Binding> bindings) async {
    for (final b in bindings) {
      final found = await _numberFor(b.aor);
      if (found == null) continue;
      final (tenant, number) = found;
      events.emit(
        DeviceUnregistered(
          _clock(),
          tenant: tenant,
          extension: number,
          contact: b.contact.uri.toString(),
        ),
      );
    }
  }

  Future<(TenantId, ExtensionNumber)?> _numberFor(String aor) async {
    final SipUri uri;
    try {
      uri = SipUri.parse(aor);
    } on SipParseError {
      return null;
    }
    var tenant = TenantId.defaultTenant;
    var repo = extensions;
    if ((store, domains) case (final s?, final d?)) {
      final t = d.tenantOf(uri.host);
      if (t == null) return null;
      tenant = t;
      repo = s.tenant(t).extensions;
    }
    final number = (await extensionForAorUser(repo, uri.user))?.number;
    return number == null ? null : (tenant, number);
  }
}
