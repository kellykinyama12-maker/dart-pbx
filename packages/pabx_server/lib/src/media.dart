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

/// The media engine for `media: inprocess`: relaying on [pbx]'s
/// `rtpPorts` at [pbx]'s bind address, on `pbx.mediaWorkers` worker
/// isolates ([MediaWorkerPool]; `auto` sizes it to [cores], default the
/// machine's), or on the main isolate when that is 0.
///
/// SDP tells phones to send media to [advertiseAddress], or to the bind
/// address when that is a concrete IP. Throws [FormatException] when
/// neither is a usable IP address, or when the port range is too small
/// for the workers. [codecsFor] gives each call party's allowed codec
/// names (`ExtensionActivity.codecsFor`); the engine translates between
/// them when needed. [srtpFor] gives each party's [SrtpPolicy]
/// (`ExtensionActivity.srtpFor`); the engine converts between RTP and
/// SRTP for `off` and `required` parties, and terminates WebRTC
/// (DTLS-SRTP) for `dtls` ones.
Future<MediaEngine> startMediaEngine(
  PabxConfig pbx, {
  String? advertiseAddress,
  List<String>? Function(String callId, {required bool caller})? codecsFor,
  SrtpPolicy? Function(String callId, {required bool caller})? srtpFor,
  void Function(String level, String message)? onLog,
  int? cores,
}) async {
  final address = _mediaAddress(pbx, advertiseAddress);
  final codecPolicy = _codecPolicy(codecsFor);
  final srtpPolicy = _srtpPolicy(srtpFor);
  final workers = mediaWorkersFor(pbx, cores: cores);
  if (workers == 0) {
    return InProcessMediaEngine(
      pool: RtpPortPool(
        bindAddress: InternetAddress(pbx.bindAddress),
        minPort: pbx.rtpPortMin,
        maxPort: pbx.rtpPortMax,
      ),
      advertisedAddress: address,
      mediaTimeout: pbx.mediaTimeout,
      codecPolicy: codecPolicy,
      srtpPolicy: srtpPolicy,
    );
  }
  try {
    splitPortRange(pbx.rtpPortMin, pbx.rtpPortMax, workers);
  } on ArgumentError catch (e) {
    throw FormatException('${e.message}; widen rtpPorts or set mediaWorkers');
  }
  return MediaWorkerPool.start(
    workers: workers,
    bindAddress: InternetAddress(pbx.bindAddress),
    advertisedAddress: address,
    minPort: pbx.rtpPortMin,
    maxPort: pbx.rtpPortMax,
    mediaTimeout: pbx.mediaTimeout,
    codecPolicy: codecPolicy,
    srtpPolicy: srtpPolicy,
    onLog: onLog,
  );
}

/// Media worker isolates for [pbx] on a machine with [cores] (default:
/// this one's) CPU cores: `mediaWorkers`, or [autoMediaWorkers] for
/// `auto`.
int mediaWorkersFor(PabxConfig pbx, {int? cores}) =>
    pbx.mediaWorkers ?? autoMediaWorkers(cores ?? Platform.numberOfProcessors);

/// The single-isolate engine (`mediaWorkers: 0`), for tests and tools.
InProcessMediaEngine inProcessMediaEngine(
  PabxConfig pbx, {
  String? advertiseAddress,
  List<String>? Function(String callId, {required bool caller})? codecsFor,
  SrtpPolicy? Function(String callId, {required bool caller})? srtpFor,
}) =>
    InProcessMediaEngine(
      pool: RtpPortPool(
        bindAddress: InternetAddress(pbx.bindAddress),
        minPort: pbx.rtpPortMin,
        maxPort: pbx.rtpPortMax,
      ),
      advertisedAddress: _mediaAddress(pbx, advertiseAddress),
      mediaTimeout: pbx.mediaTimeout,
      codecPolicy: _codecPolicy(codecsFor),
      srtpPolicy: _srtpPolicy(srtpFor),
    );

InternetAddress _mediaAddress(PabxConfig pbx, String? advertiseAddress) =>
    mediaAddressFor(pbx, advertiseAddress);

/// The address SDP sends phones' media to: [advertiseAddress], else the
/// bind address. Throws [FormatException] when neither is a usable IP.
InternetAddress mediaAddressFor(PabxConfig pbx, String? advertiseAddress) {
  final host = advertiseAddress ?? pbx.bindAddress;
  final address = InternetAddress.tryParse(host);
  if (address == null || address.rawAddress.every((b) => b == 0)) {
    throw FormatException(
      'media: inprocess needs advertiseAddress to be the IP address '
      'phones reach the PBX on',
      host,
    );
  }
  return address;
}

CodecPolicy? _codecPolicy(
  List<String>? Function(String callId, {required bool caller})? codecsFor,
) =>
    codecsFor == null
        ? null
        : (callId, {required caller}) => codecsFor(callId, caller: caller)
            ?.map(AudioCodec.byName)
            .whereType<AudioCodec>()
            .toList();

MediaSecurityPolicy? _srtpPolicy(
  SrtpPolicy? Function(String callId, {required bool caller})? srtpFor,
) =>
    srtpFor == null
        ? null
        : (callId, {required caller}) =>
            switch (srtpFor(callId, caller: caller)) {
              SrtpPolicy.required => MediaSecurity.srtp,
              SrtpPolicy.off => MediaSecurity.rtp,
              SrtpPolicy.dtls => MediaSecurity.dtls,
              SrtpPolicy.roq => MediaSecurity.roq,
              SrtpPolicy.optional || null => null,
            };
