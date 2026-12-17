import 'package:pabx_admin/pabx_admin.dart';
import 'package:pabx_ari/pabx_ari.dart';
import 'package:pabx_core/pabx_core.dart';
import 'package:pabx_dialplan/pabx_dialplan.dart';
import 'package:pabx_store/pabx_store.dart';
import 'package:sip_auth/sip_auth.dart';
import 'package:yaml/yaml.dart';

/// Everything `pabx_server` reads from its YAML config file.
///
/// ```yaml
/// pbx:
///   domain: pbx.example.com
///   sipPort: 5060                  # UDP port when listeners is omitted
///   listeners:                     # udp, tcp, tls, ws, wss
///     - {transport: udp, port: 5060}
///     - {transport: tls, port: 5061, certificate: pbx.pem, privateKey: pbx.key}
///   advertiseAddress: 192.0.2.10   # Contact host when binding 0.0.0.0
///   media: direct                  # inprocess, or rtpengine + rtpengineUrl
///   rtpPorts: 10000-20000          # media: inprocess relay ports
///   mediaTimeoutSeconds: 60
///   ringTimeoutSeconds: 30
/// store:
///   snapshot: data/pbx.json        # optional; persisted across restarts
///   state: data/state.json         # optional; DND and forwarding set
///                                  # through the ARI, kept across restarts
/// cdr:                             # call detail records, both optional
///   csv: data/cdr.csv              # relative to the config file
///   webhook: https://billing.example.com/cdr   # JSON POST per call
///   webhookHeaders: {Authorization: Bearer <token>}
/// sipTrace:                        # live SIP messages over WebSocket
///   port: 8089                     # wss://host:8089/sip-trace
///   tokenSha256: [<64 hex>]        # sha256 of each accepted token
/// ari:                             # REST + events (docs/api/openapi.yaml)
///   port: 8088                     # https://host:8088/ari/
///   keys:
///     - {name: wallboard, tokenSha256: <64 hex>, roles: [read, events]}
///     - {name: crm, tokenSha256: <64 hex>, roles: [read, events], tenant: nexus}
/// turn:                            # TURN relay for browsers (media: inprocess)
///   tcpPort: 3478                  # udpPort, tcpPort, tlsPort: at least one
///   tlsPort: 5349                  # certificate of the tls/wss listener
///   secretFile: turn.secret        # TURN REST shared secret (or secret:)
/// dialplan:
///   emergencyNumbers: ['112']
///   emergencyTrunk: carrier
///   outboundRules:
///     - {pattern: '_0Z.', strip: 1, prepend: '+260', trunk: carrier}
/// extensions:
///   - {number: '100', sipUser: alice, ha1: <32 hex>, displayName: Alice}
///   - {number: '101', sipUser: bob, password: secret}   # warns
///   - {number: '102', sipUser: carol, ha1: <32 hex>, srtp: required}
/// trunks:
///   - {id: carrier, host: 203.0.113.5, callerId: '+260211000000'}
/// inboundRoutes:
///   - {number: '+260211000100', target: '100'}
/// tenants:                         # optional; the above is the default
///   - id: nexus                    # tenant (docs/plans/MULTITENANCY.md)
///     name: Nexus
///     domains: [pbx.nexus.example] # its phones' SIP domain and realm
///     dialplan: {...}              # its own; defaults as above
///     extensions: [...]            # numbers may repeat across tenants
///     trunks: [...]
///     inboundRoutes: [...]         # a DID belongs to one tenant
///     cdr: {csv: data/nexus.csv}   # its own records, besides the PBX's
/// ```
///
/// An extension may give `password` instead of `ha1`. The HA1 is then
/// computed for its tenant's realm (the PBX domain for the default
/// tenant) and a warning suggests replacing it.
final class PabxServerConfig {
  PabxServerConfig({
    required this.pbx,
    required this.dialplan,
    this.advertiseAddress,
    this.snapshotPath,
    this.statePath,
    this.cdr = const CdrConfig(),
    this.sipTrace,
    this.ari,
    this.turn,
    this.extensions = const [],
    this.trunks = const [],
    this.inboundRoutes = const [],
    this.tenants = const [],
    this.warnings = const [],
  });

