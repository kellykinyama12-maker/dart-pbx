import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:pabx_media/pabx_media.dart';
import 'package:pabx_roq/pabx_roq.dart';
import 'package:pabx_rtp/pabx_rtp.dart';
import 'package:pabx_webrtc/pabx_webrtc.dart';
import 'package:pure_dart_webrtc/rtp.dart' show Packet;
import 'package:pure_dart_webrtc/rtp_codecs.dart' show DtmfDepacketizer;
import 'package:sip_media/sip_media.dart';

import 'sdp.dart';
import 'worker_pool.dart';

/// The codecs a call party may use, in preference order; `null` for no
/// restriction. [caller] is the party whose offer created the call.
typedef CodecPolicy = List<AudioCodec>? Function(
  String callId, {
  required bool caller,
});

/// How a call party's media is carried between it and the PBX.
enum MediaSecurity {
  /// Plain RTP (`RTP/AVP`).
  rtp,

  /// SDES-SRTP (`RTP/SAVP` with `a=crypto`).
  srtp,

  /// WebRTC: DTLS-SRTP with ICE-lite and rtcp-mux (`UDP/TLS/RTP/SAVPF`).
  /// The engine always terminates it (the party's DTLS server).
  dtls,

  /// RTP over QUIC (`QUIC/RTP/AVP`, draft-ietf-avtcore-rtp-over-quic-14).
  /// The engine always terminates it (the party's QUIC server).
  roq,
}

/// The [MediaSecurity] a call party must use; `null` takes what the other
/// party offers. [caller] is the party whose offer created the call.
typedef MediaSecurityPolicy = MediaSecurity? Function(
  String callId, {
  required bool caller,
});

/// An rtpengine-compatible media relay running inside the PBX process
/// (decision D-002): [RtpengineClient] and [MediaAnchor] talk to it
/// through the [RtpengineTransport] interface instead of HTTP.
///
/// Each call has two parties, identified by the rtpengine tags. Every
/// request carries the SDP of the party that sent it: `offer` the
/// `fromTag`'s, `answer` the `toTag`'s. The engine points that party's
/// [RelayLeg]s at the addresses in its SDP and returns the SDP rewritten
/// to the legs facing the *other* party, so both send their media to the
/// PBX. Streams are relayed byte for byte, so codecs are never changed
/// and end-to-end SDES-SRTP keeps working.
///
/// Supported: `GET /ping`, `/stats`, `/calls`, `/calls/{id}`;
/// `POST /calls/{id}/offer|answer`; `DELETE /calls/{id}` (the whole
/// call); `POST /calls/{id}/legs/{tag}/block|unblock/media`. DTMF
/// control, recording, ICE, DTLS and profile changes get 501.
///
/// **Codecs.** With a [codecPolicy], each party gets only the codecs it
/// allows. The engine negotiates the first audio stream per leg: the
/// offer to the callee lists the callee's allowed codecs, the caller's own
/// first. If the callee picks one the caller offered, media is relayed
/// unchanged as before; otherwise the caller is answered with its own
/// first codec and an [RtpTranscoder] translates each direction (G.711
/// µ-law / A-law, G.722, Opus; DTMF payload types mapped, and DTMF
/// durations and timestamps rescaled across clock rates). Each party
/// keeps the payload types its own SDP gave (Opus's is dynamic: 111 in
/// Chrome, 109 in Firefox). End-to-end SRTP streams (`a=crypto`) are
/// never transcoded.
///
/// **SRTP termination.** With an [srtpPolicy], a party that must use SRTP
/// while the other uses plain RTP (or the reverse) gets its own SDES keys
/// from the engine, and its [RelayLeg] encrypts and decrypts: an RTP
/// offer goes on as `RTP/SAVP` with an engine `a=crypto`
/// (`AES_CM_128_HMAC_SHA1_80`), an SRTP offer as `RTP/AVP` and its offerer
/// is answered with an engine key of the suite it chose. Engine keys stay
/// the same across re-INVITEs. Terminated streams may be transcoded.
///
/// **WebRTC.** A party whose SDP is DTLS-SRTP (`UDP/TLS/RTP/SAVPF`), or
/// whose policy is [MediaSecurity.dtls], is a browser: the engine is its
/// ICE-lite agent and DTLS server ([WebRtcLeg]) and gives it its own
/// fingerprint, ICE credentials and host candidate; the other party sees
/// plain `RTP/AVP` (or SDES-SRTP, by its own policy), never the browser's
/// transport. The browser must prove it holds the certificate its SDP
/// announced before any media flows. `a=setup:passive` from a browser
/// (asking the engine to be the DTLS client) gets 501.
///
/// **RTP over QUIC.** A party whose SDP is `QUIC/RTP/AVP` (or `AVPF`), or
/// whose policy is [MediaSecurity.roq], gets a [RoqLeg]: the engine is
/// the QUIC server (`a=setup:passive`, its certificate in `a=fingerprint`
/// for the party to pin) and the party must present the certificate its
/// own `a=fingerprint` names (mutual TLS). All of a party's RoQ streams
/// (audio, video) share one connection, on the first one's port: the
/// first `a=connection:new`, the others `a=connection:existing`, each
/// stream's flow identifier its `m=` index, RTP and RTCP on it. The other
/// party sees plain `RTP/AVP` (or SDES-SRTP by its policy). The party's
/// connection follows it across address changes. Asking the engine to be
/// the QUIC client (`a=setup:passive`), SRTP inside QUIC
/// (`QUIC/RTP/SAVP`) or RoQ without a SHA-256 `a=fingerprint` gets 501.
///
/// **Media timeout.** An answered call whose media stops for
/// [mediaTimeout] (and is not on hold) is reported once on
/// [mediaTimeouts].
///
/// **DTMF.** RFC 4733 digits a party sends (telephone-event, at any
/// clock rate its SDP gives) are reported once each, when they end, on
/// [dtmf]; the packets are relayed as before. A party whose SDP has no
/// telephone-event can only send tones in its audio: its G.711, G.722 or
/// Opus is decoded and a [DtmfDetector] listens ([MediaDtmf.inband]).
final class InProcessMediaEngine implements MediaEngine {
  InProcessMediaEngine({
    required this.pool,
    required this.advertisedAddress,
    this.mediaTimeout = const Duration(seconds: 60),
    Duration checkInterval = const Duration(seconds: 5),
    DateTime Function()? clock,
    this.codecPolicy,
    this.srtpPolicy,
    DtlsIdentity? dtlsIdentity,
    RoqIdentity? roqIdentity,
  })  : _dtlsIdentity = dtlsIdentity,
        _roqIdentity = roqIdentity,
        _clock = clock ?? DateTime.now {
    _timer = Timer.periodic(checkInterval, (_) => checkTimeouts());
  }

