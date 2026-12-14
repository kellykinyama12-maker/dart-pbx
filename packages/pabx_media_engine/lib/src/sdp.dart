import 'dart:io';

/// The parts of one `m=` section the relay needs.
final class SdpMedia {
  const SdpMedia({
    required this.kind,
    required this.port,
    required this.address,
    required this.rtcpPort,
    required this.direction,
    required this.hasCrypto,
  });

  /// `audio`, `video`, ...
  final String kind;

  /// RTP port; 0 for a rejected or disabled stream.
  final int port;

  /// Where the party receives this stream; `null` for `c=0.0.0.0` (old
  /// style hold) or an unparsable host.
  final InternetAddress? address;

  /// From `a=rtcp:`, else [port] + 1.
  final int rtcpPort;

  /// `sendrecv`, `sendonly`, `recvonly` or `inactive`.
  final String direction;

  /// SDES `a=crypto` keys are present (SRTP end to end).
  final bool hasCrypto;

  bool get isHold => direction != 'sendrecv' || address == null;
}

bool _isAny(InternetAddress a) => a.rawAddress.every((b) => b == 0);

const _directions = {'sendrecv', 'sendonly', 'recvonly', 'inactive'};

List<String> _lines(String sdp) => sdp
    .split('\n')
    .map((l) => l.trimRight())
    .where((l) => l.isNotEmpty)
    .toList();

String? _connectionHost(String line) {
  final f = line.substring(2).trim().split(RegExp(r'\s+'));
  return f.length >= 3 ? f[2].split('/').first : null;
}

/// Parses every `m=` section of [sdp].
List<SdpMedia> parseSdpMedia(String sdp) {
  String? sessionHost;
  var sessionDirection = 'sendrecv';
  final out = <SdpMedia>[];

  String? kind;
  var port = 0;
  String? host;
  int? rtcp;
  String? direction;
  var crypto = false;

  void finish() {
    if (kind == null) return;
    final h = host ?? sessionHost;
    final address = h == null ? null : InternetAddress.tryParse(h);
    out.add(
      SdpMedia(
        kind: kind,
        port: port,
        address: address == null || _isAny(address) ? null : address,
        rtcpPort: rtcp ?? port + 1,
        direction: direction ?? sessionDirection,
        hasCrypto: crypto,
      ),
    );
  }

  for (final line in _lines(sdp)) {
    if (line.startsWith('m=')) {
      finish();
      final f = line.substring(2).split(RegExp(r'\s+'));
      kind = f.first;
      port = f.length > 1 ? int.tryParse(f[1].split('/').first) ?? 0 : 0;
      host = null;
      rtcp = null;
      direction = null;
      crypto = false;
    } else if (line.startsWith('c=')) {
      if (kind == null) {
        sessionHost = _connectionHost(line);
      } else {
        host = _connectionHost(line);
      }
    } else if (line.startsWith('a=')) {
      final attr = line.substring(2);
      if (_directions.contains(attr)) {
        if (kind == null) {
          sessionDirection = attr;
        } else {
          direction = attr;
        }
      } else if (kind != null && attr.startsWith('rtcp:')) {
        rtcp =
            int.tryParse(attr.substring(5).trim().split(RegExp(r'\s+')).first);
      } else if (kind != null && attr.startsWith('crypto:')) {
        crypto = true;
      }
    }
  }
  finish();
  return out;
}

/// Rewrites [sdp] so every relayed stream points at the engine.
///
/// `c=` lines get [address]; the `o=` line too when [replaceOrigin].
/// Stream `i` gets RTP port `ports[i].$1` and an explicit
/// `a=rtcp:ports[i].$2`; streams whose entry is `null` are left alone.
/// `a=rtcp-mux` and ICE candidates are removed: they describe the
/// party's own sockets, which the other side must not use.
String rewriteSdp(
  String sdp, {
  required InternetAddress address,
  required List<(int, int)?> ports,
  bool replaceOrigin = true,
}) {
  final family = address.type == InternetAddressType.IPv6 ? 'IP6' : 'IP4';
  final out = <String>[];
  var index = -1;

  void endSection() {
    if (index < 0 || index >= ports.length) return;
    final p = ports[index];
    if (p != null) out.add('a=rtcp:${p.$2}');
  }

  for (final line in _lines(sdp)) {
    if (line.startsWith('m=')) {
      endSection();
      index++;
      final p = index < ports.length ? ports[index] : null;
      if (p == null) {
        out.add(line);
      } else {
        final f = line.split(' ');
        f[1] = '${p.$1}';
        out.add(f.join(' '));
      }
    } else if (line.startsWith('c=')) {
      out.add('c=IN $family ${address.address}');
    } else if (line.startsWith('o=') && replaceOrigin) {
      final f = line.split(' ');
      if (f.length >= 6) {
        f[f.length - 2] = family;
        f[f.length - 1] = address.address;
      }
      out.add(f.join(' '));
    } else if (index >= 0 &&
        (line.startsWith('a=rtcp:') ||
            line == 'a=rtcp-mux' ||
            line.startsWith('a=candidate:') ||
            line == 'a=end-of-candidates')) {
      continue;
    } else {
      out.add(line);
    }
  }
  endSection();
  return '${out.join('\r\n')}\r\n';
}

