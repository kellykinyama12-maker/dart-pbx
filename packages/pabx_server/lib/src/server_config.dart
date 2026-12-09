import 'package:pabx_admin/pabx_admin.dart';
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
/// cdr:                             # call detail records, both optional
///   csv: data/cdr.csv              # relative to the config file
///   webhook: https://billing.example.com/cdr   # JSON POST per call
///   webhookHeaders: {Authorization: Bearer <token>}
/// sipTrace:                        # live SIP messages over WebSocket
///   port: 8089                     # wss://host:8089/sip-trace
///   tokenSha256: [<64 hex>]        # sha256 of each accepted token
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
/// ```
///
/// An extension may give `password` instead of `ha1`. The HA1 is then
/// computed for the PBX domain and a warning suggests replacing it.
final class PabxServerConfig {
  PabxServerConfig({
    required this.pbx,
    required this.dialplan,
    this.advertiseAddress,
    this.snapshotPath,
    this.cdr = const CdrConfig(),
    this.sipTrace,
    this.extensions = const [],
    this.trunks = const [],
    this.inboundRoutes = const [],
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

    final cdr = CdrConfig.fromJson(_section(doc, 'cdr') ?? const {});

    final warnings = <String>[];
    final traceJson = _section(doc, 'sipTrace');
    final sipTrace =
        traceJson == null ? null : SipTraceConfig.fromJson(traceJson, warnings);
    final extensions = [
      for (final (i, json) in _list(doc, 'extensions').indexed)
        _extension(json, pbx.domain, 'extensions[$i]', warnings),
    ];
    return PabxServerConfig(
      pbx: pbx,
      dialplan: DialplanConfig.fromJson(_section(doc, 'dialplan') ?? const {}),
      advertiseAddress: advertise as String?,
      snapshotPath: snapshot as String?,
      cdr: cdr,
      sipTrace: sipTrace,
      extensions: extensions,
      trunks: [for (final t in _list(doc, 'trunks')) Trunk.fromJson(t)],
      inboundRoutes: [
        for (final r in _list(doc, 'inboundRoutes')) InboundRoute.fromJson(r),
      ],
      warnings: warnings,
    );
  }

  final PabxConfig pbx;
  final DialplanConfig dialplan;

  /// Host advertised in the PBX's Contact headers; defaults to the bind
  /// address.
  final String? advertiseAddress;
  final String? snapshotPath;
  final CdrConfig cdr;

  /// The authenticated SIP trace WebSocket; off when null.
  final SipTraceConfig? sipTrace;
  final List<Extension> extensions;
  final List<Trunk> trunks;
  final List<InboundRoute> inboundRoutes;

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