  final RtpPortPool pool;

  /// The address put into rewritten SDP: where parties send media.
  final InternetAddress advertisedAddress;
  final Duration mediaTimeout;
  final CodecPolicy? codecPolicy;
  final MediaSecurityPolicy? srtpPolicy;
  final DateTime Function() _clock;
  late final Timer _timer;

  DtlsIdentity? _dtlsIdentity;

  /// The engine's DTLS certificate toward browsers (made on first use).
  DtlsIdentity get dtlsIdentity => _dtlsIdentity ??= DtlsIdentity();

  RoqIdentity? _roqIdentity;

  /// The engine's QUIC certificate toward RoQ parties (made on first use).
  RoqIdentity get roqIdentity => _roqIdentity ??= RoqIdentity();

  final Map<String, _Call> _calls = {};
  final StreamController<String> _timeouts = StreamController.broadcast();
  final StreamController<MediaDtmf> _dtmf = StreamController.broadcast();
  bool _closed = false;

  /// Call-IDs whose media timed out.
  @override
  Stream<String> get mediaTimeouts => _timeouts.stream;

  @override
  Stream<MediaDtmf> get dtmf => _dtmf.stream;

  /// Call-IDs the engine is relaying.
  @override
  Iterable<String> get callIds => _calls.keys;

  @override
  Future<RtpengineResponse> request(RtpengineRequest req) async {
    if (_closed) return _error(503, 'engine closed');
    final segs = req.path.split('/').where((s) => s.isNotEmpty).toList();
    final method = req.method;
    try {
      switch (segs) {
        case ['ping'] when method == 'GET':
          return RtpengineResponse(
            statusCode: 200,
            bodyBytes: Uint8List.fromList(utf8.encode('pong')),
          );
        case ['stats'] when method == 'GET':
          return _json({
            'calls': _calls.length,
            'legs': _calls.values.fold<int>(0, (n, c) => n + c.legCount),
            'portsInUse': pool.inUse,
          });
        case ['calls'] when method == 'GET':
          return _json({'calls': _calls.keys.toList()});
        case ['calls', final id] when method == 'GET':
          final call = _calls[Uri.decodeComponent(id)];
          if (call == null) return _error(404, 'Unknown call');
          return _json(call.toJson(Uri.decodeComponent(id)));
        case ['calls', final id] when method == 'DELETE':
          final callId = Uri.decodeComponent(id);
          final call = _calls.remove(callId);
          await call?.close();
          return _json({
            'deleted': [if (call != null) callId],
          });
        case ['calls', final id, final op]
            when method == 'POST' && (op == 'offer' || op == 'answer'):
          return await _offerAnswer(
            Uri.decodeComponent(id),
            op,
            req.body ?? {},
          );
        case ['calls', final id, 'legs', final tag, final action, 'media']
            when method == 'POST' && (action == 'block' || action == 'unblock'):
          final party = _calls[Uri.decodeComponent(id)]
              ?.parties[Uri.decodeComponent(tag)];
          if (party == null) return _error(404, 'Unknown leg');
          for (final leg in party.legs.whereType<RelayLeg>()) {
            leg.blocked = action == 'block';
          }
          return _json({'ok': true});
        case ['calls', _, 'legs', _, _, 'dtmf'] ||
              ['calls', _, 'dtmf'] ||
              ['calls', _, 'recording', ...]:
          return _error(501, 'not supported by the in-process engine');
      }
    } on StateError catch (e) {
      // Port pool exhausted.
      return _error(503, e.message);
    }
    return _error(404, 'Not Found');
  }

