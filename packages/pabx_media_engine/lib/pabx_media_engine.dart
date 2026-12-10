/// In-process media engine: an rtpengine-compatible [RtpengineTransport]
/// that relays RTP between call parties through `pabx_rtp` legs, so the
/// PBX anchors media without an external rtpengine (decision D-002).
library;

import 'package:sip_media/sip_media.dart' show RtpengineTransport;

export 'src/engine.dart';
export 'src/sdp.dart';
export 'src/worker_pool.dart';
