import 'package:pabx_call/pabx_call.dart';
import 'package:pabx_core/pabx_core.dart';

/// A registered device of an extension.
final class AriDevice {
  const AriDevice({
    required this.contact,
    required this.expiresAt,
    this.transport,
    this.address,
    this.port,
  });

  final String contact;
  final DateTime expiresAt;

  /// How it registered (`udp`, `tls`, `wss`, ...), from where.
  final String? transport;
  final String? address;
  final int? port;

  Map<String, Object?> toJson() => {
        'contact': contact,
        'expires': expiresAt.toUtc().toIso8601String(),
        if (transport != null) 'transport': transport,
        if (address != null) 'address': address,
        if (port != null) 'port': port,
      };
}

/// What the ARI reads from the PBX; `pabx_server` adapts its stack to it.
abstract interface class AriPbx {
  Future<List<Extension>> extensions();
  Future<List<Trunk>> trunks();

  /// [extension]'s live registrations.
  Future<List<AriDevice>> devicesOf(Extension extension);

  /// What the last OPTIONS ping of [trunk]'s [host] found; `null` before
  /// the first, or for trunks that aren't pinged.
  ({bool up, String? reason})? trunkHost(Trunk trunk, String host);

  /// Who is in which call (busy lamps): one isolate's calls, or every
  /// call worker's, merged.
  ActivityView get activity;

  /// Configured park slots.
  Iterable<String> get parkSlots;

  /// Lamps apps set (`custom:<name>`), shown on phones' busy lamp keys.
  CustomLamps get lamps;

  /// Click-to-dial: rings [extension]'s devices, then dials [dial] as it
  /// (`CallRouter.originate`); returns the call's A-leg Call-ID. Throws
  /// [OriginateRefused].
  Future<String> originate(
    ExtensionNumber extension,
    String dial, {
    OriginateOptions options = const OriginateOptions(),
  });

  /// Ends call [callId] (hangs up, or cancels while it rings).
  Future<void> hangup(String callId);

  /// Connects one party of answered call [callId] (the caller when
  /// [callerStays]) to [dial] in place of its peer; returns once it
  /// rings. Throws `CallControlRefused`.
  Future<void> redirect(
    String callId, {
    required bool callerStays,
    required String dial,
  });

  /// Parks one party of answered call [callId] (the caller when
  /// [parkCaller]) in [slot] or the first free one; returns the slot.
  /// Throws `CallControlRefused`.
  Future<String> park(String callId, {required bool parkCaller, String? slot});

  /// Sets extension [number]'s features (`null`: unchanged) for new
  /// calls, and keeps them across restarts when the PBX can; returns the
  /// extension as it is now, `null` when there is no such extension.
  Future<Extension?> setExtensionFeatures(
    ExtensionNumber number, {
    bool? dnd,
    bool? callWaiting,
    CallForwarding? forward,
  });
}
