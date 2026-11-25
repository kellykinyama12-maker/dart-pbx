import 'json.dart';
import 'values.dart';

/// Whether an extension's calls use SDES-SRTP (decision D-010). The PBX
/// checks the INVITE's SDP offer; with direct media it never rewrites it.
enum SrtpPolicy {
  /// The extension's phones don't do SRTP: offers that require it
  /// (`RTP/SAVP`) are refused with 488.
  off,

  /// Whatever the phones negotiate (default).
  optional,

  /// Calls from and to the extension must offer SRTP (`a=crypto`), else
  /// 488.
  required,
}

/// A PBX extension: a number people dial and the SIP account its devices
/// use.
///
/// Only the digest HA1 (`MD5(user:realm:password)` for the PBX domain) is
/// kept. Plaintext passwords never reach the store.
final class Extension {
  Extension({
    required this.number,
    required this.sipUser,
    required String ha1,
    this.displayName,
    this.maxDevices = 3,
    this.enabled = true,
    this.srtp = SrtpPolicy.optional,
  }) : ha1 = _checkHa1(ha1) {
    if (maxDevices < 1) {
      throw ArgumentError.value(maxDevices, 'maxDevices', 'must be >= 1');
    }
  }

  factory Extension.fromJson(Map<String, Object?> json) => Extension(
        number: ExtensionNumber(readString(json, 'number')),
        sipUser: SipUser(readString(json, 'sipUser')),
        ha1: readString(json, 'ha1'),
        displayName: readOptionalString(json, 'displayName'),
        maxDevices: readInt(json, 'maxDevices', fallback: 3),
        enabled: readBool(json, 'enabled', fallback: true),
        srtp: _readSrtp(json),
      );

  final ExtensionNumber number;
  final SipUser sipUser;

  /// Lower-case hex MD5 digest HA1 for the PBX domain (realm).
  final String ha1;

  final String? displayName;

  /// How many devices may register at the same time.
  final int maxDevices;

  /// Disabled extensions can neither place nor receive calls.
  final bool enabled;

  final SrtpPolicy srtp;

  static SrtpPolicy _readSrtp(Map<String, Object?> json) {
    final name = readOptionalString(json, 'srtp');
    if (name == null) return SrtpPolicy.optional;
    for (final p in SrtpPolicy.values) {
      if (p.name == name) return p;
    }
    throw FormatException('srtp must be off, optional or required: $name');
  }

  static final _ha1Re = RegExp(r'^[0-9a-f]{32}$');

  static String _checkHa1(String ha1) {
    if (!_ha1Re.hasMatch(ha1)) {
      throw const FormatException('ha1 must be 32 lower-case hex digits');
    }
    return ha1;
  }

  Extension copyWith({
    SipUser? sipUser,
    String? ha1,
    String? displayName,
    int? maxDevices,
    bool? enabled,
    SrtpPolicy? srtp,
  }) =>
      Extension(
        number: number,
        sipUser: sipUser ?? this.sipUser,
        ha1: ha1 ?? this.ha1,
        displayName: displayName ?? this.displayName,
        maxDevices: maxDevices ?? this.maxDevices,
        enabled: enabled ?? this.enabled,
        srtp: srtp ?? this.srtp,
      );

  Map<String, Object?> toJson() => {
        'number': number.value,
        'sipUser': sipUser.value,
        'ha1': ha1,
        if (displayName != null) 'displayName': displayName,
        'maxDevices': maxDevices,
        'enabled': enabled,
        if (srtp != SrtpPolicy.optional) 'srtp': srtp.name,
      };

  @override
  String toString() => 'Extension(${number.value}, ${sipUser.value})';
}
