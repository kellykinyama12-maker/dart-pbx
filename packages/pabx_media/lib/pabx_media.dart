/// Media processing for dart_pabx. So far: the codecs the PBX can
/// translate (G.711 µ-law/A-law, G.722, Opus), an 8/16 kHz resampler, and
/// an RTP translator that converts one stream between them.
library;

export 'src/codec.dart';
export 'src/resample.dart';
export 'src/transcoder.dart';