  Future<RtpengineResponse> _offerAnswer(
    String callId,
    String op,
    Map<String, Object?> body,
  ) async {
    final fromTag = body['fromTag'];
    final toTag = body['toTag'];
    final sdp = body['sdp'];
    if (fromTag is! String || sdp is! String) {
      return _error(400, 'fromTag and sdp are required');
    }
    if (op == 'answer' && toTag is! String) {
      return _error(400, 'toTag is required');
    }
    final flags = (body['flags'] as Map?)?.cast<String, Object?>() ?? {};
    final unsupported = [
      if (flags['iceLite'] == true) 'iceLite',
      if (flags['rtcpMux'] == true) 'rtcpMux',
      if (flags['transportProtocol'] != null) 'transportProtocol',
    ];
    if (unsupported.isNotEmpty) {
      return _error(501, 'unsupported flags: ${unsupported.join(', ')}');
    }

    final _Call call;
    final _Party sender;
    final _Party peer;
    if (op == 'offer') {
      call = _calls.putIfAbsent(callId, () => _Call(_clock()));
      sender = call.party(fromTag);
      call.callerTag ??= fromTag;
      peer = call.otherThan(sender);
    } else {
      final existing = _calls[callId];
      final offerer = existing?.parties[fromTag];
      if (existing == null || offerer == null) {
        return _error(404, 'Unknown call');
      }
      call = existing;
      sender = call.answerer(toTag! as String, offerer);
      peer = offerer;
    }

    final media = parseSdpMedia(sdp);
    final protos = sdpProtos(sdp);
    for (var i = 0; i < media.length; i++) {
      if (media[i].port != 0 &&
          isDtlsProto(protos[i]) &&
          sdpAttribute(sdp, i, 'setup') == 'passive') {
        return _error(501, 'a=setup:passive: the engine is a DTLS server');
      }
      if (media[i].port != 0 && isRoqProto(protos[i])) {
        if (isSecureRoqProto(protos[i])) {
          return _error(501, '${protos[i]}: SRTP inside QUIC');
        }
        if (sdpAttribute(sdp, i, 'setup') == 'passive') {
          return _error(501, 'a=setup:passive: the engine is a QUIC server');
        }
        if (!sdpAttribute(sdp, i, 'fingerprint')
            .toString()
            .toLowerCase()
            .startsWith('sha-256 ')) {
          return _error(501, 'RoQ needs a SHA-256 a=fingerprint');
        }
      }
    }
    final ports = <(int, int)?>[];
    // Streams to rewrite for a browser peer, after rewriteSdp: index and
    // the WebRTC leg facing it.
    final toWebRtc = <(int, WebRtcLeg)>[];
    var fromWebRtc = false;
    // The same for RoQ parties.
    final toRoq = <int>[];
    var fromRoq = false;
    final security = <String Function(String)>[];
    final terminated = <int>{};
    if (op == 'offer') call.pendingSrtp.clear();
    for (var i = 0; i < media.length; i++) {
      final m = media[i];
      if (m.port == 0) {
        ports.add(null);
        continue;
      }
      final mine = await sender.leg(i, pool, _clock);
      final theirs = await peer.leg(i, pool, _clock);
      bridgeLegs(mine, theirs);

      // A browser sending: the engine terminates its DTLS and ICE.
      WebRtcLeg? webrtc;
      if (isDtlsProto(protos[i])) {
        fromWebRtc = true;
        webrtc = sender.webrtc[i] ??= WebRtcLeg(mine, dtlsIdentity);
        webrtc.remote(
          fingerprint: sdpAttribute(sdp, i, 'fingerprint'),
          iceUfrag: sdpAttribute(sdp, i, 'ice-ufrag'),
        );
        sender
          ..protos[i] = protos[i]
          ..mids[i] = sdpAttribute(sdp, i, 'mid') ?? '$i'
          ..bundle = sdpSessionHas(sdp, 'a=group:BUNDLE');
      } else {
        sender.webrtc.remove(i)?.close();
      }
      // A RoQ party sending: the engine is its QUIC server.
      RoqLeg? roq;
      if (isRoqProto(protos[i])) {
        fromRoq = true;
        roq = sender.roqFor(
          i,
          mine,
          roqIdentity,
          shared: sdpAttribute(sdp, i, 'connection') == 'existing',
        )..remote(fingerprint: sdpAttribute(sdp, i, 'fingerprint'));
        sender.protos[i] = protos[i];
      } else {
        sender.dropRoq(i);
      }
      // A browser receiving: offers by its policy, answers to its offer.
      final peerWebRtc = op == 'offer'
          ? srtpPolicy?.call(callId, caller: peer.tag == call.callerTag) ==
                  MediaSecurity.dtls ||
              (srtpPolicy?.call(callId, caller: peer.tag == call.callerTag) ==
                      null &&
                  peer.webrtc.containsKey(i))
          : peer.webrtc.containsKey(i);
      if (peerWebRtc) {
        toWebRtc.add((i, peer.webrtc[i] ??= WebRtcLeg(theirs, dtlsIdentity)));
      } else if (op == 'offer') {
        peer.webrtc.remove(i)?.close();
      }
      // A RoQ party receiving, likewise.
      final peerPolicy = op == 'offer'
          ? srtpPolicy?.call(callId, caller: peer.tag == call.callerTag)
          : null;
      final peerRoq = op == 'offer'
          ? peerPolicy == MediaSecurity.roq ||
              (peerPolicy == null && peer.roq.containsKey(i))
          : peer.roq.containsKey(i);
      if (peerRoq) {
        peer.roqFor(i, theirs, roqIdentity, shared: true);
        toRoq.add(i);
      } else if (op == 'offer') {
        peer.dropRoq(i);
      }

      final address = m.address;
      // ICE chose where a browser is; its SDP address (often 0.0.0.0 or
      // an mDNS name) means nothing then.
      // A RoQ party's media comes over its QUIC connection, wherever it is.
      if (webrtc?.selectedAddress == null && roq == null) {
        mine.setTarget(
          address == null ? null : MediaTarget(address, m.port, m.rtcpPort),
        );
      }
      ports.add(
        peerRoq
            // All of a RoQ party's streams: the one connection's port.
            ? (peer.roq[i]!.leg.rtpPort, peer.roq[i]!.leg.rtpPort)
            : (
                theirs.rtpPort,
                peerWebRtc ? theirs.rtpPort : theirs.rtcpPort,
              ),
      );
      if (srtpPolicy != null) {
        final rewrite = op == 'offer'
            ? _securityOffer(callId, call, sender, peer, sdp, i, mine, theirs)
            : _securityAnswer(call, sender, sdp, i, mine);
        if (rewrite != null) {
          security.add(rewrite);
          terminated.add(i);
        }
      }
    }
    sender
      ..held = media.any((m) => m.port != 0 && m.isHold)
      ..srtp = media.any((m) => m.hasCrypto);
    if (op == 'answer' && !call.answered) {
      call
        ..answered = true
        ..answeredAt = _clock();
    }

    var negotiated = sdp;
    if (fromWebRtc) {
      for (var i = 0; i < media.length; i++) {
        if (media[i].port != 0 && isDtlsProto(protos[i])) {
          negotiated = stripWebRtc(negotiated, i);
        }
      }
    }
    if (fromRoq) {
      for (var i = 0; i < media.length; i++) {
        if (media[i].port != 0 && isRoqProto(protos[i])) {
          negotiated = stripRoq(negotiated, i);
        }
      }
    }
    final audio = media.indexWhere((m) => m.kind == 'audio' && m.port != 0);
    if (audio >= 0) {
      negotiated = op == 'offer'
          ? _negotiateOffer(callId, call, sender, peer, negotiated, audio,
              secure: media[audio].hasCrypto && !terminated.contains(audio))
          : _negotiateAnswer(call, sender, peer, negotiated, audio);
    }
    for (final rewrite in security) {
      negotiated = rewrite(negotiated);
    }

    var out = rewriteSdp(
      negotiated,
      address: advertisedAddress,
      ports: ports,
      replaceOrigin: flags['replaceOrigin'] != false,
    );
    // Toward a browser: the engine's own WebRTC transport, one per stream.
    // Bundling several streams would have the browser send them all to
    // the first one's leg, so only a lone stream is answered bundled; a
    // browser offering BUNDLE (policy balanced) then keeps a transport
    // per stream.
    final bundled = [
      for (final (i, _) in toWebRtc)
        if (op == 'answer' && peer.bundle) peer.mids[i] ?? '$i',
    ];
    if (bundled.length > 1) bundled.clear();
    for (final (i, webrtc) in toWebRtc) {
      out = setSdpWebRtc(
        out,
        i,
        proto: op == 'offer'
            ? 'UDP/TLS/RTP/SAVPF'
            : peer.protos[i] ?? 'UDP/TLS/RTP/SAVPF',
        mid: op == 'offer'
            ? (sdpAttribute(out, i, 'mid') ?? '$i')
            : peer.mids[i] ?? '$i',
        lines: [
          'a=ice-ufrag:${webrtc.ice.ufrag}',
          'a=ice-pwd:${webrtc.ice.pwd}',
          'a=fingerprint:${dtlsIdentity.fingerprint}',
          'a=setup:${op == 'offer' ? 'actpass' : 'passive'}',
          'a=rtcp-mux',
          'a=candidate:1 1 UDP 2130706431 ${advertisedAddress.address} '
              '${webrtc.leg.rtpPort} typ host',
          'a=end-of-candidates',
        ],
        session: [
          'a=ice-lite',
          if (bundled.isNotEmpty) 'a=group:BUNDLE ${bundled.join(' ')}',
        ],
      );
    }
    // Toward a RoQ party: the engine's QUIC server on that leg's port.
    for (final i in toRoq) {
      out = setSdpRoq(
        out,
        i,
        proto:
            op == 'offer' ? 'QUIC/RTP/AVP' : peer.protos[i] ?? 'QUIC/RTP/AVP',
        lines: [
          'a=setup:passive',
          identical(peer.roq[i]!.leg, peer.legs[i])
              ? 'a=connection:new'
              : 'a=connection:existing',
          'a=fingerprint:${roqIdentity.fingerprint}',
          'a=rtcp-mux',
        ],
      );
    }
    if (audio >= 0) {
      // Each party sends telephone-events with the numbers of the SDP it
      // received, which are usually its own: watch for both.
      _watchDtmf(callId, call, sender, sdp, audio, own: true);
      _watchDtmf(callId, call, peer, out, audio, own: false);
    }
    return _json({'sdp': out});
  }

