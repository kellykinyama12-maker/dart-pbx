import 'json.dart';
import 'values.dart';

/// Where call media flows.
enum MediaMode {
  /// Phones exchange RTP directly; the PBX only relays SDP. LAN only.
  direct,

  /// Media is anchored in an external rtpengine (`rtpengineUrl`).
  rtpengine,

  /// Media is relayed by the PBX process itself (`pabx_media_engine`),
  /// on UDP ports from `rtpPorts`.
  inprocess,
}

/// SIP transports the PBX can listen on.
enum SipTransportKind {
  udp(5060, secure: false),
  tcp(5060, secure: false),
  tls(5061, secure: true),
  ws(8080, secure: false),
  wss(8443, secure: true),

  /// SIP over QUIC (dart_sip's `sip_quic`: ALPN `sip`, one stream per
  /// transaction), on UDP.
  quic(443, secure: true);

  const SipTransportKind(this.defaultPort, {required this.secure});

  final int defaultPort;

  /// TLS-based: needs a certificate and private key.
  final bool secure;
}

/// One SIP listening socket.
final class SipListener {
  SipListener({
    required this.transport,
    int? port,
    this.certificate,
    this.privateKey,
  }) : port = port ?? transport.defaultPort {
    if (this.port < 1 || this.port > 65535) {
      throw ArgumentError.value(this.port, 'port', 'must be 1..65535');
    }
    if (transport.secure && (certificate == null || privateKey == null)) {
      throw ArgumentError(
        '${transport.name} listener needs certificate and privateKey',
      );
    }
  }

  factory SipListener.fromJson(Map<String, Object?> json) {
    final name = readString(json, 'transport');
    final transport = SipTransportKind.values.firstWhere(
      (t) => t.name == name,
      orElse: () => throw FormatException('unknown transport', name),
    );
    final port = json['port'];
    if (port != null && port is! int) {
      throw const FormatException('"port": expected integer');
    }
    return SipListener(
      transport: transport,
      port: port as int?,
      certificate: readOptionalString(json, 'certificate'),
      privateKey: readOptionalString(json, 'privateKey'),
    );
  }

  final SipTransportKind transport;
  final int port;

  /// PEM certificate chain file (TLS, WSS, QUIC).
  final String? certificate;

  /// PEM private key file (TLS, WSS, QUIC).
  final String? privateKey;

  Map<String, Object?> toJson() => {
        'transport': transport.name,
        'port': port,
        if (certificate != null) 'certificate': certificate,
        if (privateKey != null) 'privateKey': privateKey,
      };

  @override
  String toString() => '${transport.name}:$port';
}

/// Process-wide PBX settings.
final class PabxConfig {
  PabxConfig({
    required this.domain,
    this.bindAddress = '0.0.0.0',
    this.sipPort = 5060,
    this.media = MediaMode.direct,
    this.rtpengineUrl,
    this.ringTimeout = const Duration(seconds: 30),
    List<SipListener>? listeners,
    this.rtpPortMin = 10000,
    this.rtpPortMax = 20000,
    this.mediaTimeout = const Duration(seconds: 60),
    this.mediaWorkers,
    this.sipWorkers = 0,
    List<String> tlsTrustedCertificates = const [],
    String? tenantBaseDomain,
  })  : tenantBaseDomain = tenantBaseDomain?.toLowerCase(),
        tlsTrustedCertificates = List.unmodifiable(tlsTrustedCertificates),
        listeners = List.unmodifiable(
          listeners ??
              [SipListener(transport: SipTransportKind.udp, port: sipPort)],
        ) {
    if (this.listeners.isEmpty) {
      throw ArgumentError('at least one listener is required');
    }
    final kinds = this.listeners.map((l) => l.transport).toSet();
    if (kinds.length != this.listeners.length) {
      throw ArgumentError('one listener per transport');
    }
    if (!_hostRe.hasMatch(domain)) {
      throw FormatException('invalid SIP domain', domain);
    }
    final base = this.tenantBaseDomain;
    if (base != null && (!_hostRe.hasMatch(base) || !base.contains('.'))) {
      throw FormatException('invalid tenantBaseDomain', base);
    }
    if (sipPort < 1 || sipPort > 65535) {
      throw ArgumentError.value(sipPort, 'sipPort', 'must be 1..65535');
    }
    if (media == MediaMode.rtpengine && rtpengineUrl == null) {
      throw ArgumentError('media: rtpengine requires rtpengineUrl');
    }
    if (ringTimeout <= Duration.zero) {
      throw ArgumentError.value(ringTimeout, 'ringTimeout', 'must be > 0');
    }
    if (rtpPortMin < 1024 ||
        rtpPortMax > 65535 ||
        rtpPortMax - rtpPortMin < 3) {
      throw ArgumentError('rtpPorts must be a range within 1024..65535');
    }
    if (mediaTimeout <= Duration.zero) {
      throw ArgumentError.value(mediaTimeout, 'mediaTimeout', 'must be > 0');
    }
    final workers = mediaWorkers;
    if (workers != null && (workers < 0 || workers > 64)) {
      throw ArgumentError.value(workers, 'mediaWorkers', 'must be 0..64');
    }
    final callWorkers = sipWorkers;
    if (callWorkers != null && (callWorkers < 0 || callWorkers > 64)) {
      throw ArgumentError.value(callWorkers, 'sipWorkers', 'must be 0..64');
    }
  }