  /// Parse a config file. Throws [FormatException] naming the problem.
  factory PabxServerConfig.parseYaml(String source) {
    final Object? doc;
    try {
      doc = _plain(loadYaml(source));
    } on YamlException catch (e) {
      throw FormatException('invalid YAML: ${e.message}');
    }
    if (doc is! Map<String, Object?>) {
      throw const FormatException('config must be a YAML mapping');
    }
    final pbxJson = _section(doc, 'pbx', required: true)!;
    final pbx = PabxConfig.fromJson(pbxJson);
    final advertise = pbxJson['advertiseAddress'];
    if (advertise != null && advertise is! String) {
      throw const FormatException('pbx.advertiseAddress must be a string');
    }
    final snapshot = _section(doc, 'store')?['snapshot'];
    if (snapshot != null && snapshot is! String) {
      throw const FormatException('store.snapshot must be a path');
    }
    final state = _section(doc, 'store')?['state'];
    if (state != null && state is! String) {
      throw const FormatException('store.state must be a path');
    }

    final cdr = CdrConfig.fromJson(_section(doc, 'cdr') ?? const {});

    final warnings = <String>[];
    final traceJson = _section(doc, 'sipTrace');
    final sipTrace =
        traceJson == null ? null : SipTraceConfig.fromJson(traceJson, warnings);
    final ariJson = _section(doc, 'ari');
    final ari = ariJson == null ? null : AriConfig.fromJson(ariJson, warnings);
    final turnJson = _section(doc, 'turn');
    final turn =
        turnJson == null ? null : TurnConfig.fromJson(turnJson, warnings);
    final extensions = [
      for (final (i, json) in _list(doc, 'extensions').indexed)
        _extension(json, pbx.domain, 'extensions[$i]', warnings),
    ];
    final tenants = [
      for (final (i, json) in _list(doc, 'tenants').indexed)
        TenantConfig._fromJson(json, 'tenants[$i]', warnings),
    ];
    final domains = <String>{pbx.domain.toLowerCase()};
    final ids = <TenantId>{};
    for (final t in tenants) {
      if (!ids.add(t.tenant.id)) {
        throw FormatException('tenants: ${t.tenant.id} listed twice');
      }
      for (final d in t.tenant.domains) {
        if (!domains.add(d)) {
          throw FormatException(
              'tenants: ${t.tenant.id}: domain $d is already used');
        }
      }
    }
    for (final k in ari?.keys ?? const <AriKey>[]) {
      if (k.tenant case final t? when !ids.contains(t)) {
        throw FormatException('ari key "${k.name}": no tenant $t');
      }
    }
    final dids = <E164Number>{
      for (final r in _list(doc, 'inboundRoutes')) E164Number('${r['number']}'),
    };
    for (final t in tenants) {
      for (final r in t.inboundRoutes) {
        if (!dids.add(r.number)) {
          throw FormatException(
              'tenants: ${t.tenant.id}: ${r.number} belongs to another tenant');
        }
      }
    }
    return PabxServerConfig(
      pbx: pbx,
      dialplan: DialplanConfig.fromJson(_section(doc, 'dialplan') ?? const {}),
      advertiseAddress: advertise as String?,
      snapshotPath: snapshot as String?,
      statePath: state as String?,
      cdr: cdr,
      sipTrace: sipTrace,
      ari: ari,
      turn: turn,
      extensions: extensions,
      trunks: [for (final t in _list(doc, 'trunks')) Trunk.fromJson(t)],
      inboundRoutes: [
        for (final r in _list(doc, 'inboundRoutes')) InboundRoute.fromJson(r),
      ],
      tenants: tenants,
      warnings: warnings,
    );
  }

  final PabxConfig pbx;
  final DialplanConfig dialplan;

  /// Host advertised in the PBX's Contact headers; defaults to the bind
  /// address.
  final String? advertiseAddress;
  final String? snapshotPath;

