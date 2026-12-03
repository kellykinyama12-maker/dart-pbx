# Repositories

dart_pabx is built from these repositories. The packages refer to the
others by relative path (`../../../<repo>`), so clone them all into the
same parent folder.

| Repository | What it provides | Used by |
|---|---|---|
| [dart_pabx](https://github.com/kellykinyama12-maker/dart-pbx) | The PBX: call routing, features, media relay, server, deployment, docs | — |
| [dart_sip](https://github.com/KellyKinyama/dart_sip) | SIP stack: core, transport (UDP/TCP/TLS/WS/WSS), transactions, dialogs, registrar, B2BUA, auth, event packages | All call-control packages |
| [dart-webrtc](https://github.com/KellyKinyama/dart-webrtc) | Pure-Dart WebRTC: ICE, DTLS-SRTP, RTP/RTCP | `pabx_webrtc` (P3) |
| [media-codecs](https://github.com/KellyKinyama/media-codecs) | Audio codecs (G.711, G.722, Opus) | `pabx_media` (codec translation) |
| [dart-ffmpeg](https://github.com/kellykinyama12-maker/dart-ffmpeg) | FFmpeg bindings for media files | `pabx_apps` (prompts, recordings) |
| [flutter_sip_ua](https://github.com/KellyKinyama/flutter_sip_ua) | Flutter SIP softphone (SIP, RTP, SDES-SRTP); the reference client for interop tests | `interop/flutter_sip_ua` |

## Getting the code

```bash
mkdir dart-pbx-src && cd dart-pbx-src
git clone https://github.com/kellykinyama12-maker/dart-pbx.git dart_pabx
git clone https://github.com/KellyKinyama/dart_sip.git
git clone https://github.com/KellyKinyama/dart-webrtc.git
git clone https://github.com/KellyKinyama/media-codecs.git
git clone https://github.com/kellykinyama12-maker/dart-ffmpeg.git
git clone https://github.com/KellyKinyama/flutter_sip_ua.git
cd dart_pabx && dart pub get && dart run tool/ci.dart
```

dart_pabx must be cloned into a folder named `dart_pabx`; the others keep
their repository names. Changes made in the other repositories for
dart_pabx are listed in [UPSTREAM.md](UPSTREAM.md).
