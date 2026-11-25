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