  factory PabxConfig.fromJson(Map<String, Object?> json) {
    final mediaName = readOptionalString(json, 'media') ?? 'direct';
    final media = MediaMode.values.firstWhere(
      (m) => m.name == mediaName,
      orElse: () => throw FormatException('unknown media mode', mediaName),
    );
    final url = readOptionalString(json, 'rtpengineUrl');
    final listeners = json['listeners'];
    final (portMin, portMax) = _readPortRange(json['rtpPorts']);
    if (listeners != null &&
        (listeners is! List<Object?> ||
            listeners.any((l) => l is! Map<String, Object?>))) {
      throw const FormatException('"listeners" must be a list of mappings');
    }
    return PabxConfig(
      domain: readString(json, 'domain'),
      bindAddress: readOptionalString(json, 'bindAddress') ?? '0.0.0.0',
      sipPort: readInt(json, 'sipPort', fallback: 5060),
      media: media,
      rtpengineUrl: url == null ? null : Uri.parse(url),
      ringTimeout: Duration(
        seconds: readInt(json, 'ringTimeoutSeconds', fallback: 30),
      ),
      listeners: listeners == null
          ? null
          : [
              for (final l
                  in (listeners as List<Object?>).cast<Map<String, Object?>>())
                SipListener.fromJson(l),
            ],
      rtpPortMin: portMin,
      rtpPortMax: portMax,
      mediaTimeout: Duration(
        seconds: readInt(json, 'mediaTimeoutSeconds', fallback: 60),
      ),
      mediaWorkers: _readWorkers(json, 'mediaWorkers'),
      sipWorkers:
          json.containsKey('sipWorkers') ? _readWorkers(json, 'sipWorkers') : 0,
      tlsTrustedCertificates: readStringList(json, 'tlsTrustedCertificates'),
      tenantBaseDomain: readOptionalString(json, 'tenantBaseDomain'),
    );
  }

  /// `<key>: auto` (or absent) is `null`; else a count.
  static int? _readWorkers(Map<String, Object?> json, String key) =>
      switch (json[key]) {
        null || 'auto' => null,
        final int n => n,
        _ => throw FormatException(
            '"$key": expected auto or a number of workers',
          ),
      };

  /// `rtpPorts: 10000-20000`.
  static (int, int) _readPortRange(Object? value) {
    if (value == null) return (10000, 20000);
    final m = value is String
        ? RegExp(r'^\s*(\d+)\s*-\s*(\d+)\s*$').firstMatch(value)
        : null;
    if (m == null) {
      throw const FormatException('"rtpPorts": expected "<min>-<max>"');
    }
    return (int.parse(m[1]!), int.parse(m[2]!));
  }

  /// SIP domain and digest realm, e.g. `pbx.example.com`.
  final String domain;
  final String bindAddress;

