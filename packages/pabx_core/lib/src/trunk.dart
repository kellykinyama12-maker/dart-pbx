import 'dart:io';

import 'extension.dart';
import 'json.dart';
import 'subnet.dart';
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

/// Microsoft Teams Direct Routing (`type: teams`): its SIP proxies, in
/// failover order, and the networks it signals from.
abstract final class TeamsDirectRouting {
  static const hosts = [
    'sip.pstnhub.microsoft.com',
    'sip2.pstnhub.microsoft.com',
    'sip3.pstnhub.microsoft.com',
  ];
  static const sourceSubnets = ['52.112.0.0/14', '52.120.0.0/14'];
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
    List<String> failoverHosts = const [],
    List<IpSubnet> sourceSubnets = const [],
    this.fqdnContact = false,
    this.contactHost,
    this.userPhone = false,
    this.allowRefer = true,
    this.optionsInterval,
    this.dialOut = false,
  })  : failoverHosts = List.unmodifiable(failoverHosts),
        sourceSubnets = List.unmodifiable(sourceSubnets) {
    for (final h in failoverHosts) {
      if (h.isEmpty || h.contains(RegExp(r'\s'))) {
        throw FormatException('invalid trunk failover host', h);
      }
    }
    if (optionsInterval != null && optionsInterval! < Duration.zero) {
      throw ArgumentError.value(optionsInterval, 'optionsInterval');
    }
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

  /// `type: teams` fills in Microsoft Teams Direct Routing defaults
  /// (TLS to [TeamsDirectRouting.hosts] on 5061, its source subnets,
  /// SRTP required, FQDN Contact, `user=phone`, no REFER, OPTIONS every
  /// 60 s, [dialOut]); any field given explicitly wins.
  factory Trunk.fromJson(Map<String, Object?> json) {
    final type = readOptionalString(json, 'type');
    if (type != null && type != 'teams') {
      throw FormatException('unknown trunk type', type);
    }
    final teams = type == 'teams';
    final transportName =
        readOptionalString(json, 'transport') ?? (teams ? 'tls' : 'udp');
    final transport = TrunkTransport.values.firstWhere(
      (t) => t.name == transportName,
      orElse: () =>
          throw FormatException('unknown trunk transport', transportName),
    );
    final creds = readOptionalMap(json, 'credentials');
    final callerId = readOptionalString(json, 'callerId');
    final options = json['optionsIntervalSeconds'];
    if (options != null && options is! int) {
      throw const FormatException('optionsIntervalSeconds must be an integer');
    }
    return Trunk(
      id: TrunkId(readString(json, 'id')),
      host: readOptionalString(json, 'host') ??
          (teams ? TeamsDirectRouting.hosts.first : readString(json, 'host')),
      port: readInt(json, 'port', fallback: teams ? 5061 : 5060),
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
      srtp: json['srtp'] == null && teams
          ? SrtpPolicy.required
          : SrtpPolicy.read(json),
      failoverHosts: json.containsKey('failoverHosts')
          ? readStringList(json, 'failoverHosts')
          : teams
              ? TeamsDirectRouting.hosts.skip(1).toList()
              : const [],
      sourceSubnets: [
        for (final s in json.containsKey('sourceSubnets')
            ? readStringList(json, 'sourceSubnets')
            : teams
                ? TeamsDirectRouting.sourceSubnets
                : const <String>[])
          IpSubnet.parse(s),
      ],
      fqdnContact: readBool(json, 'fqdnContact', fallback: teams),
      contactHost: readOptionalString(json, 'contactHost'),
      userPhone: readBool(json, 'userPhone', fallback: teams),
      allowRefer: readBool(json, 'allowRefer', fallback: !teams),
      optionsInterval: switch (options) {
        final int s when s > 0 => Duration(seconds: s),
        0 => null,
        _ => teams ? const Duration(seconds: 60) : null,
      },
      dialOut: readBool(json, 'dialOut', fallback: teams),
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

  /// Hosts tried after [host], in order, when it fails (5xx, timeout,
  /// unreachable) or its OPTIONS pings go unanswered.
  final List<String> failoverHosts;

  /// Networks the carrier signals from, besides [host]'s address:
  /// inbound INVITEs from them are this trunk's.
  final List<IpSubnet> sourceSubnets;

  /// The PBX names itself by host name toward the trunk: Contact
  /// `<sip:…@contactHost:port;transport=tls>` (Teams refuses an IP with
  /// 403) and the `From` host. [contactHost] defaults to the PBX domain.
  final bool fqdnContact;
  final String? contactHost;

  /// Telephone numbers are sent as `sip:+number@host;user=phone`.
  final bool userPhone;

  /// The trunk may send REFER (the PBX lists it in `Allow`). Teams then
  /// expects the PBX to carry out its transfers; without it Teams
  /// transfers calls itself.
  final bool allowRefer;

  /// The PBX pings each host with OPTIONS this often and routes calls to
  /// the first that answers; `null` for no pings.
  final Duration? optionsInterval;

  /// Calls from this trunk to numbers that aren't its DIDs may go out
  /// through the outbound rules (to another trunk): Teams users calling
  /// the PSTN. Off by default, so a carrier can't relay calls through the
  /// PBX to another carrier (toll fraud).
  final bool dialOut;

  /// [host] then [failoverHosts].
  List<String> get hosts => [host, ...failoverHosts];

  /// [address] is one of the trunk's source networks.
  bool isSource(InternetAddress address) =>
      sourceSubnets.any((s) => s.contains(address));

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
        if (failoverHosts.isNotEmpty) 'failoverHosts': failoverHosts,
        if (sourceSubnets.isNotEmpty)
          'sourceSubnets': [for (final s in sourceSubnets) '$s'],
        if (fqdnContact) 'fqdnContact': true,
        if (contactHost != null) 'contactHost': contactHost,
        if (userPhone) 'userPhone': true,
        if (!allowRefer) 'allowRefer': false,
        if (optionsInterval != null)
          'optionsIntervalSeconds': optionsInterval!.inSeconds,
        if (dialOut) 'dialOut': true,
      };

  @override
  String toString() => 'Trunk(${id.value} → $host:$port/${transport.name})';
}
