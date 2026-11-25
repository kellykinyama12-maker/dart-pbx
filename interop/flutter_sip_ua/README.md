# flutter_sip_ua interop harness

Drives real [`flutter_sip_ua`](../../../flutter_sip_ua) `SipUserAgent`
instances against a real `pabx_server` process over loopback UDP. This is
the automated part of
[docs/interop/p1-softphones.md](../../docs/interop/p1-softphones.md).

```bash
cd interop/flutter_sip_ua
flutter test                       # or, from the workspace root:
dart run tool/ci.dart --interop
```

- **Separate package.** `flutter_sip_ua` depends on Flutter plugins
  (`record`, `flutter_pcm_sound`), so this package needs the Flutter SDK
  and is not a member of the pure-Dart pub workspace.
- `lib/pbx_process.dart` writes a temporary YAML config, runs
  `dart run pabx_server:pabx_server` from the workspace root on a free
  port, and collects the server's `event` log lines. Tests wait for
  events with `waitForEvent(text, since: mark())`.
- `lib/softphone.dart` wraps `SipUserAgent`: `start`, `registered()`,
  `call()`, `incoming()`, `expectState()`. The UA emits one mutable
  `SipCall` per call, so the wrapper polls state instead of matching
  stream events.
- **No media.** There is no microphone under `flutter test`. The test
  answers the `record` plugin's platform channel with "no permission",
  and the UA takes its "media: failed to start" path. Signalling,
  including hold re-INVITEs, is fully exercised.
- On failure, each phone's UA log (every SIP message sent and received)
  is printed with the test.
