import 'extension.dart';
import 'json.dart';
import 'values.dart';

enum TrunkTransport { udp, tcp, tls }

/// Credentials the PBX presents when the carrier challenges it.
///
/// The password must be stored in plaintext because the PBX computes
/// digest responses as a client. Keep store files that contain trunks
/// readable only by the PBX service account.
final class TrunkCredentials {
  const TrunkCredentials({
    required this.username,
    required this.password,
    this.realm,
  });

  factory TrunkCredentials.fromJson(Map<String, Object?> json) =>
      TrunkCredentials(
        username: readString(json, 'username'),
        password: readString(json, 'password'),
        realm: readOptionalString(json, 'realm'),
      );

  final String username;
  final String password;

  /// Restrict the credentials to one realm. `null` answers any realm.
  final String? realm;

  Map<String, Object?> toJson() => {
        'username': username,
        'password': password,
        if (realm != null) 'realm': realm,
      };
}

/// A SIP trunk to a carrier or another PBX.
final class Trunk {
  Trunk({
    required this.id,
    required this.host,
    this.port = 5060,
    this.transport = TrunkTransport.udp,
    this.credentials,
    this.register = false,
    this.callerId,
    this.fromDomain,
    this.maxChannels = 30,
    this.enabled = true,
    this.countryCode,
    this.nationalPrefix = '0',
    this.internationalPrefix = '00',
    this.trustPai = false,
    this.srtp = SrtpPolicy.optional,
  }) {
    if (countryCode != null &&
        !RegExp(r'^[1-9]\d{0,2}$').hasMatch(countryCode!)) {
      throw FormatException('invalid country code', countryCode);
    }
    if (host.isEmpty || host.contains(RegExp(r'\s'))) {
      throw FormatException('invalid trunk host', host);
    }
    if (port < 1 || port > 65535) {
      throw ArgumentError.value(port, 'port', 'must be 1..65535');
    }
    if (maxChannels < 1) {
      throw ArgumentError.value(maxChannels, 'maxChannels', 'must be >= 1');
    }
    if (register && credentials == null) {
      throw ArgumentError('register requires credentials');
    }
  }

  factory Trunk.fromJson(Map<String, Object?> json) {
    final transportName = readOptionalString(json, 'transport') ?? 'udp';
    final transport = TrunkTransport.values.firstWhere(
      (t) => t.name == transportName,
      orElse: () =>
          throw FormatException('unknown trunk transport', transportName),
    );
    final creds = readOptionalMap(json, 'credentials');
    final callerId = readOptionalString(json, 'callerId');
    return Trunk(
      id: TrunkId(readString(json, 'id')),
      host: readString(json, 'host'),
      port: readInt(json, 'port', fallback: 5060),
      transport: transport,
      credentials: creds == null ? null : TrunkCredentials.fromJson(creds),
      register: readBool(json, 'register', fallback: false),
      callerId: callerId == null ? null : E164Number(callerId),
      fromDomain: readOptionalString(json, 'fromDomain'),
      maxChannels: readInt(json, 'maxChannels', fallback: 30),
      enabled: readBool(json, 'enabled', fallback: true),
      countryCode: readOptionalString(json, 'countryCode'),
      nationalPrefix: readOptionalString(json, 'nationalPrefix') ?? '0',
      internationalPrefix:
          readOptionalString(json, 'internationalPrefix') ?? '00',
      trustPai: readBool(json, 'trustPai', fallback: false),
      srtp: SrtpPolicy.read(json),
    );
  }

  final TrunkId id;

  /// Carrier host name or IP address. Inbound INVITEs whose source address
  /// matches it are treated as coming from this trunk.
  final String host;
  final int port;
  final TrunkTransport transport;
  final TrunkCredentials? credentials;

  /// Whether the PBX keeps a REGISTER binding with the carrier.
  final bool register;

  /// Caller ID presented on outbound calls through this trunk.
  final E164Number? callerId;

  /// Domain used in the outbound `From` header; defaults to [host].
  final String? fromDomain;

  final int maxChannels;
  final bool enabled;

  /// Country calling code (e.g. `260`) for turning the carrier's national
  /// caller IDs into E.164; without it only international forms are.
  final String? countryCode;

  /// Prefix of national numbers (`0977…`).
  final String nationalPrefix;

  /// Prefix of international numbers (`00…`).
  final String internationalPrefix;

  /// The carrier's `P-Asserted-Identity` names the caller (RFC 3325);
  /// otherwise only its `From` is read.
  final bool trustPai;

  /// SDES-SRTP toward the carrier, as for extensions: `required` for
  /// Microsoft Teams Direct Routing, whose media is always SRTP.
  final SrtpPolicy srtp;

  /// [cli] (a caller ID as the carrier sent it) in E.164 when it can be
  /// read as one, else `null`.
  E164Number? normalise(String cli) {
    final digits = cli.replaceAll(RegExp(r'[\s\-().]'), '');
    if (digits.startsWith('+')) return E164Number.tryParse(digits);
    if (!RegExp(r'^\d+$').hasMatch(digits)) return null;
    if (internationalPrefix.isNotEmpty &&
        digits.startsWith(internationalPrefix)) {
      return E164Number.tryParse(
          '+${digits.substring(internationalPrefix.length)}');
    }
    final cc = countryCode;
    if (cc == null) return null;
    if (nationalPrefix.isNotEmpty && digits.startsWith(nationalPrefix)) {
      return E164Number.tryParse(
          '+$cc${digits.substring(nationalPrefix.length)}');
    }
    // Already international without '+' (e.g. 260977…) is ambiguous with
    // short local numbers, so only long numbers starting with the code.
    if (digits.startsWith(cc) && digits.length >= cc.length + 8) {
      return E164Number.tryParse('+$digits');
    }
    return null;
  }

  Map<String, Object?> toJson() => {
        'id': id.value,
        'host': host,
        'port': port,
        'transport': transport.name,
        if (credentials != null) 'credentials': credentials!.toJson(),
        'register': register,
        if (callerId != null) 'callerId': callerId!.value,
        if (fromDomain != null) 'fromDomain': fromDomain,
        'maxChannels': maxChannels,
        'enabled': enabled,
        if (countryCode != null) 'countryCode': countryCode,
        if (nationalPrefix != '0') 'nationalPrefix': nationalPrefix,
        if (internationalPrefix != '00')
          'internationalPrefix': internationalPrefix,
        if (trustPai) 'trustPai': true,
        if (srtp != SrtpPolicy.optional) 'srtp': srtp.name,
      };

  @override
  String toString() => 'Trunk(${id.value} → $host:$port/${transport.name})';
}