  /// Picks [party]'s RFC 4733 digits out of its audio leg [index], with
  /// the telephone-event payload types (and their clocks) [sdp] gives;
  /// [sdp] is the party's [own] or the one it was sent. Without
  /// telephone-event in both, the party's tones are listened for instead.
  void _watchDtmf(
    String callId,
    _Call call,
    _Party party,
    String sdp,
    int index, {
    required bool own,
  }) {
    final formats = sdpFormats(sdp, index);
    var events = false;
    for (final pt in formats.payloadTypes) {
      final map = formats.rtpmap[pt]?.toLowerCase();
      if (map != null && map.startsWith('telephone-event/')) {
        party.dtmfPayloadTypes[pt] = formats.clockRate(pt) ?? 8000;
        events = true;
      } else if (AudioCodec.fromFormat(pt, formats.rtpmap[pt]) case final c?) {
        party.audioCodecs[pt] = c;
      }
    }
    if (own) {
      party.sendsEvents = events;
    } else {
      party.getsEvents = events;
    }
    final leg = party.legs.elementAtOrNull(index);
    if (leg == null) return;
    void report(String digit, Duration duration, {bool inband = false}) {
      if (_dtmf.isClosed) return;
      _dtmf.add(MediaDtmf(
        callId: callId,
        caller: party.tag == call.callerTag,
        digit: digit,
        duration: duration,
        at: _clock(),
        inband: inband,
      ));
    }

    leg.onRtp ??= (packet) {
      if (packet.length < 16) return; // an RTP header and a payload at least
      final pt = packet[1] & 0x7F;
      final rate = party.dtmfPayloadTypes[pt];
      if (rate == null) {
        if (party.sendsEvents == false || party.getsEvents == false) {
          for (final d in party.listen(pt, packet)) {
            report(d.digit, d.duration, inband: true);
          }
        }
        return;
      }
      final Packet parsed;
      try {
        parsed = Packet.unmarshal(packet);
      } on Object {
        return;
      }
      final tone = party.dtmf.push(parsed);
      if (tone == null) return;
      report(
        tone.tone,
        Duration(microseconds: tone.duration * 1000000 ~/ rate),
      );
    };
  }

