import 'json.dart';

/// Where call media flows.
enum MediaMode {
  /// Phones exchange RTP directly; the PBX only relays SDP. LAN only.
  direct,

  /// Media is anchored in an external rtpengine (`rtpengineUrl`).
  rtpengine,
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
  }) {
    if (!_hostRe.hasMatch(domain)) {
      throw FormatException('invalid SIP domain', domain);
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
  }

  factory PabxConfig.fromJson(Map<String, Object?> json) {
    final mediaName = readOptionalString(json, 'media') ?? 'direct';
    final media = MediaMode.values.firstWhere(
      (m) => m.name == mediaName,
      orElse: () => throw FormatException('unknown media mode', mediaName),
    );
    final url = readOptionalString(json, 'rtpengineUrl');
    return PabxConfig(
      domain: readString(json, 'domain'),
      bindAddress: readOptionalString(json, 'bindAddress') ?? '0.0.0.0',
      sipPort: readInt(json, 'sipPort', fallback: 5060),
      media: media,
      rtpengineUrl: url == null ? null : Uri.parse(url),
      ringTimeout: Duration(
        seconds: readInt(json, 'ringTimeoutSeconds', fallback: 30),
      ),
    );
  }

  /// SIP domain and digest realm, e.g. `pbx.example.com`.
  final String domain;
  final String bindAddress;
  final int sipPort;
  final MediaMode media;
  final Uri? rtpengineUrl;

  /// Default no-answer timeout for calls to extensions.
  final Duration ringTimeout;

  static final _hostRe = RegExp(r'^[A-Za-z0-9]([A-Za-z0-9\-.]*[A-Za-z0-9])?$');

  Map<String, Object?> toJson() => {
        'domain': domain,
        'bindAddress': bindAddress,
        'sipPort': sipPort,
        'media': media.name,
        if (rtpengineUrl != null) 'rtpengineUrl': rtpengineUrl.toString(),
        'ringTimeoutSeconds': ringTimeout.inSeconds,
      };
}