  /// Where run-time changes (extension features set through the ARI)
  /// are kept ([PabxStateFile]); not kept when null.
  final String? statePath;
  final CdrConfig cdr;

  /// The authenticated SIP trace WebSocket; off when null.
  final SipTraceConfig? sipTrace;

  /// The ARI (REST and events); off when null.
  final AriConfig? ari;

  /// The TURN relay for browsers; off when null.
  final TurnConfig? turn;
  final List<Extension> extensions;
  final List<Trunk> trunks;
  final List<InboundRoute> inboundRoutes;

  /// Tenants besides the default one (the top-level sections).
  final List<TenantConfig> tenants;

  /// Problems that don't stop the server, e.g. plaintext passwords.
  final List<String> warnings;

  /// Put every configured entity into [store], replacing entries with the
  /// same key. Entities only present in the store are kept.
  Future<void> seed(PabxStore store) async {
    for (final e in extensions) {
      await store.extensions.put(e);
    }
    for (final t in trunks) {
      await store.trunks.put(t);
    }
    for (final r in inboundRoutes) {
      await store.inboundRoutes.put(r);
    }
    for (final t in tenants) {
      await store.tenants.put(t.tenant);
      final scope = store.tenant(t.tenant.id);
      for (final e in t.extensions) {
        await scope.extensions.put(e);
      }
      for (final tr in t.trunks) {
        await scope.trunks.put(tr);
      }
      for (final r in t.inboundRoutes) {
        await scope.inboundRoutes.put(r);
      }
    }
  }

  static Extension _extension(
    Map<String, Object?> json,
    String domain,
    String where,
    List<String> warnings,
  ) {
    final password = json['password'];
    if (password == null) return Extension.fromJson(json);
    if (json.containsKey('ha1')) {
      throw FormatException('$where: give either password or ha1, not both');
    }
    final user = json['sipUser'];
    if (password is! String || user is! String) {
      throw FormatException('$where: password and sipUser must be strings');
    }
    final ha1 = computeHa1(
      algorithm: DigestAlgorithm.md5,
      username: user,
      realm: domain,
      password: password,
    );
    warnings.add(
      '$where (${json['number']}): plaintext password in config; '
      'replace it with "ha1: $ha1"',
    );
    return Extension.fromJson({...json, 'ha1': ha1}..remove('password'));
  }

  static Map<String, Object?>? _section(
    Map<String, Object?> doc,
    String key, {
    bool required = false,
  }) {
    final v = doc[key];
    if (v == null) {
      if (required) throw FormatException('missing "$key" section');
      return null;
    }
    if (v is! Map<String, Object?>) {
      throw FormatException('"$key" must be a mapping');
    }
    return v;
  }

  static List<Map<String, Object?>> _list(
    Map<String, Object?> doc,
    String key,
  ) {
    final v = doc[key];
    if (v == null) return const [];
    if (v is! List<Object?> || v.any((e) => e is! Map<String, Object?>)) {
      throw FormatException('"$key" must be a list of mappings');
    }
    return v.cast<Map<String, Object?>>();
  }

  /// Deep-convert YAML nodes to plain Dart maps and lists so the
  /// domain `fromJson` constructors can read them.
  static Object? _plain(Object? node) => switch (node) {
        YamlMap() => <String, Object?>{
            for (final e in node.entries) '${e.key}': _plain(e.value),
          },
        YamlList() => [for (final v in node) _plain(v)],
        _ => node,
      };
}

/// One entry of `tenants:`: a tenant and what it owns.
final class TenantConfig {
  TenantConfig({
    required this.tenant,
    DialplanConfig? dialplan,
    this.extensions = const [],
    this.trunks = const [],
    this.inboundRoutes = const [],
    this.cdr = const CdrConfig(),
  }) : dialplan = dialplan ?? DialplanConfig();

