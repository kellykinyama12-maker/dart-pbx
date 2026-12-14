# Upstream change log

Changes made in sibling repositories for dart_pabx, newest first. Each
row links back to an upstream item (`U-NNN`) in
[ROADMAP.md §5](../ROADMAP.md#5-upstream-work-required). Commits are
made locally and pushed by the owner.

## media-codecs (branch `main`)

| Commit | Item | Change |
|---|---|---|
| `5706e8b` | U-015 | Opus in pure Dart: a bit-exact port of libopus 1.5.2 (fixed point) replaces the libopus FFI encoder and decoder, so there is no native Opus build for Linux server images (or any Dart native platform) to make. Decoder: SILK, CELT, hybrid, PLC, in-band FEC; passes all RFC 8251 conformance vectors. Encoder: packet-identical to libopus for the same input and settings (CBR/VBR, FEC, DTX, 2.5–120 ms frames); `OpusEncoder` gains `application`, `complexity`, `vbr`, `inbandFec`, `packetLossPercent`, `dtx`, `lookahead`, `finalRange`, `reset`. libopus is gone from the native shim (`mc_opus_*` and `mc_have_opus` removed; `haveOpus` is always true on native). The existing constructor and `encode()` are unchanged, so `pabx_media` needs no change (analyze and tests pass). Not yet benchmarked: CPU cost per transcoded call |

## dart_sip (branch `main`)

| Commit | Item | Change |
|---|---|---|
| `2ac3e07` | U-046 | `sip_transaction`: RFC 6026 Accepted state — after a 2xx the INVITE server transaction absorbs retransmitted INVITEs (re-sending the 2xx) until Timer L, instead of passing them to the TU as new calls (which re-ran digest auth with a used nonce and ended an answered call; found with an ARI park retrieve over the internet) |
| `9fdf54f` | U-045 | `sip_transport`: TCP/TLS connections no longer end the process when a peer resets them after a write (the error, reported only on `Socket.done`, was unhandled) or hangs up while being accepted (`remoteAddress` threw); found as hundreds of crashes a day on the reference server, triggered by a TLS trunk's connection |
| `5da2c2c` | U-044 | `sip_b2bua`: `redirect` and `park` — the PBX transfers or parks one party of an answered call itself (no REFER, no NOTIFYs), reusing the blind-transfer and park machinery; the peer's BYE goes out in the background |
| `007695a` | U-043 | `sip_b2bua`: `originate` — third-party call control (RFC 3725 flow I, click-to-dial): rings the first party without SDP, sends its offer from the 200 to the second party, answers in the first party's ACK; failures ACK with a port-0 answer and BYE |
| `c63d076` | U-042 | `sip_uas`: `TransactionalUasRunner` creates the server transaction before the handler runs, so a BYE (or other request) retransmitted while a B2BUA bridges it to the other leg is absorbed instead of getting 500 (found by the call-worker tests under UDP loss) |
| `9b6d53d` | U-041 | `sip_b2bua`: `branchFactory` and `callIdFactory` for every branch and Call-ID the B2BUA creates, so a dispatcher in front of several B2BUAs (dart_pabx call workers) routes responses and B-leg dialogs back by prefix |
| `5b24eb2` | U-040 | `sip_b2bua`: a picked-up call answers the caller with the pickup instead of the hunt's 487 (a race found by interop with media workers) |
| `fe79512` | U-039 | `sip_transport`: `bindGuardedHttpServer` / `GuardedServerSocket`; WS and WSS listeners drop sockets the client closed during accept instead of crashing the process on `HttpServer`'s uncaught `setOption` error (scanners on the public WSS port crashed the cloud PBX many times a day) |
| `e8e10a9` | U-038 | `sip_b2bua`: early media: B-leg 18x bodies relayed to the A-leg (rewritten as `bAnswerToA`), in order and before the 200; a 200 without SDP repeats the early answer |
| `9b932f0` | fix | `sip_b2bua`: answers out-of-dialog OPTIONS with 200, `Allow` and `Accept`, so SBCs and Teams keep the trunk up (found on the cloud deployment) |
| `a334c06` | fix | `sip_transaction`: `TransactionManager.timersFor(peer)`; transactions over TCP/TLS/WS/WSS are reliable, so responses (e.g. a 407 over TLS) are no longer retransmitted on a real WAN |
| `e93ae05` | U-037 | `sip_uac` / `sip_uas` runners: `contactFor(peer)`; `sip_b2bua`: `contactFor` for every leg and in-dialog request, `allowFor(peer)` in B-leg INVITEs, A-leg 2xx and OPTIONS replies, `defaultAllow` (Teams Direct Routing: FQDN Contact, no REFER) |
| `5e77fb7` | U-035 | `sip_event`: `DialogInfo` / `DialogInfoEntry` (RFC 4235 `dialog-info+xml`, parse and build, `summary`); the XML reader moved to an internal `xml_lite.dart` shared with PIDF |
| `5bd6958` | U-034 | `sip_b2bua`: `B2buaPickup` (answer a ringing call with another INVITE), `B2buaPark` / `B2buaRetrieve`, `ringBack`, `B2buaCallParked`, `pickupCallId` / `retrieveCallId`, `parkedCallIds`; `sdpAnswerFromOffer` |
| `e7ddf3b` | U-034 | `sip_b2bua`: `B2buaRoute.headers` for the B-leg INVITE (P-Asserted-Identity, Privacy) |
| `7740204` | U-032 | `sip_b2bua`: `onJoin` (`B2buaJoinRequest`) authorises attended transfers (a party's URI differs between its calls); transfer paths recheck the bridges after their callback |
| `e7d3dd7` | U-032 | `sip_b2bua`: REFER handled locally (`onRefer`): blind transfer and `Replaces` (attended), NOTIFY sipfrag progress, `B2buaCallTransferred`, `B2buaEndReason.transferred` |
| `170912f` | U-032 | `sip_b2bua`: refactor, a bridge's two ends are symmetric (either party can be replaced) |
| `fda38d9` | U-031 | `sip_b2bua`: hunt stages whose `when` doesn't match are skipped (busy and no-answer to different targets) |
| `b6dea91` | U-031 | `sip_b2bua`: `B2buaHunt` / `B2buaHuntStage` / `B2buaHuntOutcome`; routes and forks run as one-stage hunts; `B2buaCallAnswered.target` |
| `02ce1b0` | U-030 | `sip_b2bua`: `hangup(aCallId)` sends BYE on both legs of an answered call; `activeCallIds`; `B2buaEndReason.terminated` |
| `92bd3bd` | U-029 | `sip_b2bua`: re-INVITE/UPDATE 2xx bodies are rewritten with the phase of the leg that sent them; `sip_media` `BodyPhase` docs say phases name the sender |
| `552f20a` | U-027 | `sip_b2bua`: random 16-character branch for every in-dialog request (was the clock's leading digits); unused `clock:` parameter removed |
| `0f751a8` | U-021 | `sip_transport`: `MultiSipTransport` merges UDP/TCP/TLS/WS/WSS listeners, routes `send` by `destination.protocol`, and rewrites the top Via of outgoing requests to the listener used |
| `1c631df` | U-018 | `sip_registrar`: `Binding.source`, the flow a REGISTER arrived on (`Registrar.handle(source:)`, `RegistrarRunner`, persisted by `JsonFileLocationService`) |
| `fadaa23` | U-024 | `sip_transport`: UDP datagrams the socket can't take yet are queued and sent on the next write event (were silently dropped) |
| `b8aa076` | U-023 | `sip_uas`: CANCEL always takes the non-dialog path, so a tagged CANCEL still cancels its INVITE |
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

### Interop fixes found with flutter_sip_ua (U-023, U-024)

The [flutter_sip_ua harness](../interop/flutter_sip_ua/README.md) found
two server-side problems that the virtual-network scenarios could not
show:

- **Tagged CANCEL → 481 (U-023).** Both UAS runners sent any request with
  a To-tag to dialog lookup. A CANCEL carrying the 180's To-tag found no
  confirmed dialog, so the callee kept ringing until the ring timeout.
  RFC 3261 §9.2 matches CANCEL by transaction. Regression test in
  `sip_b2bua` (fails without the fix).
- **Lost UDP datagrams (U-024).** `RawDatagramSocket.send` is
  non-blocking and returns 0 when the socket can't take a datagram yet.
  On Windows, a probe sending 20 datagrams in a loop had up to 18
  return 0, and exactly those never arrived. The transport logged a
  "short write" and dropped them, so a UAS's 487 right after its 200 to
  CANCEL could vanish. Datagrams now wait in a FIFO and go out on the
  next write event. The new burst test lost 6 of 20 without the fix.

### Media engine fixes (U-029, U-030)

- **Re-INVITE answer phase (U-029).** The B2BUA rewrote the 2xx answer
  to A's hold re-INVITE with A's phase (`aReinviteToB`). `MediaAnchor`
  turns that phase into an offer from the A leg, so an engine would
  take B's address as A's target, and both parties' media would loop
  to B after the first hold. Found while designing the in-process
  engine (it relies on "the body's phase names its sender"). The
  regression test fails without the fix; a Windows real-audio probe
  through the engine now gets audio back in both directions after
  hold/resume.
- **`hangup` (U-030).** The B2BUA could only end unanswered calls
  (`cancelPending`). The media timeout needs to end answered ones.

### Call transfer (U-032)

- **REFER is terminated, not relayed.** With `onRefer` set, a REFER
  from either party of a bridge is a transfer of the other party. The
  202 goes out first; the target is then dialled with the transferee's
  last SDP, taken off hold. On answer, the transferee is re-INVITEd with
  the target's SDP and the new end replaces the transferor in the
  bridge. Progress goes back as NOTIFY (`Event: refer`,
  `message/sipfrag;version=2.0`); then the transferor gets a BYE.
- **Attended.** A Refer-To with `?Replaces=call-id;to-tag;from-tag`
  names another bridge (`to-tag` is the B2BUA's tag on that dialog). The
  B2BUA joins the two remaining parties with two re-INVITEs, keeps the
  first call's A-leg Call-ID, and ends the other call with
  `B2buaEndReason.transferred`.
- **Authorisation.** `onJoin` decides whether the REFER's sender may
  take over the dialog `Replaces` names. The first version required
  equal remote URIs, which no real phone passes: a callee addressed by
  number calls out under its user name.
- A transferor BYE during a transfer is answered locally and doesn't
  end the call; a transferee BYE cancels the transfer.

### Pickup, park and caller ID (U-034)

- **Pickup** needs the B2BUA to answer a ringing call with a different
  INVITE. Both INVITEs carry offers, so `sdpAnswerFromOffer` turns each
  into an answer for the other: codecs both offered, each side's own
  payload type numbers (each receives on its own numbers), the peer's
  profile, and the SDES key whose suite both offered under the peer's
  tag. A 2xx from a rung phone that races the pickup is ACKed and
  released.
- **Park** is a REFER decision (`B2buaPark`): the transferee waits alone
  after an `a=inactive` re-INVITE; `B2buaRetrieve` re-INVITEs it with a
  new INVITE's offer and answers that INVITE with the result.
  `ringBack` dials a route for a parked call and connects whoever
  answers, like a blind transfer.
- `B2buaRoute.headers` lets the PBX assert identities; nothing is copied
  from the A-leg.

### All transports (U-018, U-021) and unique branches (U-027)

- **`Binding.source` (U-018).** The registrar stores the flow each
  REGISTER came in on (protocol, address, port). The PBX sends INVITEs
  there, which reuses the phone's own TCP/TLS/WebSocket connection and
  works behind NAT. A WebSocket phone's Contact host is a made-up
  `.invalid` name, so the Contact alone can't reach it.
- **`MultiSipTransport` (U-021).** One `SipTransport` made of several
  listeners, so the registrar, demux and B2BUA stay transport-agnostic.
  `send` picks the listener by `destination.protocol`. Outgoing
  requests get their top Via rewritten to that listener's transport
  token and sent-by (`advertisedHost` replaces a wildcard bind address);
  responses keep the Via they were sent with. 8 tests.
- **Duplicate branches (U-027).** Found by the flutter_sip_ua transport
  matrix: the second answered call's BYE got 500. `_freshToken(7)` kept
  the first 7 characters of `"<epoch µs>-<counter>"`, i.e. only the
  clock's leading digits, so every in-dialog request the B2BUA sent in
  a ~16 minute window had the same branch. The regression test (two
  UPDATEs bridged in one dialog) fails without the fix.
## flutter_sip_ua (branch `master`)

The reference SIP client ([D-008](DECISIONS.md#d-008-flutter_sip_ua-is-the-reference-client)).

| Commit | Item | Change |
|---|---|---|
| `8de79ca` | fix | A retransmitted final response to an INVITE that was already replaced (e.g. a 407 seen twice over a WAN) is only ACKed, not answered with another INVITE |
| `eaa3e35` | U-036 | Busy lamp fields: `watch` / `unwatch` (SUBSCRIBE `Event: dialog`, digest, refresh), `blfStream` / `blfStatus` with `BlfState` from dialog-info NOTIFYs |
| `0b8d336` | U-033 | Call transfer: `transfer`, `attendedTransfer` (REFER, Replaces), `SipCall.transferStatus` from refer NOTIFYs; `MediaSession.retarget` when a re-INVITE moves the peer, ignoring the old source's in-flight packets; jitter buffer restarts on a new SSRC; SRTP rejects in the packet tap; call page transfer sheet |
| `7848dd2` | U-028 | SDES-SRTP for audio: `lib/sip/srtp/` (SRTP/SRTCP, `AES_CM_128_HMAC_SHA1_80/32`), `a=crypto` and `RTP/SAVP` in `sdp.dart`, `SipAccount.srtp` (`SrtpMode`), `SipCall.secure`, `MediaSession.srtp` |
| `b4f05ee` | U-026 | `UdpSendQueue` for RTP, RTCP, DTMF and video sockets: frames the socket can't take yet wait for the next write event (were lost, ~1 in 3 on Windows) |
| `c9277a9` | U-025 | `transport_udp_io`: queue SIP datagrams the socket can't take yet (same issue as U-024) |
| `1bcb9e2` | U-022 | `sip_user_agent`: CANCEL without the provisional's To-tag (RFC 3261 §9.1); `stop()` no longer crashes when the un-REGISTER's retransmitter fires after close |

### SDES-SRTP (U-028)

- **Crypto.** Pure Dart: AES block from pointycastle (now a direct
  dependency), HMAC-SHA1 from `crypto`. RFC 3711 key derivation (rate
  0), ROC tracking and estimation, 64-packet replay windows for SRTP and
  SRTCP, constant-time tag checks. SRTCP always uses the 80-bit tag.
  Tests use the RFC 3711 B.2/B.3 and libsrtp known answers; the `_32`,
  SRTCP and ROC vectors were cross-checked with an independent Python
  (`cryptography`) implementation.
- **Negotiation.** `SrtpMode.optional` offers `RTP/AVP` with one
  `a=crypto` per suite; `required` offers `RTP/SAVP`. The answer's tag
  picks the pair. Offers that can't be met get 488 before ringing; a
  `required` caller hangs up on an answer without SRTP.
- **Bug found while testing:** the auth (407) and 422 retries rebuilt
  the offer without the pending keys, so the retried INVITE said
  `RTP/SAVP` with no `a=crypto`. Retries now resend the same keys.
- **Re-INVITEs.** Hold/resume re-offers keep the negotiated key. A peer
  re-key replaces only the inbound context, so our keystream and SRTCP
  index never restart under the same key.
- Video stays plain RTP. MKIs, several keys per line, session
  parameters and the GCM suites are not supported (offers using only
  them are treated as having no usable key).


## dart-webrtc (branch `master`)

| Commit | Item | Change |
|---|---|---|
| `b658d27` | U-047 | RTP payload formats, ported from rtp-packet (Apache-2.0, credited in NOTICE) and exported from `package:pure_dart_webrtc/rtp_codecs.dart`: G.711 PCMU/PCMA and G.722 (`packetizeG711`/`packetizeG722`); RFC 4733 telephone-event (`DtmfPacketizer` with a fixed event timestamp, triple end packet, long tones in segments, sequence numbers shared with the audio stream; `DtmfDepacketizer` reports each tone once); RFC 2198 RED (`RedPacketizer`, `RedDepacketizer` recovering lost frames); RFC 3640 AAC-hbr; RFC 7798 H.265. For P4.5 (DTMF to the call controller) and P4.6 (RED). `DtmfDepacketizer` is used by `pabx_media_engine` (P4.5); RED not yet |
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