/// The payload formats of one `m=` section.
final class SdpFormats {
  const SdpFormats(this.payloadTypes, this.rtpmap);

  /// In the `m=` line's (preference) order.
  final List<int> payloadTypes;

  /// `a=rtpmap` values by payload type, e.g. `{0: 'PCMU/8000'}`.
  final Map<int, String> rtpmap;

  /// The RFC 4733 `telephone-event` payload type, if offered.
  int? get telephoneEvent => [
        for (final pt in payloadTypes)
          if (rtpmap[pt]?.toLowerCase().startsWith('telephone-event/') ?? false)
            pt,
      ].firstOrNull;

  /// The `telephone-event` payload type at clock [rate], else the first.
  int? telephoneEventAt(int rate) {
    final all = [
      for (final pt in payloadTypes)
        if (rtpmap[pt]?.toLowerCase().startsWith('telephone-event/') ?? false)
          pt,
    ];
    return all.where((pt) => clockRate(pt) == rate).firstOrNull ??
        all.firstOrNull;
  }

  /// The RTP clock rate `a=rtpmap` gives payload type [pt], if any.
  int? clockRate(int? pt) {
    final map = pt == null ? null : rtpmap[pt];
    if (map == null) return null;
    final parts = map.split('/');
    return parts.length < 2 ? null : int.tryParse(parts[1]);
  }
}

/// Formats of `m=` section [index] of [sdp].
SdpFormats sdpFormats(String sdp, int index) {
  var i = -1;
  final pts = <int>[];
  final rtpmap = <int, String>{};
  for (final line in _lines(sdp)) {
    if (line.startsWith('m=')) {
      i++;
      if (i == index) {
        pts.addAll(
          line.split(' ').skip(3).map(int.tryParse).whereType<int>(),
        );
      }
    } else if (i == index && line.startsWith('a=rtpmap:')) {
      final rest = line.substring(9);
      final sp = rest.indexOf(' ');
      final pt = sp < 0 ? null : int.tryParse(rest.substring(0, sp));
      if (pt != null) rtpmap[pt] = rest.substring(sp + 1).trim();
    }
  }
  return SdpFormats(pts, rtpmap);
}

/// Rewrites `m=` section [index] of [sdp] to offer exactly
/// [payloadTypes]. `a=rtpmap` / `a=fmtp` lines of other payload types are
/// removed; [add] supplies attribute lines (`a=rtpmap:...`) for payload
/// types the section doesn't describe yet. They go before the section's
/// first attribute, keeping RFC 4566 line order.
String setSdpFormats(
  String sdp,
  int index, {
  required List<int> payloadTypes,
  List<String> add = const [],
}) {
  final keep = payloadTypes.toSet();
  final out = <String>[];
  var i = -1;
  var pending = <String>[];
  bool formatLineFor(String line, String prefix) {
    if (!line.startsWith(prefix)) return false;
    final rest = line.substring(prefix.length);
    final pt = int.tryParse(rest.split(' ').first);
    return pt != null && !keep.contains(pt);
  }

  for (final line in _lines(sdp)) {
    if (line.startsWith('m=')) {
      out.addAll(pending);
      pending = [];
      i++;
      if (i == index) {
        out.add([...line.split(' ').take(3), ...payloadTypes].join(' '));
        pending = [...add];
        continue;
      }
    } else if (i == index) {
      if (formatLineFor(line, 'a=rtpmap:') || formatLineFor(line, 'a=fmtp:')) {
        continue;
      }
      if (line.startsWith('a=') && pending.isNotEmpty) {
        out.addAll(pending);
        pending = [];
      }
    }
    out.add(line);
  }
  out.addAll(pending);
  return '${out.join('\r\n')}\r\n';
}