  factory TenantConfig._fromJson(
    Map<String, Object?> json,
    String where,
    List<String> warnings,
  ) {
    final Tenant tenant;
    try {
      tenant = Tenant.fromJson(json);
    } on FormatException catch (e) {
      throw FormatException('$where: ${e.message}', e.source);
    }
    if (tenant.id.isDefault) {
      throw FormatException(
          '$where: "default" is the top-level configuration, not a tenant');
    }
    final at = '$where (${tenant.id})';
    final dialplan = PabxServerConfig._section(json, 'dialplan');
    final extensions = PabxServerConfig._list(json, 'extensions');
    final realm = tenant.realm;
    if (extensions.isNotEmpty && realm == null) {
      throw FormatException('$at: extensions need a domain (their realm)');
    }
    return TenantConfig(
      tenant: tenant,
      dialplan: dialplan == null ? null : DialplanConfig.fromJson(dialplan),
      extensions: [
        for (final (i, e) in extensions.indexed)
          PabxServerConfig._extension(
              e, realm!, '$at.extensions[$i]', warnings),
      ],
      trunks: [
        for (final t in PabxServerConfig._list(json, 'trunks'))
          Trunk.fromJson(t),
      ],
      inboundRoutes: [
        for (final r in PabxServerConfig._list(json, 'inboundRoutes'))
          InboundRoute.fromJson(r),
      ],
      cdr: CdrConfig.fromJson(
        PabxServerConfig._section(json, 'cdr') ?? const {},
      ),
    );
  }

  final Tenant tenant;

  /// Its own CDR CSV and webhook, besides the PBX's (which get every
  /// tenant's records).
  final CdrConfig cdr;

  /// Its own dial plan: defaults, not the default tenant's.
  final DialplanConfig dialplan;
  final List<Extension> extensions;
  final List<Trunk> trunks;
  final List<InboundRoute> inboundRoutes;
}

/// The `cdr:` section: where call detail records go.
final class CdrConfig {
  const CdrConfig({
    this.csvPath,
    this.webhook,
    this.webhookHeaders = const {},
  });

  factory CdrConfig.fromJson(Map<String, Object?> json) {
    final csv = json['csv'];
    if (csv != null && (csv is! String || csv.isEmpty)) {
      throw const FormatException('cdr.csv must be a path');
    }
    final hook = json['webhook'];
    Uri? webhook;
    if (hook != null) {
      webhook = hook is String ? Uri.tryParse(hook) : null;
      if (webhook == null ||
          !(webhook.isScheme('http') || webhook.isScheme('https')) ||
          webhook.host.isEmpty) {
        throw const FormatException('cdr.webhook must be an http(s) URL');
      }
    }
    final headers = json['webhookHeaders'] ?? const <String, Object?>{};
    if (headers is! Map<String, Object?> ||
        headers.values.any((v) => v is! String)) {
      throw const FormatException(
        'cdr.webhookHeaders must map header names to strings',
      );
    }
    return CdrConfig(
      csvPath: csv as String?,
      webhook: webhook,
      webhookHeaders: headers.cast<String, String>(),
    );
  }

  /// CSV file, resolved against the config file's directory.
  final String? csvPath;

  /// URL that gets each record as a JSON POST.
  final Uri? webhook;
  final Map<String, String> webhookHeaders;

  bool get enabled => csvPath != null || webhook != null;
}

/// The `sipTrace:` section: streams every SIP message the PBX sends or
/// receives to WebSocket clients holding a token ([SipTraceServer]).
///
/// ```yaml
/// sipTrace:
///   port: 8089
///   tokenSha256: [<64 hex>]   # or token: <plaintext>, which warns
///   tls: true                 # default; uses the tls/wss listener's cert
///   redact: true              # default; hides SRTP keys, digest responses
///   maxClients: 4
/// ```
final class SipTraceConfig {
  const SipTraceConfig({
    required this.port,
    required this.tokenHashes,
    this.tls = true,
    this.redact = true,
    this.maxClients = 4,
  });

