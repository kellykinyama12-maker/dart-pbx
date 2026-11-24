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
  }) {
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
      };

  @override
  String toString() => 'Trunk(${id.value} → $host:$port/${transport.name})';
}