  /// SRTP termination for stream [i] of [sender]'s offer to [peer]: the
  /// rewrite of the offer when one side is secure and the other is not.
  /// [mine] faces [sender], [theirs] faces [peer].
  String Function(String)? _securityOffer(
    String callId,
    _Call call,
    _Party sender,
    _Party peer,
    String sdp,
    int i,
    RelayLeg mine,
    RelayLeg theirs,
  ) {
    final policy = srtpPolicy!;
    final offered = sdpCryptos(sdp, i);
    final senderSecure = offered.isNotEmpty;
    final peerSecure = switch (policy(
      callId,
      caller: peer.tag == call.callerTag,
    )) {
      MediaSecurity.srtp => true,
      // DTLS is the WebRTC leg's own business: plain for SDES purposes.
      MediaSecurity.rtp || MediaSecurity.dtls || MediaSecurity.roq => false,
      null => peer.secure(i) ?? senderSecure,
    };
    if (senderSecure && !peerSecure) {
      final (crypto, suite, key) = offered
          .map((c) => (
                c,
                SrtpSuite.fromSdpName(c.suite),
                c.hasMki ? null : SrtpKeyMaterial.fromInline(c.inlineKey),
              ))
          .firstWhere(
            (c) => c.$2 != null && c.$3 != null,
            orElse: () => (offered.first, null, null),
          );
      if (suite == null || key == null) return null;
      final keys = sender.keys(i);
      _secure(mine, keys, suite, key);
      sender.secureAt(i, true);
      _plain(theirs);
      peer.secureAt(i, false);
      call.pendingSrtp[i] = 'a=crypto:${crypto.tag} ${suite.sdpName} '
          'inline:${keys.local.inline}';
      return (s) => setSdpSecurity(s, i, secure: false);
    }
    if (!senderSecure && peerSecure) {
      const suite = SrtpSuite.aesCm128HmacSha1_80;
      final keys = peer.keys(i);
      _secure(theirs, keys, suite, null);
      peer.secureAt(i, true);
      _plain(mine);
      sender.secureAt(i, false);
      call.pendingSrtp[i] = null;
      return (s) => setSdpSecurity(
            s,
            i,
            secure: true,
            crypto: 'a=crypto:1 ${suite.sdpName} inline:${keys.local.inline}',
          );
    }
    _plain(mine);
    _plain(theirs);
    sender.secureAt(i, senderSecure);
    peer.secureAt(i, null);
    return null;
  }

  /// SRTP termination for stream [i] of [sender]'s answer, when the offer
  /// was converted. [mine] faces [sender].
  String Function(String)? _securityAnswer(
    _Call call,
    _Party sender,
    String sdp,
    int i,
    RelayLeg mine,
  ) {
    if (!call.pendingSrtp.containsKey(i)) {
      if (sender.secure(i) == null) {
        sender.secureAt(i, sdpCryptos(sdp, i).isNotEmpty);
      }
      return null;
    }
    // Kept until the next offer: an early answer (183) and the 200 are
    // converted alike.
    final toOfferer = call.pendingSrtp[i];
    if (toOfferer != null) {
      // The offerer is secure; the answerer plain.
      _plain(mine);
      sender.secureAt(i, false);
      return (s) => setSdpSecurity(s, i, secure: true, crypto: toOfferer);
    }
    // The answerer must be secure: take its key.
    for (final c in sdpCryptos(sdp, i)) {
      final suite = SrtpSuite.fromSdpName(c.suite);
      final key = c.hasMki ? null : SrtpKeyMaterial.fromInline(c.inlineKey);
      if (suite == null || key == null) continue;
      _secure(mine, sender.keys(i), suite, key);
      sender.secureAt(i, true);
      return (s) => setSdpSecurity(s, i, secure: false);
    }
    // It answered plain RTP after all.
    _plain(mine);
    sender.secureAt(i, false);
    return null;
  }

  /// Points [leg] at SRTP with [keys] toward its party, the party's own
  /// key [remote] (when known) for what it sends. Contexts are kept when
  /// keys don't change, so rollover and replay state survive re-INVITEs.
  static void _secure(
    RelayLeg leg,
    _Keys keys,
    SrtpSuite suite,
    SrtpKeyMaterial? remote,
  ) {
    if (leg.srtpOut == null || keys.outSuite != suite) {
      leg.srtpOut = SrtpContext(suite, keys.local);
      keys.outSuite = suite;
    }
    if (remote == null) return;
    if (leg.srtpIn == null || keys.remote != remote || keys.inSuite != suite) {
      leg.srtpIn = SrtpContext(suite, remote);
      keys
        ..remote = remote
        ..inSuite = suite;
    }
  }