  /// Port of the default UDP listener when [listeners] is not given.
  final int sipPort;

  /// SIP sockets to open, at most one per transport.
  final List<SipListener> listeners;
  final MediaMode media;
  final Uri? rtpengineUrl;

  /// Default no-answer timeout for calls to extensions.
  final Duration ringTimeout;

  /// UDP ports for `media: inprocess` relay legs (RTP even, RTCP + 1).
  final int rtpPortMin;
  final int rtpPortMax;

  /// `media: inprocess` hangs up answered calls whose media stopped for
  /// this long (calls on hold excepted).
  final Duration mediaTimeout;

  /// `media: inprocess` relays media on this many worker isolates started
  /// with the server, each on a slice of [rtpPortMin]..[rtpPortMax]; 0
  /// relays on the main isolate. `null` (`auto`) sizes it to the server:
  /// one worker per CPU core but one, 1 to 8.
  final int? mediaWorkers;

  /// Calls (routing and the B2BUA) run on this many worker isolates
  /// started with the server, behind the main isolate that keeps the
  /// sockets, registrar, presence and trunk monitor; 0 (the default) runs
  /// them on the main isolate. `null` (`auto`) sizes it to the server like
  /// [mediaWorkers].
  final int? sipWorkers;

  /// PEM files of extra root CAs outbound TLS trusts besides the
  /// platform's, e.g. the DigiCert roots Microsoft Teams Direct Routing
  /// chains to, which current Linux CA bundles may no longer carry.
  final List<String> tlsTrustedCertificates;

  /// Microsoft Teams Direct Routing hosting (docs/plans/MULTITENANCY.md):
  /// the carrier trunk's FQDN, e.g. `sbc1.example.com`. Tenant `<id>`'s
  /// derived trunk is `<id>.<tenantBaseDomain>`: calls Teams addresses
  /// to it are that tenant's, and the PBX names it in Contact on its
  /// calls to Teams. `null`: no derived trunks.
  final String? tenantBaseDomain;

  /// The same settings with SIP domain (and realm) [domain]: what a
  /// tenant's phones see.
  PabxConfig withDomain(String domain) => PabxConfig(
        domain: domain,
        bindAddress: bindAddress,
        sipPort: sipPort,
        media: media,
        rtpengineUrl: rtpengineUrl,
        ringTimeout: ringTimeout,
        listeners: listeners,
        rtpPortMin: rtpPortMin,
        rtpPortMax: rtpPortMax,
        mediaTimeout: mediaTimeout,
        mediaWorkers: mediaWorkers,
        sipWorkers: sipWorkers,
        tlsTrustedCertificates: tlsTrustedCertificates,
        tenantBaseDomain: tenantBaseDomain,
      );

  /// The tenant whose derived-trunk FQDN [host] is ([tenantBaseDomain]),
  /// by its id label; `null` when [host] isn't one.
  TenantId? derivedTenant(String host) {
    final base = tenantBaseDomain;
    final h = host.toLowerCase();
    if (base == null || !h.endsWith('.$base')) return null;
    return TenantId.tryParse(h.substring(0, h.length - base.length - 1));
  }

  static final _hostRe = RegExp(r'^[A-Za-z0-9]([A-Za-z0-9\-.]*[A-Za-z0-9])?$');

  Map<String, Object?> toJson() => {
        'domain': domain,
        'bindAddress': bindAddress,
        'sipPort': sipPort,
        'media': media.name,
        if (rtpengineUrl != null) 'rtpengineUrl': rtpengineUrl.toString(),
        'ringTimeoutSeconds': ringTimeout.inSeconds,
        'listeners': [for (final l in listeners) l.toJson()],
        'rtpPorts': '$rtpPortMin-$rtpPortMax',
        'mediaTimeoutSeconds': mediaTimeout.inSeconds,
        'mediaWorkers': mediaWorkers ?? 'auto',
        'sipWorkers': sipWorkers ?? 'auto',
        if (tlsTrustedCertificates.isNotEmpty)
          'tlsTrustedCertificates': tlsTrustedCertificates,
        if (tenantBaseDomain != null) 'tenantBaseDomain': tenantBaseDomain,
      };
}
