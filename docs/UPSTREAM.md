# Upstream change log

Changes made in sibling repositories for dart_pabx, newest first. Each
row links back to an upstream item (`U-NNN`) in
[ROADMAP.md §5](../ROADMAP.md#5-upstream-work-required). Commits are
local and have not been pushed.

## dart_sip (branch `main`)

| Commit | Item | Change |
|---|---|---|
| `5a5ac23` | U-019 | `sip_b2bua`: `callEvents` stream: `B2buaCallAnswered`, `B2buaCallEnded(reason, statusCode)` |
| `47259bd` | U-016 | `sip_registrar`: the digest username must own the AOR (403 otherwise; `authorizeAor` overrides); `policy` admission hook with `RegistrationAttempt` / `RegistrationRejection` |
| `5b5c650` | — | `ROADMAP.md`: records the work below as phase P42 |
| `da2ab8e` | U-012 | `sip_b2bua`: A-leg and B-leg can share one transport |
| `ad4ef1e` | U-010, U-011, U-013 | `sip_b2bua`: `B2buaReject`, ring timeouts, `cancelPending`, parallel/sequential `B2buaFork` |
| `6a43893` | U-012, D-006 | `sip_transport`: `SipTransportDemux` (one socket, several lane views) |

### API summary

```dart
// Route callback result (sealed): one target, several, or a direct answer.
B2buaRoute(destination: ep, requestUri: uri, to: to,
    ringTimeout: const Duration(seconds: 20))
B2buaFork(targets: [...], mode: B2buaForkMode.parallel,
    ringTimeout: const Duration(seconds: 30))
B2buaReject(407, 'Proxy Authentication Required',
    extraHeaders: [MapEntry('Proxy-Authenticate', challenge)])

B2bua(..., ringTimeout: const Duration(seconds: 30), noAnswerStatus: 480)
b2bua.cancelPending(aCallId);  b2bua.pendingCallIds;

// One socket for both legs: pass the same transport twice.
B2bua(aTransport: udp, bTransport: udp, ...)

// Split one socket between components.
final demux = SipTransportDemux<String>(inner: udp, router: (m) => ...);
final registrarLane = demux.lane('registrar');
demux.start();
```

Behaviour notes:

- Parallel forks relay each provisional status code to the A-leg once.
  A late 2xx from a losing target is ACKed and then sent BYE.
- With no answer, the A-leg gets the first 6xx, otherwise the
  lowest-class failure. A target's own ring-timeout 487 never counts.
- A CANCEL that arrives while the route callback is still running gets
  487 instead of 481.
- Shared-transport mode sends a request to the B side when its dialog is
  in the B-leg dialog store, and remembers the branch so retransmissions
  follow. Everything else goes to the A side. Responses go to both.

Tests: 5 demux tests and 14 new B2BUA tests. All 33 `sip_b2bua` tests
(including UDP/TCP/TLS/WS/WSS loopback) and 36 `sip_transport` tests
pass.

### Registrar identity fix (U-016)

Before `47259bd`, a registrar with an authenticator accepted any valid
account for any AOR. Bob's credentials could register contacts for
`sip:alice@…` and take Alice's calls. RFC 3261 §10.3 step 5 requires the
registrar to check that the authenticated user may modify the AOR. The
default rule is now "digest username equals the `To` user part"
(`authorizeAor` replaces it). The new `policy` hook runs after that and
before any binding changes. `pabx_call` uses it for extension device
limits. Tests: 5 new (`registrar_policy_test.dart`); all 34 registrar
tests pass.

### Call lifecycle events (U-019)

`B2bua.callEvents` is a synchronous broadcast stream keyed by the A-leg
Call-ID. `B2buaCallAnswered` fires when a B-leg 2xx is bridged.
`B2buaCallEnded` fires with `callerHangup` / `calleeHangup` for answered
calls, or with `rejected` / `cancelled` / `noAnswer` plus the final
status for INVITEs that were never answered (route rejections
included). `pabx_server` turns these into `CallAnswered` / `CallEnded`
PBX events and tears down rtpengine media on `CallEnded`. Tests: 5 new;
all 38 `sip_b2bua` tests pass.

## dart-webrtc (branch `master`)

| Commit | Item | Change |
|---|---|---|
| `3e62cb5` | U-002 | DTLS: `dtls3` merged into `dtls/handshake/extensions/`; `dtls/cert/` and `dtls/client/` feature folders; dead copies removed |
| `2f142f0` | U-002 | RTP: four packet implementations reduced to `lib/src/rtp/packet.dart`; new `lib/rtp.dart` export |
| `10f9531` | U-001 | `lib/dart_webrtc.dart` exports the WebRTC API |

### How the live code was chosen

An import graph was built from the feature entry points (`lib/webrtc`,
`lib/signal`, top-level `lib/*.dart`, `bin/`, `test/`, `example/`). In
each duplicate family, the copy reachable from those entry points was
kept and moved to a feature-named place. Unreachable copies were removed
once confirmed to be older variants or comment-only files.

| Feature | Kept (new path) | Removed |
|---|---|---|
| RTP packet | `src/rtp/packet.dart` (was `src/srtp/rtp2.dart`) | `src/srtp/rtp.dart`, `src/rtp2/*`, `src/rtp/header.dart`, `src/rtp/rtp_packet.dart`, `src/rtp/extension/*` (field-only stubs), `types/types.dart`, `src/srtp/crypto_gcm2.dart` |
| DTLS extensions | `src/dtls/handshake/extensions/{extension,simple_extensions,extensions}.dart` | `src/dtls3/`, old per-extension classes, empty `handshake/extension.dart` |
| Certificates | `src/dtls/cert/ecdsa_cert.dart` (was `dtls/tests/verify_ecdsa_256_cert1.dart`) | `dtls/tests/verify_ecdsa_256_cert.dart` |
| DTLS client | `src/dtls/client/dtls_client.dart` (was `dtls/examples/client/`) | — |
| Misc | — | `dtls/cert_utils2.dart`, `dtls/handshake/server_key_exchange2.dart` (both fully commented out) |

Verification: the analyzer error set is identical before and after,
ignoring line numbers (the 1,063 unique pre-existing errors come from
Flutter examples whose dependencies are not installed). The package
tests (42) and `example/sfu` tests (56) pass.
`sfu_two_participants_test.dart` is intermittently flaky under the full
`example/sfu` suite, on the original commit as well.

### Still unused in dart-webrtc (not touched)

Found by the same graph and left for a later cleanup, because each
needs a decision rather than a mechanical move:

- `src/rtcp/*`: a complete RTCP packet set (SR/RR/SDES/BYE/NACK/TWCC)
  that nothing imports. `pabx_rtp` may adopt it in P2.
- `src/sdp/*` (an `sdp_transform` port), `src/ice/ice2.dart`, and
  `src/agent/*`.
- `src/srtp/{srtp.dart, srtp_session.dart, example.dart, tests/gcm_test.dart}`.
- README commands for `stun3/` and `sdp8/` point at folders that no
  longer exist.
