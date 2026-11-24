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
