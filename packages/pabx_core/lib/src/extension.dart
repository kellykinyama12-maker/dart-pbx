import 'json.dart';
import 'values.dart';

/// Whether an extension's (or a trunk's) calls use SDES-SRTP (decisions
/// D-010, D-016). The PBX checks the INVITE's SDP offer. With direct
/// media or rtpengine it never rewrites it; with `media: inprocess` it
/// converts between RTP and SRTP instead of refusing callees.
enum SrtpPolicy {
  /// The phones don't do SRTP: offers that require it (`RTP/SAVP`) are
  /// refused with 488, or converted to RTP.
  off,

  /// Whatever the phones negotiate (default).
  optional,

  /// Calls from and to the extension must offer SRTP (`a=crypto`), else
  /// 488; plain RTP offers to it are converted to SRTP with
  /// `media: inprocess`.
  required,

  /// A WebRTC browser: its media is DTLS-SRTP with ICE
  /// (`UDP/TLS/RTP/SAVPF`). With `media: inprocess` the PBX terminates it
  /// (ICE-lite, DTLS server, the browser's certificate checked against
  /// its SDP fingerprint) and converts for the other party; otherwise
  /// only DTLS offers reach it.
  dtls,

  /// RTP over QUIC (RoQ, draft-ietf-avtcore-rtp-over-quic-14,
  /// `QUIC/RTP/AVP`): a phone whose media rides a QUIC connection that
  /// survives network changes. With `media: inprocess` the PBX is its
  /// QUIC server (the phone pins the PBX's certificate by its SDP
  /// fingerprint) and converts for the other party. RoQ needs
  /// `media: inprocess`: otherwise RoQ offers get 488 (the phone retries
  /// with RTP).
  roq;

  /// The `srtp` field of [json]; [optional] when absent.
  static SrtpPolicy read(Map<String, Object?> json) {
    final name = readOptionalString(json, 'srtp');
    if (name == null) return SrtpPolicy.optional;
    for (final p in SrtpPolicy.values) {
      if (p.name == name) return p;
    }
    throw FormatException(
        'srtp must be off, optional, required or dtls: $name');
  }
}

/// Codec names an extension can list in [Extension.codecs].
const supportedCodecs = ['pcmu', 'pcma', 'g722', 'opus'];

/// Where an extension's calls go instead of (or after) ringing it.
/// Targets are dial strings, routed as if the extension dialled them.
final class CallForwarding {
  CallForwarding({
    this.always,
    this.busy,
    this.noAnswer,
    this.noAnswerAfter = const Duration(seconds: 20),
    this.unreachable,
  }) {
    for (final (name, v) in [
      ('always', always),
      ('busy', busy),
      ('noAnswer', noAnswer),
      ('unreachable', unreachable),
    ]) {
      if (v != null && !_dialRe.hasMatch(v)) {
        throw FormatException('forward.$name: invalid number', v);
      }
    }
    if (noAnswerAfter <= Duration.zero) {
      throw ArgumentError.value(noAnswerAfter, 'noAnswerAfter', 'must be > 0');
    }
  }

  factory CallForwarding.fromJson(Map<String, Object?> json) => CallForwarding(
        always: readOptionalString(json, 'always'),
        busy: readOptionalString(json, 'busy'),
        noAnswer: readOptionalString(json, 'noAnswer'),
        noAnswerAfter:
            Duration(seconds: readInt(json, 'noAnswerSeconds', fallback: 20)),
        unreachable: readOptionalString(json, 'unreachable'),
      );

  static final none = CallForwarding();
  static final _dialRe = RegExp(r'^[0-9*#+]+$');

  /// Every call goes here; the extension never rings.
  final String? always;

  /// When every device is busy (486), DND is on, or the extension is in a
  /// call with call waiting off.
  final String? busy;

  /// When the extension rings for [noAnswerAfter] without answering.
  final String? noAnswer;
  final Duration noAnswerAfter;

  /// When no device is registered.
  final String? unreachable;

  bool get isEmpty =>
      always == null && busy == null && noAnswer == null && unreachable == null;