  factory SipTraceConfig.fromJson(
    Map<String, Object?> json,
    List<String> warnings,
  ) {
    final port = json['port'];
    if (port is! int || port < 1 || port > 65535) {
      throw const FormatException('sipTrace.port must be a port number');
    }
    final hashes = <String>{};
    final listed = json['tokenSha256'] ?? const <Object?>[];
    for (final h in listed is List<Object?> ? listed : [listed]) {
      if (h is! String || !RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(h)) {
        throw const FormatException(
          'sipTrace.tokenSha256 must list 64-hex-digit SHA-256 hashes',
        );
      }
      hashes.add(h.toLowerCase());
    }
    final token = json['token'];
    if (token != null) {
      if (token is! String || token.length < 16) {
        throw const FormatException(
          'sipTrace.token must be at least 16 characters',
        );
      }
      final hash = hashTraceToken(token);
      hashes.add(hash);
      warnings.add(
        'sipTrace: plaintext token in config; '
        'replace it with "tokenSha256: [$hash]"',
      );
    }
    if (hashes.isEmpty) {
      throw const FormatException('sipTrace needs tokenSha256 or token');
    }
    final tls = json['tls'] ?? true;
    final redact = json['redact'] ?? true;
    final maxClients = json['maxClients'] ?? 4;
    if (tls is! bool || redact is! bool) {
      throw const FormatException('sipTrace.tls and redact must be true/false');
    }
    if (maxClients is! int || maxClients < 1) {
      throw const FormatException('sipTrace.maxClients must be at least 1');
    }
    return SipTraceConfig(
      port: port,
      tokenHashes: hashes,
      tls: tls,
      redact: redact,
      maxClients: maxClients,
    );
  }

  final int port;

  /// SHA-256 hex of each accepted token.
  final Set<String> tokenHashes;
  final bool tls;
  final bool redact;
  final int maxClients;
}

/// The `ari:` section: the REST and WebSocket interface
/// (docs/plans/ARI.md, docs/api/openapi.yaml).
///
/// ```yaml
/// ari:
///   port: 8088                # https://host:8088/ari/
///   tls: true                 # default; uses the tls/wss listener's cert
///   keys:                     # at least one
///     - name: wallboard       # for logs and the audit trail
///       tokenSha256: <64 hex> # or token: <plaintext>, which warns
///       roles: [read, events] # read, events, calls, provision, admin
///   replayBuffer: 10000       # events kept for clients that reconnect
///   maxClients: 16            # event stream connections
/// ```
final class AriConfig {
  const AriConfig({
    required this.keys,
    this.port = 8088,
    this.tls = true,
    this.replayBuffer = 10000,
    this.maxClients = 16,
  });

  factory AriConfig.fromJson(
    Map<String, Object?> json,
    List<String> warnings,
  ) {
    final port = json['port'] ?? 8088;
    if (port is! int || port < 1 || port > 65535) {
      throw const FormatException('ari.port must be a port number');
    }
    final tls = json['tls'] ?? true;
    if (tls is! bool) throw const FormatException('ari.tls must be true/false');
    final buffer = json['replayBuffer'] ?? 10000;
    final maxClients = json['maxClients'] ?? 16;
    if (buffer is! int || buffer < 1) {
      throw const FormatException('ari.replayBuffer must be at least 1');
    }
    if (maxClients is! int || maxClients < 1) {
      throw const FormatException('ari.maxClients must be at least 1');
    }
    final list = json['keys'];
    if (list is! List<Object?> || list.isEmpty) {
      throw const FormatException('ari.keys must list at least one key');
    }
    final keys = [
      for (final (i, k) in list.indexed) _key(k, 'ari.keys[$i]', warnings),
    ];
    try {
      AriKeyring(keys);
    } on ArgumentError catch (e) {
      throw FormatException('ari.keys: ${e.message}');
    }
    return AriConfig(
      keys: keys,
      port: port,
      tls: tls,
      replayBuffer: buffer,
      maxClients: maxClients,
    );
  }