  static void _plain(RelayLeg leg) {
    // A browser's keys come from its DTLS handshake.
    if (leg.onControl != null) return;
    leg
      ..srtpIn = null
      ..srtpOut = null;
  }

  /// The offer [sender] makes to [peer], limited to [peer]'s codecs.
  String _negotiateOffer(
    String callId,
    _Call call,
    _Party sender,
    _Party peer,
    String sdp,
    int audio, {
    required bool secure,
  }) {
    if (sender.codec != null) return _toEstablished(sdp, audio, peer);
    final policy = codecPolicy;
    if (policy == null) return sdp;
    final mine = policy(callId, caller: sender.tag == call.callerTag);
    final theirs = policy(callId, caller: peer.tag == call.callerTag);
    if (mine == null && theirs == null) return sdp;

    final formats = sdpFormats(sdp, audio);
    // The sender's codecs, each with the payload type its SDP gave it.
    final pts = <AudioCodec, int>{};
    for (final pt in formats.payloadTypes) {
      if (AudioCodec.fromFormat(pt, formats.rtpmap[pt]) case final c?) {
        if (mine == null || mine.contains(c)) pts.putIfAbsent(c, () => pt);
      }
    }
    final offered = pts.keys.toList();
    if (offered.isEmpty) return sdp;
    final toPeer = theirs == null
        ? offered
        : [
            ...theirs.where(offered.contains),
            if (!secure) ...theirs.where((c) => !offered.contains(c)),
          ];
    if (toPeer.isEmpty) return sdp;
    // DTMF toward the peer at the clock of the codec it's offered first
    // (a browser offers telephone-event at 48 kHz for Opus and 8 for G.711).
    final te = formats.telephoneEventAt(toPeer.first.clockRate);
    call.pendingOffer = (sender, offered, te, pts, formats);
    // Codecs the engine adds (to translate) get their default payload
    // type, or for a dynamic one a free one if what goes on uses it.
    final used = {
      for (final c in toPeer)
        if (pts[c] case final pt?) pt,
      if (te != null) te,
    };
    final added = <AudioCodec, int>{};
    for (final c in toPeer.where((c) => !pts.containsKey(c))) {
      var pt = c.payloadType;
      if (c.isDynamic && used.contains(pt)) {
        pt = [for (var p = 96; p < 128; p++) p].firstWhere(
          (p) => !used.contains(p),
          orElse: () => c.payloadType,
        );
      }
      used.add(pt);
      added[c] = pt;
    }
    return setSdpFormats(
      sdp,
      audio,
      payloadTypes: [
        for (final c in toPeer) pts[c] ?? added[c]!,
        if (te != null) te,
      ],
      add: [
        for (final MapEntry(key: c, value: pt) in added.entries) ...[
          'a=rtpmap:$pt ${c.rtpmap}',
          if (c.fmtp case final f?) 'a=fmtp:$pt $f',
        ],
      ],
    );
  }

  /// [sender]'s answer to [peer]'s offer: pass-through if they share a
  /// codec, else translated.
  String _negotiateAnswer(
    _Call call,
    _Party sender,
    _Party peer,
    String sdp,
    int audio,
  ) {
    if (sender.codec != null) return _toEstablished(sdp, audio, peer);
    final pending = call.pendingOffer;
    if (pending == null || pending.$1 != peer) return sdp;
    call.pendingOffer = null;
    final (_, offered, offeredTe, offeredPts, offeredFormats) = pending;
    final formats = sdpFormats(sdp, audio);
    AudioCodec? picked;
    int? pickedPt;
    for (final pt in formats.payloadTypes) {
      if (AudioCodec.fromFormat(pt, formats.rtpmap[pt]) case final c?) {
        picked = c;
        pickedPt = pt;
        break;
      }
    }
    if (picked == null) return sdp;
    final answeredTe = formats.telephoneEvent;
    final dtmf = offeredTe != null && answeredTe != null;
    sender
      ..codec = picked
      ..payloadType = pickedPt
      ..telephoneEvent = dtmf ? answeredTe : null
      ..telephoneEventRate = formats.clockRate(answeredTe) ?? 8000;
    if (offered.contains(picked)) {
      peer
        ..codec = picked
        ..payloadType = offeredPts[picked]
        ..telephoneEvent = dtmf ? offeredTe : null
        ..telephoneEventRate = offeredFormats.clockRate(offeredTe) ?? 8000;
      return sdp;
    }

    // Translated: the offerer keeps its first codec, and its DTMF at that
    // codec's clock.
    final mine = offered.first;
    final mineTe = offeredFormats.telephoneEventAt(mine.clockRate);
    peer
      ..codec = mine
      ..payloadType = offeredPts[mine]
      ..telephoneEvent = dtmf ? mineTe : null
      ..telephoneEventRate = offeredFormats.clockRate(mineTe) ?? 8000;
    final fromPeer = peer.legs[audio]!;
    final fromSender = sender.legs[audio]!;
    fromPeer.rtpTransform = RtpTranscoder(
      from: mine,
      to: picked,
      fromPayloadType: peer.payloadType,
      toPayloadType: sender.payloadType,
      fromTelephoneEvent: peer.telephoneEvent,
      toTelephoneEvent: sender.telephoneEvent,
      fromTelephoneEventRate: peer.telephoneEventRate,
      toTelephoneEventRate: sender.telephoneEventRate,
    ).translate;
    fromSender.rtpTransform = RtpTranscoder(
      from: picked,
      to: mine,
      fromPayloadType: sender.payloadType,
      toPayloadType: peer.payloadType,
      fromTelephoneEvent: sender.telephoneEvent,
      toTelephoneEvent: peer.telephoneEvent,
      fromTelephoneEventRate: sender.telephoneEventRate,
      toTelephoneEventRate: peer.telephoneEventRate,
    ).translate;
    call.transcoding = true;
    return _toEstablished(sdp, audio, peer);
  }