/// One SDES `a=crypto` line (RFC 4568).
final class SdpCrypto {
  const SdpCrypto(this.tag, this.suite, this.inlineKey, {this.hasMki = false});

  final String tag;
  final String suite;

  /// Base64 key||salt of the `inline:` parameter (lifetime and MKI cut).
  final String inlineKey;

  /// The key has an MKI (`|mki:length`), which the engine doesn't do.
  final bool hasMki;
}

/// The `a=crypto` lines of `m=` section [index] of [sdp].
List<SdpCrypto> sdpCryptos(String sdp, int index) {
  var i = -1;
  final out = <SdpCrypto>[];
  for (final line in _lines(sdp)) {
    if (line.startsWith('m=')) {
      i++;
    } else if (i == index && line.startsWith('a=crypto:')) {
      final f = line.substring(9).trim().split(RegExp(r'\s+'));
      if (f.length < 3 || !f[2].startsWith('inline:')) continue;
      final parts = f[2].substring(7).split('|');
      out.add(
        SdpCrypto(
          f[0],
          f[1],
          parts.first,
          hasMki: parts.skip(1).any((p) => p.contains(':')),
        ),
      );
    }
  }
  return out;
}

/// Sets `m=` section [index] of [sdp] to a secure (`RTP/SAVP`) or plain
/// (`RTP/AVP`) profile; replaces its `a=crypto` lines with [crypto] (none
/// when `null`).
String setSdpSecurity(
  String sdp,
  int index, {
  required bool secure,
  String? crypto,
}) {
  final out = <String>[];
  var i = -1;
  for (final line in _lines(sdp)) {
    if (line.startsWith('m=')) {
      i++;
      if (i == index) {
        final f = line.split(' ');
        if (f.length > 2) {
          final avpf = f[2].endsWith('AVPF');
          f[2] = secure
              ? (avpf ? 'RTP/SAVPF' : 'RTP/SAVP')
              : (avpf ? 'RTP/AVPF' : 'RTP/AVP');
        }
        out.add(f.join(' '));
        if (crypto != null) out.add(crypto);
        continue;
      }
    } else if (i == index && line.startsWith('a=crypto:')) {
      continue;
    }
    out.add(line);
  }
  return '${out.join('\r\n')}\r\n';
}

/// The transport profile of each `m=` section (`RTP/AVP`,
/// `UDP/TLS/RTP/SAVPF`, ...).
List<String> sdpProtos(String sdp) => [
      for (final line in _lines(sdp))
        if (line.startsWith('m='))
          line.split(RegExp(r'\s+')).elementAtOrNull(2) ?? '',
    ];

/// WebRTC's DTLS-SRTP profile (`UDP/TLS/RTP/SAVP` or `SAVPF`).
bool isDtlsProto(String proto) => proto.startsWith('UDP/TLS/RTP/SAVP');

/// RTP over QUIC (`QUIC/RTP/AVP` or `QUIC/RTP/AVPF`,
/// draft-dawkins-avtcore-sdp-rtp-quic).
bool isRoqProto(String proto) => proto.startsWith('QUIC/RTP/');

/// RoQ with SRTP inside QUIC (`QUIC/RTP/SAVP...`), which the engine
/// doesn't terminate.
bool isSecureRoqProto(String proto) => proto.startsWith('QUIC/RTP/SAVP');

/// What a RoQ party's `m=` section says about its QUIC transport: none of
/// it may reach the other side.
const _roqAttributes = [
  'setup', 'connection', 'fingerprint', 'rtcp-mux', 'rtcp', 'tls-id', //
];

bool _isRoqLine(String line) => _roqAttributes.any(
      (a) => line == 'a=$a' || line.startsWith('a=$a:'),
    );

/// Removes the RoQ transport of `m=` section [index] of [sdp], which
/// becomes plain `RTP/AVP` (or `RTP/AVPF`): the engine terminates it.
String stripRoq(String sdp, int index) {
  final out = <String>[];
  var i = -1;
  for (final line in _lines(sdp)) {
    if (line.startsWith('m=')) {
      i++;
      if (i == index) {
        final f = line.split(' ');
        if (f.length > 2) f[2] = f[2].substring('QUIC/'.length);
        out.add(f.join(' '));
        continue;
      }
    } else if (i == index && _isRoqLine(line)) {
      continue;
    }
    out.add(line);
  }
  return '${out.join('\r\n')}\r\n';
}