  Map<String, Object?> toJson() => {
        if (always != null) 'always': always,
        if (busy != null) 'busy': busy,
        if (noAnswer != null) 'noAnswer': noAnswer,
        'noAnswerSeconds': noAnswerAfter.inSeconds,
        if (unreachable != null) 'unreachable': unreachable,
      };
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
    CallForwarding? forward,
    this.dnd = false,
    this.callWaiting = true,
    List<String>? codecs,
    this.callerId,
    this.privacy = false,
    this.trunk = false,
    this.pickupGroup,
  })  : forward = forward ?? CallForwarding.none,
        codecs =
            codecs == null ? null : List.unmodifiable(_checkCodecs(codecs)),
        ha1 = _checkHa1(ha1) {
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
        srtp: SrtpPolicy.read(json),
        forward: switch (json['forward']) {
          null => null,
          final Map<String, Object?> m => CallForwarding.fromJson(m),
          _ => throw const FormatException('"forward": expected a mapping'),
        },
        dnd: readBool(json, 'dnd', fallback: false),
        callWaiting: readBool(json, 'callWaiting', fallback: true),
        codecs: switch (json['codecs']) {
          null => null,
          final List<Object?> l when l.every((c) => c is String) =>
            l.cast<String>(),
          _ =>
            throw const FormatException('"codecs": expected a list of names'),
        },
        callerId: switch (readOptionalString(json, 'callerId')) {
          null => null,
          final id => E164Number(id),
        },
        privacy: readBool(json, 'privacy', fallback: false),
        trunk: readBool(json, 'trunk', fallback: false),
        pickupGroup: readOptionalString(json, 'pickupGroup'),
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

  final CallForwarding forward;

  /// Do not disturb: calls are treated as busy (and may forward).
  final bool dnd;

  /// Whether a second call rings while the extension is in a call.
  final bool callWaiting;

  /// Codecs this extension's phones may use, in preference order (from
  /// [supportedCodecs]); `null` for whatever they offer. With
  /// `media: inprocess` the PBX translates when the other party has no
  /// codec in common: `[opus]` keeps a browser on Opus (in-band FEC,
  /// better audio over lossy paths) whatever the far end speaks.
  final List<String>? codecs;

  /// The number trunk calls present for this extension (its DID);
  /// defaults to the trunk's [Trunk.callerId].
  final E164Number? callerId;

  /// Withhold this extension's identity on every call (`Privacy: id`,
  /// RFC 3323); dialling the withhold prefix does it for one call.
  final bool privacy;

  /// Another PBX or IVR that registers as this extension (a registered
  /// trunk). Calls to it carry the dialled number in the Request-URI and
  /// `To`; its own calls may come from any `From` user (the digest user
  /// must still be [sipUser]), and the caller number in its
  /// `P-Asserted-Identity` or `From` is passed on as the caller ID.
  final bool trunk;

  /// Extensions in the same group can pick up each other's ringing calls.
  final String? pickupGroup;

  static List<String> _checkCodecs(List<String> codecs) {
    if (codecs.isEmpty) throw const FormatException('codecs: empty list');
    for (final c in codecs) {
      if (!supportedCodecs.contains(c)) {
        throw FormatException(
            'codecs: unknown codec (${supportedCodecs.join(', ')})', c);
      }
    }
    return codecs;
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
    CallForwarding? forward,
    bool? dnd,
    bool? callWaiting,
    List<String>? codecs,
    E164Number? callerId,
    bool? privacy,
    bool? trunk,
    String? pickupGroup,
  }) =>
      Extension(
        number: number,
        sipUser: sipUser ?? this.sipUser,
        ha1: ha1 ?? this.ha1,
        displayName: displayName ?? this.displayName,
        maxDevices: maxDevices ?? this.maxDevices,
        enabled: enabled ?? this.enabled,
        srtp: srtp ?? this.srtp,
        forward: forward ?? this.forward,
        dnd: dnd ?? this.dnd,
        callWaiting: callWaiting ?? this.callWaiting,
        codecs: codecs ?? this.codecs,
        callerId: callerId ?? this.callerId,
        privacy: privacy ?? this.privacy,
        trunk: trunk ?? this.trunk,
        pickupGroup: pickupGroup ?? this.pickupGroup,
      );

  Map<String, Object?> toJson() => {
        'number': number.value,
        'sipUser': sipUser.value,
        'ha1': ha1,
        if (displayName != null) 'displayName': displayName,
        'maxDevices': maxDevices,
        'enabled': enabled,
        if (srtp != SrtpPolicy.optional) 'srtp': srtp.name,
        if (!forward.isEmpty) 'forward': forward.toJson(),
        if (dnd) 'dnd': true,
        if (!callWaiting) 'callWaiting': false,
        if (codecs != null) 'codecs': codecs,
        if (callerId != null) 'callerId': callerId!.value,
        if (privacy) 'privacy': true,
        if (trunk) 'trunk': true,
        if (pickupGroup != null) 'pickupGroup': pickupGroup,
      };

  @override
  String toString() => 'Extension(${number.value}, ${sipUser.value})';
}