  /// Rewrites [sdp]'s audio formats to what [to] uses on its leg, once
  /// the call is translated (re-INVITEs, the translated answer).
  String _toEstablished(String sdp, int audio, _Party to) {
    final codec = to.codec;
    if (codec == null || !_callOf(to).transcoding) return sdp;
    final te = to.telephoneEvent;
    final pt = to.payloadType ?? codec.payloadType;
    final formats = sdpFormats(sdp, audio);
    final described = formats.rtpmap[pt] == codec.rtpmap;
    return setSdpFormats(
      sdp,
      audio,
      payloadTypes: [pt, if (te != null) te],
      add: [
        if (!described) ...[
          'a=rtpmap:$pt ${codec.rtpmap}',
          if (codec.fmtp case final f?) 'a=fmtp:$pt $f',
        ],
        if (te != null && !formats.payloadTypes.contains(te)) ...[
          'a=rtpmap:$te telephone-event/${to.telephoneEventRate}',
          'a=fmtp:$te 0-15',
        ],
      ],
    );
  }

  _Call _callOf(_Party party) =>
      _calls.values.firstWhere((c) => c.parties.containsValue(party));

  /// Reports answered, un-held calls without media for [mediaTimeout].
  /// Runs periodically; public for tests.
  void checkTimeouts() {
    final now = _clock();
    for (final MapEntry(key: id, value: call) in _calls.entries) {
      if (call.timedOut || !call.answered || call.held) continue;
      final since = call.lastPacketAt ?? call.answeredAt!;
      if (now.difference(since) >= mediaTimeout) {
        call.timedOut = true;
        if (!_timeouts.isClosed) _timeouts.add(id);
      }
    }
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _timer.cancel();
    for (final call in _calls.values) {
      await call.close();
    }
    _calls.clear();
    await _timeouts.close();
    await _dtmf.close();
  }

  static RtpengineResponse _json(Map<String, Object?> body, [int code = 200]) =>
      RtpengineResponse(
        statusCode: code,
        bodyBytes: Uint8List.fromList(utf8.encode(jsonEncode(body))),
      );

  static RtpengineResponse _error(int code, String message) =>
      _json({'error': message}, code);
}

final class _Call {
  _Call(this.createdAt);

  final DateTime createdAt;
  final Map<String, _Party> parties = {};

  /// The side an offer is heading to, before its answer names it.
  _Party? pending;

  /// Tag of the party whose offer created the call.
  String? callerTag;

  /// The initial offer while codecs are negotiated: who offered, the
  /// codecs it may use (its preference order), its telephone-event PT.
  (
    _Party,
    List<AudioCodec>,
    int?,
    Map<AudioCodec, int>,
    SdpFormats
  )? pendingOffer;

  /// Streams whose offer the engine converted, until the next offer: the
  /// `a=crypto` to answer a secure offerer with, `null` when the answerer
  /// is the secure side.
  final Map<int, String?> pendingSrtp = {};

  /// The parties use different codecs and the engine translates.
  bool transcoding = false;
  bool answered = false;
  DateTime? answeredAt;
  bool timedOut = false;

  _Party party(String tag) => parties.putIfAbsent(tag, () => _Party(tag));

  _Party otherThan(_Party sender) =>
      parties.values.where((p) => p != sender).firstOrNull ??
      (pending ??= _Party(null));

  /// The party answering [offerer]'s offer as [tag]: takes over the
  /// pending side the offer allocated.
  _Party answerer(String tag, _Party offerer) {
    final known = parties[tag];
    if (known != null) return known;
    final p = pending ?? _Party(null);
    pending = null;
    p.tag = tag;
    return parties[tag] = p;
  }

  bool get held => parties.values.any((p) => p.held);

  Iterable<RelayLeg> get _legs {
    final pending = this.pending;
    return [
      for (final p in [...parties.values, if (pending != null) pending])
        ...p.legs.whereType<RelayLeg>(),
    ];
  }

  int get legCount => _legs.length;

  DateTime? get lastPacketAt {
    DateTime? last;
    for (final leg in _legs) {
      final t = leg.counters.lastPacketAt;
      if (t != null && (last == null || t.isAfter(last))) last = t;
    }
    return last;
  }

  Map<String, Object?> toJson(String callId) => {
        'callId': callId,
        'createdAt': createdAt.toUtc().toIso8601String(),
        'legStats': {
          for (final p in parties.values) p.tag!: p.statsJson(),
        },
      };

  Future<void> close() async {
    for (final p in [...parties.values, if (pending != null) pending!]) {
      for (final w in p.webrtc.values) {
        w.close();
      }
      for (final r in p.roq.values) {
        r.close();
      }
    }
    for (final leg in _legs.toList()) {
      await leg.close();
    }
  }
}

final class _Party {
  _Party(this.tag);

  String? tag;

  /// One leg per `m=` index; `null` for streams with port 0.
  final List<RelayLeg?> legs = [];
  bool held = false;
  bool srtp = false;

  /// Per stream: the engine's WebRTC termination toward this party (a
  /// browser), and what its own SDP said: protocol, `a=mid`, BUNDLE.
  final Map<int, WebRtcLeg> webrtc = {};

  /// Per stream: the engine's RoQ termination toward this party (one
  /// connection for all its RoQ streams).
  final Map<int, RoqLeg> roq = {};
  RoqLeg? _roqOwner;