/// Makes `m=` section [index] of [sdp] a RoQ one toward a party the
/// engine terminates: [proto] and the [lines] (setup, connection,
/// fingerprint, rtcp-mux) replace its own transport attributes.
String setSdpRoq(
  String sdp,
  int index, {
  required String proto,
  required List<String> lines,
}) {
  final out = <String>[];
  var i = -1;
  for (final line in _lines(sdp)) {
    if (line.startsWith('m=')) {
      // At the end of the section: after any media-level c= and b=.
      if (i == index) out.addAll(lines);
      i++;
      if (i == index) {
        final f = line.split(' ');
        if (f.length > 2) f[2] = proto;
        out.add(f.join(' '));
        continue;
      }
    } else if (i == index &&
        (_isRoqLine(line) || line.startsWith('a=crypto:'))) {
      continue;
    }
    out.add(line);
  }
  if (i == index) out.addAll(lines);
  return '${out.join('\r\n')}\r\n';
}

/// The value of the first `a=[name]:` of `m=` section [index] of [sdp],
/// else of the session (for attributes that may be either).
String? sdpAttribute(String sdp, int index, String name) {
  var i = -1;
  String? session;
  for (final line in _lines(sdp)) {
    if (line.startsWith('m=')) {
      i++;
    } else if (line.startsWith('a=$name:')) {
      final value = line.substring(name.length + 3).trim();
      if (i == index) return value;
      if (i < 0) session ??= value;
    }
  }
  return session;
}

/// [sdp] has a session-level line starting with [prefix].
bool sdpSessionHas(String sdp, String prefix) {
  for (final line in _lines(sdp)) {
    if (line.startsWith('m=')) return false;
    if (line.startsWith(prefix)) return true;
  }
  return false;
}

/// What a WebRTC party's SDP says about its own transport: ICE, DTLS,
/// bundling, header extensions. None of it may reach the other side.
const _webRtcAttributes = [
  'ice-ufrag', 'ice-pwd', 'ice-options', 'ice-lite', 'candidate', //
  'end-of-candidates', 'fingerprint', 'setup', 'tls-id', 'mid', 'group',
  'msid', 'msid-semantic', 'ssrc', 'ssrc-group', 'extmap',
  'extmap-allow-mixed', 'rtcp-fb', 'rtcp-rsize', 'rtcp-mux', 'crypto',
];

bool _isWebRtcLine(String line) => _webRtcAttributes.any(
      (a) =>
          line == 'a=$a' ||
          line.startsWith('a=$a:') ||
          line.startsWith('a=$a '),
    );

/// Removes the WebRTC transport of [sdp]'s session and of `m=` section
/// [index], which becomes plain `RTP/AVP` (the engine terminates it).
String stripWebRtc(String sdp, int index) {
  final out = <String>[];
  var i = -1;
  for (final line in _lines(sdp)) {
    if (line.startsWith('m=')) {
      i++;
      if (i == index) {
        final f = line.split(' ');
        if (f.length > 2) f[2] = 'RTP/AVP';
        out.add(f.join(' '));
        continue;
      }
    } else if ((i < 0 || i == index) && _isWebRtcLine(line)) {
      continue;
    }
    out.add(line);
  }
  return '${out.join('\r\n')}\r\n';
}

/// Makes `m=` section [index] of [sdp] a WebRTC one toward a party the
/// engine terminates: [proto], `a=mid:`[mid] and the [lines] (ICE,
/// fingerprint, setup, rtcp-mux, candidate) replace its own; [session]
/// lines go at the end of the session part (once, when not there yet).
String setSdpWebRtc(
  String sdp,
  int index, {
  required String proto,
  required String mid,
  required List<String> lines,
  List<String> session = const [],
}) {
  final out = <String>[];
  var i = -1;
  void endSession() {
    for (final l in session) {
      if (!out.contains(l)) out.add(l);
    }
  }

  for (final line in _lines(sdp)) {
    if (line.startsWith('m=')) {
      if (i < 0) endSession();
      i++;
      if (i == index) {
        final f = line.split(' ');
        if (f.length > 2) f[2] = proto;
        out
          ..add(f.join(' '))
          ..add('a=mid:$mid')
          ..addAll(lines);
        continue;
      }
    } else if (i == index && _isWebRtcLine(line)) {
      continue;
    }
    out.add(line);
  }
  if (i < 0) endSession();
  return '${out.join('\r\n')}\r\n';
}
