import 'dart:io';

import 'package:pabx_core/pabx_core.dart';
import 'package:pabx_media/pabx_media.dart';
import 'package:pabx_media_engine/pabx_media_engine.dart';
import 'package:pabx_rtp/pabx_rtp.dart';
import 'package:sip_b2bua/sip_b2bua.dart';
import 'package:sip_media/sip_media.dart';

/// Flags for anchoring plain SIP phones: keep their RTP profile, but
/// rewrite the SDP origin and connection to the engine's address.
const sipPhoneFlags = OfferAnswerFlags(
  replaceOrigin: true,
  replaceSessionConnection: true,
);

/// Adapts [MediaAnchor] to the B2BUA's body rewriter.
///
/// The B2BUA identifies calls by A-leg Call-ID only, so the two sides of
/// each call get fixed rtpengine tags: `a-leg` for the caller and `b-leg`
/// for the callee. Tear the call down with `anchor.tearDown(callId)` when
/// it ends.
B2buaBodyRewriter anchorBodyRewriter(MediaAnchor anchor) {
  final rewrite = anchor.asBodyRewriter(
    fromTagFor: (_, __) => 'a-leg',
    toTagFor: (_, __) => 'b-leg',
  );
  return (body, contentType, callId, phase) => rewrite(
        body,
        contentType,
        callId,
        BodyPhase.values.byName(phase.name),
      );
}

/// The in-process engine for `media: inprocess`, relaying on [pbx]'s
/// `rtpPorts` at [pbx]'s bind address.
///
/// SDP tells phones to send media to [advertiseAddress], or to the bind
/// address when that is a concrete IP. Throws [FormatException] when
/// neither is a usable IP address. [codecsFor] gives each call party's
/// allowed codec names (`ExtensionActivity.codecsFor`); the engine
/// translates between them when needed. [srtpFor] gives each party's
/// [SrtpPolicy] (`ExtensionActivity.srtpFor`); the engine converts
/// between RTP and SRTP for `off` and `required` parties.
InProcessMediaEngine inProcessMediaEngine(
  PabxConfig pbx, {
  String? advertiseAddress,
  List<String>? Function(String callId, {required bool caller})? codecsFor,
  SrtpPolicy? Function(String callId, {required bool caller})? srtpFor,
}) {
  final host = advertiseAddress ?? pbx.bindAddress;
  final address = InternetAddress.tryParse(host);
  if (address == null || address.rawAddress.every((b) => b == 0)) {
    throw FormatException(
      'media: inprocess needs advertiseAddress to be the IP address '
      'phones reach the PBX on',
      host,
    );
  }
  return InProcessMediaEngine(
    pool: RtpPortPool(
      bindAddress: InternetAddress(pbx.bindAddress),
      minPort: pbx.rtpPortMin,
      maxPort: pbx.rtpPortMax,
    ),
    advertisedAddress: address,
    mediaTimeout: pbx.mediaTimeout,
    codecPolicy: codecsFor == null
        ? null
        : (callId, {required caller}) => codecsFor(callId, caller: caller)
            ?.map(AudioCodec.byName)
            .whereType<AudioCodec>()
            .toList(),
    srtpPolicy: srtpFor == null
        ? null
        : (callId, {required caller}) =>
            switch (srtpFor(callId, caller: caller)) {
              SrtpPolicy.required => MediaSecurity.srtp,
              SrtpPolicy.off => MediaSecurity.rtp,
              SrtpPolicy.optional || null => null,
            },
  );
}