  static AriKey _key(Object? json, String where, List<String> warnings) {
    if (json is! Map<String, Object?>) {
      throw FormatException('$where must be a mapping');
    }
    final name = json['name'];
    if (name is! String || name.isEmpty) {
      throw FormatException('$where.name is required');
    }
    var hash = json['tokenSha256'];
    final token = json['token'];
    if (hash != null &&
        (hash is! String || !RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(hash))) {
      throw FormatException('$where.tokenSha256 must be 64 hex digits');
    }
    if (token != null) {
      if (token is! String || token.length < 16) {
        throw FormatException('$where.token must be at least 16 characters');
      }
      hash = hashAriKey(token);
      warnings.add(
        'ari: plaintext token for key "$name" in config; '
        'replace it with "tokenSha256: $hash"',
      );
    }
    if (hash == null) {
      throw FormatException('$where needs tokenSha256 or token');
    }
    final roles = json['roles'];
    if (roles is! List<Object?> ||
        roles.isEmpty ||
        roles.any((r) => r is! String || !AriRoles.isValid(r))) {
      throw FormatException(
        '$where.roles must list roles: ${AriRoles.fixed.join(', ')}, '
        'apps:<name>',
      );
    }
    final tenant = json['tenant'];
    if (tenant != null &&
        (tenant is! String || TenantId.tryParse(tenant) == null)) {
      throw FormatException('$where.tenant must be a tenant id');
    }
    return AriKey(
      name: name,
      sha256: hash as String,
      roles: roles.cast<String>().toSet(),
      tenant: tenant == null ? null : TenantId(tenant as String),
    );
  }

  final List<AriKey> keys;
  final int port;
  final bool tls;
  final int replayBuffer;
  final int maxClients;
}

/// The `turn:` section: a TURN relay (RFC 8656) for browsers whose UDP is
/// blocked or that sit behind symmetric NATs. Relays reach only the PBX's
/// own media ports. Credentials are TURN REST (time-limited usernames
/// signed with the shared secret, as coturn's `use-auth-secret`): the web
/// app that gives a browser its SIP account also gives it the username
/// `<expiry>:<user>` and the credential `turnRestPassword(secret,
/// username)` (base64 HMAC-SHA1).
///
/// ```yaml
/// turn:
///   udpPort: 3478
///   tcpPort: 3478
///   tlsPort: 5349            # the tls/wss listener's certificate
///   secretFile: turn.secret  # or secret: <at least 16 characters>
///   realm: pbx.example.com   # default: the PBX domain
/// ```
final class TurnConfig {
  const TurnConfig({
    this.udpPort,
    this.tcpPort,
    this.tlsPort,
    this.secret,
    this.secretFile,
    this.realm,
  });

  factory TurnConfig.fromJson(
    Map<String, Object?> json,
    List<String> warnings,
  ) {
    int? port(String key) {
      final v = json[key];
      if (v == null) return null;
      if (v is! int || v < 1 || v > 65535) {
        throw FormatException('turn.$key must be a port number');
      }
      return v;
    }

    final udp = port('udpPort');
    final tcp = port('tcpPort');
    final tls = port('tlsPort');
    if (udp == null && tcp == null && tls == null) {
      throw const FormatException(
        'turn needs at least one of udpPort, tcpPort, tlsPort',
      );
    }
    final secret = json['secret'];
    final secretFile = json['secretFile'];
    if ((secret == null) == (secretFile == null)) {
      throw const FormatException('turn needs one of secret, secretFile');
    }
    if (secret != null && (secret is! String || secret.length < 16)) {
      throw const FormatException(
        'turn.secret must be at least 16 characters',
      );
    }
    if (secretFile != null && secretFile is! String) {
      throw const FormatException('turn.secretFile must be a path');
    }
    if (secret != null) {
      warnings.add('turn: shared secret in config; move it to secretFile');
    }
    final realm = json['realm'];
    if (realm != null && realm is! String) {
      throw const FormatException('turn.realm must be a string');
    }
    return TurnConfig(
      udpPort: udp,
      tcpPort: tcp,
      tlsPort: tls,
      secret: secret as String?,
      secretFile: secretFile as String?,
      realm: realm as String?,
    );
  }

  final int? udpPort;
  final int? tcpPort;
  final int? tlsPort;
  final String? secret;

  /// Holds the secret (trimmed); relative to the config file.
  final String? secretFile;

  /// Default: the PBX domain.
  final String? realm;
}