  /// Stream [index]'s RoQ termination: the party's connection when
  /// [shared] and it has one, else a new one on [leg].
  RoqLeg roqFor(
    int index,
    RelayLeg leg,
    RoqIdentity identity, {
    required bool shared,
  }) {
    final have = roq[index];
    if (have != null) return have;
    final owner = _roqOwner;
    if (shared && owner != null) {
      owner.addFlow(index, leg);
      return roq[index] = owner;
    }
    final r = RoqLeg(leg, identity, flowId: index);
    _roqOwner ??= r;
    return roq[index] = r;
  }

  /// Stream [index] is no longer RoQ.
  void dropRoq(int index) {
    final r = roq.remove(index);
    if (r == null) return;
    if (roq.values.any((o) => identical(o, r))) {
      r.removeFlow(index);
      return;
    }
    r.close();
    if (identical(_roqOwner, r)) _roqOwner = null;
  }

  final Map<int, String> protos = {};
  final Map<int, String> mids = {};
  bool bundle = false;

  /// The codec this party's leg uses, once negotiated through a
  /// [CodecPolicy], with the payload type its SDP gave it; its
  /// telephone-event payload type and clock.
  AudioCodec? codec;
  int? payloadType;
  int? telephoneEvent;
  int telephoneEventRate = 8000;

  /// Telephone-event payload types the party may send, with their clock
  /// rates, and the digits being reassembled from them.
  final Map<int, int> dtmfPayloadTypes = {};
  final DtmfDepacketizer dtmf = DtmfDepacketizer();

  /// Whether its own SDP, and the SDP it was sent, had telephone-event
  /// (null: not seen yet).
  bool? sendsEvents;
  bool? getsEvents;

  /// The audio codecs its SDP gave, by payload type: for listening to a
  /// party without telephone-event for tones ([listen]).
  final Map<int, AudioCodec> audioCodecs = {};
  final Map<int, Int16List Function(Uint8List)> _decoders = {};
  final Map<int, DtmfDetector> _detectors = {};

  /// Digits heard in RTP [packet] of payload type [pt] (audio in a codec
  /// the party's SDP gave; others are ignored).
  List<DetectedDtmf> listen(int pt, Uint8List packet) {
    final codec = audioCodecs[pt];
    if (codec == null || packet[0] >> 6 != 2) return const [];
    var start = 12 + 4 * (packet[0] & 0x0F);
    if (packet[0] & 0x10 != 0) {
      if (packet.length < start + 4) return const [];
      start += 4 + 4 * (packet[start + 2] << 8 | packet[start + 3]);
    }
    var end = packet.length;
    if (packet[0] & 0x20 != 0) end -= packet[end - 1];
    if (end <= start) return const [];
    // Opus is decoded at 8 kHz: DTMF is all below 2 kHz.
    final rate = codec == AudioCodec.opus ? 8000 : codec.sampleRate;
    try {
      final pcm = (_decoders[pt] ??= codec.newDecoder(rate: rate))(
        Uint8List.sublistView(packet, start, end),
      );
      return (_detectors[rate] ??= DtmfDetector(sampleRate: rate)).process(pcm);
    } on Object {
      return const []; // not decodable: not this codec after all
    }
  }

  /// Per stream: whether the party uses SRTP with the engine (`null`
  /// until known), and the engine's SDES keys toward it.
  final List<bool?> _secure = [];
  final Map<int, _Keys> _keys = {};

  bool? secure(int index) => index < _secure.length ? _secure[index] : null;

  void secureAt(int index, bool? secure) {
    while (_secure.length <= index) {
      _secure.add(null);
    }
    _secure[index] = secure;
  }

  _Keys keys(int index) =>
      _keys.putIfAbsent(index, () => _Keys(SrtpKeyMaterial.random()));

  Future<RelayLeg> leg(
    int index,
    RtpPortPool pool,
    DateTime Function() clock,
  ) async {
    while (legs.length <= index) {
      legs.add(null);
    }
    return legs[index] ??= await RelayLeg.open(pool, clock: clock);
  }

  Map<String, Object?> statsJson() {
    final live = legs.whereType<RelayLeg>().toList();
    int sum(int Function(LegCounters c) f) =>
        live.fold(0, (n, l) => n + f(l.counters));
    final first = live.firstOrNull?.target;
    DateTime? last;
    for (final l in live) {
      final t = l.counters.lastPacketAt;
      if (t != null && (last == null || t.isAfter(last))) last = t;
    }
    return {
      'packetsIn': sum((c) => c.packetsIn),
      'packetsOut': sum((c) => c.packetsOut),
      'packetsDropped': sum((c) => c.packetsDropped),
      'bytesIn': sum((c) => c.bytesIn),
      'bytesOut': sum((c) => c.bytesOut),
      if (first != null) 'peerAddress': first.address.address,
      if (first != null) 'peerRtpPort': first.rtpPort,
      if (first != null) 'peerRtcpPort': first.rtcpPort,
      if (last != null) 'lastPacketAt': last.toUtc().toIso8601String(),
      'srtp': srtp || webrtc.isNotEmpty,
      if (webrtc.values.firstOrNull case final w?) ...w.toJson(),
      if (roq.values.firstOrNull case final r?) ...r.toJson(),
      if (codec != null) 'codec': codec!.encodingName,
    };
  }
}

/// The engine's SDES key toward a party on one stream, and the party's.
final class _Keys {
  _Keys(this.local);

  final SrtpKeyMaterial local;
  SrtpSuite? outSuite;
  SrtpKeyMaterial? remote;
  SrtpSuite? inSuite;
}
