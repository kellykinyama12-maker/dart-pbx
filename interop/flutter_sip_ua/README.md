# flutter_sip_ua interop harness

Drives real [`flutter_sip_ua`](../../../flutter_sip_ua) `SipUserAgent`
instances against a real `pabx_server` process over loopback, on every
SIP transport (UDP, TCP, TLS, WS, WSS). This is
the automated part of
[docs/interop/p1-softphones.md](../../docs/interop/p1-softphones.md).

```bash
cd interop/flutter_sip_ua
flutter test                       # or, from the workspace root:
dart run tool/ci.dart --interop

# Real audio (microphone + speaker) on Windows; transports are optional.
flutter test integration_test/audio_call_test.dart -d windows \
  --dart-define=TALK_SECONDS=20 \
  --dart-define=ALICE_TRANSPORT=tls --dart-define=BOB_TRANSPORT=wss \
  --dart-define=SRTP=required

# Codec translation: alice on PCMU, bob on PCMA, the PBX translates.
flutter test integration_test/audio_call_test.dart -d windows \
  --dart-define=MEDIA=inprocess \
  --dart-define=ALICE_CODECS=pcmu --dart-define=BOB_CODECS=pcma

# Media through the PBX's own relay; HOLD=true also checks hold/resume.
flutter test integration_test/audio_call_test.dart -d windows \
  --dart-define=MEDIA=inprocess --dart-define=HOLD=true

# Transfers: bob takes alice's call and sends her to carol (102), then
# audio must flow between alice and carol. TRANSFER=blind or attended;
# park (bob parks alice in 701, carol retrieves) or pickup (alice rings
# bob, carol dials *8).
flutter test integration_test/audio_call_test.dart -d windows \
  --dart-define=TRANSFER=attended --dart-define=MEDIA=inprocess

# Every suite with the PBX relaying media (PowerShell: $env:PBX_MEDIA=...)
PBX_MEDIA=inprocess flutter test

# In-process media on the main isolate instead of worker isolates
PBX_MEDIA=inprocess PBX_MEDIA_WORKERS=0 flutter test

# Debug a failure: the PBX logs every SIP message (printed with failing tests)
PBX_SIP_LOG=1 flutter test test/pickup_park_interop_test.dart
```

- **Test isolation.** Each suite shares one PBX process across its
  tests, so every `tearDown` calls `pbx.expectNoOpenCalls(since: ...)`
  before stopping the phones: a test fails if a call it started has not
  ended in the PBX within 10 s. A call left ringing would otherwise be
  picked up by the next test's `*8`, and stopping a phone doesn't hang
  up its calls. End every call a test starts.

- **Separate package.** `flutter_sip_ua` depends on Flutter plugins
  (`record`, `flutter_pcm_sound`), so this package needs the Flutter SDK
  and is not a member of the pure-Dart pub workspace.
- `lib/pbx_process.dart` writes a temporary YAML config, runs
  `dart run pabx_server:pabx_server` from the workspace root with a free
  port per requested transport (`transports: {'udp', 'tls', ...}`; TLS
  and WSS use pabx_server's self-signed test certificate), and collects the server's `event` log lines. Tests wait for
  events with `waitForEvent(text, since: mark())`.
- `lib/softphone.dart` wraps `SipUserAgent`: `start`, `registered()`,
  `call()`, `incoming()`, `expectState()`. The UA emits one mutable
  `SipCall` per call, so the wrapper polls state instead of matching
  stream events.
- `test/softphone_interop_test.dart` covers the P1 signalling checks over
  UDP; `test/transport_matrix_test.dart` has phones on every transport
  call each other, so every call crosses two transports.
  `test/srtp_interop_test.dart` checks SDES-SRTP negotiation between
  phones in each `SrtpMode`, 488s from phones and from the PBX's
  per-extension `srtp` policy, and hold/resume on an SRTP call.
  `forwarding_interop_test.dart`, `ring_group_interop_test.dart` and
  `transfer_interop_test.dart`, `pickup_park_interop_test.dart` (also
  caller ID) and `blf_interop_test.dart` cover the P5 call features;
  `cdr_interop_test.dart` reads the CSV call records the PBX writes
  (`PbxProcess.dir` holds the config and relative paths).
- **No media under `flutter test`.** There is no microphone there. The
  tests answer the `record` plugin's platform channel with "no
  permission", and the UA takes its "media: failed to start" path.
- **Media under `-d windows`.** `integration_test/audio_call_test.dart`
  runs as a Windows app with the real plugins. `ProbeSink` counts decoded
  frames and levels, and the RTP tap logs packet flow and RTCP sender
  reports. Both sides must get at least 75 % of the expected frames.
- WSS phones verify certificates against
  `SecurityContext.defaultContext`, so the tests trust the fixture
  certificate there. `HttpOverrides` can't help: `flutter test` creates
  dart:io's shared WebSocket `HttpClient` before `main`.
- On failure, each phone's UA log (every SIP message sent and received)
  is printed with the test.
