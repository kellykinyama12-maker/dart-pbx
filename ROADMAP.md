# dart_pabx roadmap

A PABX written entirely in Dart. SIP signalling comes from
[`dart_sip`](../dart_sip/), WebRTC transport from
[`dart-webrtc`](../dart-webrtc/), codecs from
[`media-codecs`](../media-codecs/), and file/container work from
[`dart-ffmpeg`](../dart-ffmpeg/). This workspace contains the PBX-specific
packages that glue those together and add call control, media processing
and applications.

Proposals beyond this roadmap (Asterisk comparison, concurrency, a REST
interface, SIP over QUIC) are in [docs/plans/](docs/plans/README.md).

Status legend: ⬜ not started · 🟨 in progress · ✅ done

---

## 1. Goals

1. **One process, pure Dart.** SIP, RTP, SRTP, DTLS and media processing run
   in Dart. External services such as rtpengine and coturn are optional.
2. **SIP phones and browsers are both first-class.** Desk phones and
   softphones use UDP/TCP/TLS with RTP or SDES-SRTP. Browsers use SIP over
   WSS with DTLS-SRTP and ICE.
3. **Small, testable packages.** Every package has deterministic unit tests.
   Cross-package behaviour is covered by `pabx_testkit` scenarios that
   require no real network.
4. **Incremental value.** Every phase ends with a deployable PBX that does
   more than the previous one.

### Non-goals for v1

- Video conferencing. The ion-style SFU in `dart-webrtc` can be integrated
  after v1.
- Fax (T.38), SS7/ISDN, and hardware TDM cards.
- A replacement for carrier-grade SBC clusters. Single-node first, HA in P8.

---

## 2. Architecture

```
          SIP phones / trunks                 Browsers (SIP.js / JsSIP)
       UDP · TCP · TLS  │  RTP / SDES-SRTP        WSS │  DTLS-SRTP + ICE
                        ▼                             ▼
 ┌────────────────────────────── pabx_server ─────────────────────────────────┐
 │  dart_sip: transport · transaction · registrar · auth · guard · obs        │
 │        │                                                                   │
 │        ▼                                                                   │
 │  pabx_call ◄── pabx_dialplan ◄── pabx_core / pabx_store                    │
 │   (per-call controller on sip_b2bua)        ▲                              │
 │        │ SDP via sip_media.MediaAnchor      │                              │
 │        ▼                                    │                              │
 │  pabx_media_engine  (implements RtpengineTransport in-process)             │
 │     ├── pabx_rtp     plain RTP/RTCP, SDES-SRTP legs                        │
 │     ├── pabx_webrtc  ICE-lite + DTLS-SRTP legs (dart-webrtc)               │
 │     └── pabx_media   jitter buffer · PLC · transcode · DTMF · mixer ·      │
 │                      player · recorder (media-codecs)                      │
 │                                                                            │
 │  pabx_apps (IVR · voicemail · MoH · conference · queues · park)            │
 │  pabx_presence (BLF / MWI)   pabx_cdr   pabx_admin (REST + WS)             │
 └────────────────────────────────────────────────────────────────────────────┘
```

**Key design decision:** `dart_sip`'s `sip_media` already rewrites SDP
through the `RtpengineTransport` interface
(`dart_sip/packages/sip_media/lib/src/client.dart`).
`pabx_media_engine` implements that same interface in-process, so
`MediaAnchor` and the B2BUA stay unchanged. External rtpengine
(`HttpRtpengineTransport`) remains a supported drop-in alternative.

---

## 3. Packages

| Package | Responsibility | Depends on |
|---|---|---|
| `pabx_core` | Domain model (tenant, extension, device, trunk, DID, ring group, queue), typed IDs, config schema, internal event bus | — |
| `pabx_store` | Repository interfaces, in-memory store, SQL store (SQLite → Postgres), migrations | `pabx_core` |
| `pabx_dialplan` | Contexts, pattern matching (`_NXXNXXXXXX`-style and regex), time conditions, routing decisions as pure data | `pabx_core` |
| `pabx_rtp` | RTP/RTCP sockets, port pool, symmetric RTP/latching, SDES-SRTP keying, RTCP stats | `pure_dart_webrtc` |
| `pabx_webrtc` | WebRTC legs: ICE-lite, DTLS-SRTP, RTCP feedback, SDP munging for browsers | `pure_dart_webrtc`, `pabx_rtp` |
| `pabx_media` | Media graph: playout jitter buffer, PLC, transcoding, RFC 4733 DTMF, tone generation, mixer, player, recorder, VAD | `media_codecs`, `pabx_rtp` |
| `pabx_media_engine` | `RtpengineTransport` implementation: offer/answer/delete/query, leg lifecycle, bridging, media-plane commands (play, record, DTMF) | `sip_media`, `pabx_rtp`, `pabx_webrtc`, `pabx_media` |
| `pabx_call` | Call controller and state machine over `sip_b2bua`: bridging, hold, transfer, forwarding, pickup, park, caller ID policy | `pabx_core`, `pabx_dialplan`, `sip_*` |
| `pabx_presence` | Dialog-info (BLF), PIDF presence, message-summary (MWI) state over `sip_event` | `pabx_core`, `sip_event` |
| `pabx_apps` | Asterisk-style applications (Dial, Playback, Read, Queue, ConfBridge, VoiceMail, IVR, ...) written only against the ARI ([plan](docs/plans/ARI.md)) | `pabx_ari_client` |
| `pabx_ari` | ARI server: REST, the event stream, API keys and roles, later the Stasis controller for apps | `pabx_core`, `pabx_call`, `pabx_cdr`, `sip_transport` |
| `pabx_ari_client` | Pure-Dart ARI client: REST, reconnecting events with replay, `ari_events` CLI, later `AriApp` | — |
| `pabx_cdr` | Call detail records, CSV/JSON/webhook export | `pabx_core` |
| `pabx_admin` | Live SIP trace over WebSocket (`sip_trace` CLI); the REST API moved to `pabx_ari` | `pabx_core`, `pabx_store` |
| `pabx_server` | Config loading, process wiring, `bin/pabx_server.dart`, Docker image | all |
| `pabx_testkit` | Virtual SIP phones, RTP generators, tone/DTMF detectors, VP8 test video (pure-Dart encoder and decoder, frames that carry their number), scenario DSL on `sip_testnet` | `sip_testnet`, `pabx_rtp`, `media_codecs`, `dart-webrtc` |

Dependency rule: media packages (`pabx_rtp`, `pabx_webrtc`, `pabx_media`)
never import signalling or domain packages. This keeps them reusable and
lets them move into worker isolates later (P8).

---

## 4. Phases

Each phase lists **deliverables** and **exit criteria**. A phase is done
only when its exit criteria pass in CI.

### P0 — Workspace foundations ✅

Details: [docs/phases/P0.md](docs/phases/P0.md).

- ✅ Pub workspace with path dependencies on `dart_sip`, `dart-webrtc`,
  `media-codecs` and `dart-ffmpeg`.
- ✅ CI (`dart run tool/ci.dart`): `dart format`, `dart analyze
  --fatal-infos`, `dart test` with the same tag taxonomy as `dart_sip`.
- ✅ `pabx_testkit` v0: `Testbed` plus a `VirtualPhone` that registers
  (with digest) on `sip_testnet.VirtualNetwork`. Call support moves to
  P1.8.
- ✅ `dart-webrtc` library entry point now exports the WebRTC API.
- ✅ Duplicate `dart-webrtc` modules consolidated (`rtp`/`rtp2` → `src/rtp/`, `dtls3` → `src/dtls/`).

**Exit:** `dart pub get && dart analyze && dart test` is green from the
workspace root. A testkit UA registers against a `sip_registrar` in a
unit test.

### P1 — Basic calling MVP (external media) 🟨

Detailed plan: [docs/phases/P1.md](docs/phases/P1.md). Code complete;
interop checks 1–11 are automated with real flutter_sip_ua phones over
every transport. Open: trunk registration and carrier digest (U-020),
and checks 12–15 against a real carrier.

- `pabx_core`: extensions, devices, SIP credentials, trunks, DIDs.
- `pabx_store`: in-memory repositories plus a JSON-file snapshot.
- `pabx_dialplan` v1: internal extensions, outbound prefix routing to
  trunks, inbound DID → extension, emergency-number pinning.
- `pabx_call` v1: INVITE → dialplan → B2BUA bridge, CANCEL/BYE,
  early media, failure mapping (busy, no answer, unavailable).
- Registrar wired to `pabx_store` credentials (digest via `sip_auth`).
- Media through external rtpengine using the existing
  `HttpRtpengineTransport`.
- `pabx_server` v1 with YAML config.

**Exit:** two softphones (e.g. Linphone, MicroSIP) register and call each
other with audio. Outbound and inbound calls work through one SIP trunk.
Testkit scenario covers busy, no answer and cancel.

### P2 — In-process media engine (plain RTP) 🟨

Log: [docs/phases/P2.md](docs/phases/P2.md). Design: [D-011](docs/DECISIONS.md#d-011-in-process-media-relay).

- ✅ `pabx_rtp`: UDP port pool, relay legs, symmetric RTP latching.
- ✅ `pabx_media_engine`: `offer` / `answer` / `delete` / `query` /
  `stats` / block over `RtpengineTransport`; same-codec opaque relay
  (end-to-end SRTP passes); media timeout detection and hang-up.
- ✅ Engine selection in config: `media: direct | rtpengine | inprocess`.
- 🟨 A party's media source changing (transfer, pickup, park): legs
  re-latch and drop the old source's stragglers, and phones restart
  their jitter buffer on a new SSRC (P5.5), so no rewriting is needed
  while media is relayed. RTCP SR/RR generation is still needed once
  the PBX terminates media (P4); the relay passes RTCP end to end.
- ⬜ Latency target: relay workers on several isolates, or batched
  `recvmmsg`/`sendmmsg` through FFI.

**Exit:** all P1 scenarios pass with rtpengine removed — ✅ all 24
flutter_sip_ua interop tests and the real-audio probes (UDP, TLS↔WSS
with SRTP, hold/resume) pass with `media: inprocess`. 200 concurrent
relayed G.711 calls on one core with <1 ms added latency (perf tag) —
🟨 200 calls with 0 loss; the Linux AOT build adds ~1.2–1.4 ms median,
exactly what a bare `dart:io` relay adds, so this needs the latency item
above.

### P3 — WebRTC endpoints ⬜

- SIP over WSS through `sip_transport` (`WssSipTransport`).
- `pabx_webrtc`: wrap `RTCPeerConnection` as a media leg; ICE-lite with
  the PBX's public IP; DTLS server role (`a=setup:passive` in answers,
  `actpass` in offers); `rtcp-mux`; Opus and PCMU/PCMA.
- Bridging WebRTC ↔ RTP legs in `pabx_media_engine` (no transcode
  when codecs match).
- TURN: built in (`turn:`, below), relaying only to the media ports.
- Upstream `dart-webrtc`: forward remote trickle candidates to the agent;
  add DTLS client role.
- **Media done (Dec 2026):** with `media: inprocess` the engine
  terminates browsers itself (`srtp: dtls` extensions, or any
  `UDP/TLS/RTP/SAVPF` offer): `pabx_webrtc`'s `WebRtcLeg` on a
  `RelayLeg` is the browser's ICE-lite agent and DTLS server (dart-webrtc's
  `media_termination`, shared with rtpengine_dart), checks its certificate
  against its SDP fingerprint, and keys the leg's own SRTP
  (`SRTP_AES128_CM_HMAC_SHA1_80`); rtcp-mux; the other party sees plain RTP
  or SDES. Handshake ~12 ms CPU on the 1-vCPU server. When the browser's
  SDP has ICE credentials, DTLS is taken only from an address that passed
  a check; media to it stops when the selected pair goes 30 s without a
  valid check (RFC 7675 consent, the ICE-lite side's part) and resumes
  with the next one. A browser's ICE restart (a new `a=ice-ufrag`) gets new
  PBX credentials (RFC 8445 §9). Trickle ICE needs nothing more from an
  ICE-lite PBX: it checks no candidates, and its answers end with
  `a=end-of-candidates`. TURN: a `turn:` section runs a relay in the PBX
  (dart-webrtc's `TurnServer`; UDP, TCP and TLS; TURN REST credentials)
  that reaches only the media ports. A real browser is tested:
  `browser_call_test` drives headless Chrome or Edge over the DevTools
  protocol, its own ICE, DTLS-SRTP and RTP against the engine, a G.711
  phone on the other side, a tone heard both ways, both call directions
  (tag `browser`; skipped where no Chromium is installed). **Video**
  (Dec 2026): a browser with a camera calls a video phone, VP8 both
  ways; the phone (`pabx_testkit` `VideoSender` / `VideoReceiver`, the
  pure-Dart VP8 of `media-codecs`) decodes the browser's frames and the
  browser decodes the phone's, each reading the frame numbers drawn in
  the picture: all arrive, in order. It found that answering a browser's
  audio+video offer with `a=group:BUNDLE` sent its video to the audio
  leg: the engine terminates a transport per stream, so several streams
  are now answered unbundled (a browser's default `balanced` policy
  allows it).
  **flutter_sip_ua's web build** (Dec 2026): its `SipUserAgent` in the
  page over WS, media in the browser's `RTCPeerConnection`
  (`WebRtcMedia`). `interop/flutter_sip_ua/test/web_interop_test.dart`
  compiles it to JavaScript and runs it in headless Chrome/Edge tabs
  against the real server: browser to browser (Opus relayed, audio both
  ways, hold and resume re-offers), a native flutter_sip_ua phone to a
  browser and back; in every interop CI configuration. Opus translation
  (P4.2): a browser kept on Opus (`codecs: [opus]`) talks to G.711 and
  G.722 phones. Left: Firefox (the exit).

**Exit:** a browser running flutter_sip_ua (web build) calls a desk phone
and vice versa, tested in Chrome, Edge and Firefox. Interop tests:
`web_interop_test` (flutter_sip_ua) and `browser_call_test` (tag
`browser`).

### P4 — Media processing and secure SIP media 🟨

Log: [docs/phases/P4.md](docs/phases/P4.md). Started early (after P5.1):
✅ codec translation G.711 µ-law ↔ A-law ↔ G.722 with per-leg negotiation
([D-012](docs/DECISIONS.md#d-012-codec-translation-per-leg-negotiation));
✅ RTP ⇄ SDES-SRTP termination per party, for Teams Direct Routing
([D-016](docs/DECISIONS.md#d-016-the-in-process-engine-terminates-sdes-srtp-per-party)).

- `pabx_media`:
  - Adaptive playout jitter buffer and packet-loss concealment
    (needed for mixing, recording and IVR).
  - Transcoding matrix: PCMU ↔ PCMA ↔ G.722 ↔ Opus, with resampling
    (8 / 16 / 48 kHz).
  - ✅ DTMF receive (P4.5): RFC 4733 telephone-event, SIP INFO, in-band
    Goertzel detector as fallback; in-call feature codes. Sending: open.
  - Tone generator for dial, ringback, busy and congestion, with locale
    tone plans.
- ✅ `pabx_rtp`: SRTP `AES_CM_128_HMAC_SHA1_80/32` and SDES keying
  (`a=crypto`, RFC 4568), terminated in the relay legs. `dart-webrtc`
  currently supports only `SRTP_AEAD_AES_128_GCM`.
- Comfort noise (RFC 3389) and RED (RFC 2198) using `media-codecs`.

**Exit:** a browser on Opus calls a G.711 trunk through the transcoder.
DTMF from every source reaches the call controller as events. TLS + SRTP
calls work with at least one hardware phone.

### P5 — Call features 🟨

Log: [docs/phases/P5.md](docs/phases/P5.md). P5.1–P5.7 done and tested
with real flutter_sip_ua phones (and real audio on Windows).

- 🟨 Hold/resume ✅ (re-INVITE `sendonly`/`inactive`); music on hold ⬜
  (P5.8, needs PBX media playback from P4).
- ✅ Blind transfer (REFER, RFC 3515) and attended transfer (REFER with
  `Replaces`, RFC 3891), terminated in the B2BUA (U-032).
- ✅ Call forwarding: unconditional, busy, no answer, unreachable; DND.
  ⬜ Follow-me (a personal hunt list) is not a separate feature yet.
- ✅ Ring groups (ring-all, sequential, round-robin), call waiting,
  call pickup (group and directed), call park and retrieve (U-034).
- ✅ Caller ID policy: `P-Asserted-Identity`, `Privacy`, trunk CLI
  normalisation (E.164).
- ✅ `pabx_presence`: BLF via dialog event package (RFC 4235, U-035).
- ✅ `pabx_cdr` v1: start/answer/end, disposition, transfers, CSV and
  webhook export.

**Exit:** a feature matrix test in `pabx_testkit` covers every feature
above. BLF lamps track state on a hardware phone. 🟨 The features are
covered by the flutter_sip_ua interop suites instead of `pabx_testkit`;
no hardware phone has been tested.

### P6 — PBX applications ⬜

- **IVR:** menu trees as data, prompt playback (WAV/FLAC via
  `dart-ffmpeg`), DTMF collection with timeouts, time-based branching.
- **Voicemail:** greeting, record, PIN-protected mailbox menu, MWI
  (`message-summary`, RFC 3842), optional email delivery.
- **Conference:** audio mixer (N-way, per-participant codec),
  PIN, mute, kick, talker detection (RFC 6464 audio level).
- **Queues / ACD:** strategies (ring-all, longest-idle, round-robin),
  position announcements, agent login/logout, wrap-up time.
- **Call recording:** on-demand and policy-based, mixed or dual-channel.

**Exit:** auto-attendant → queue → agent → voicemail flow passes end to
end in testkit and with real phones. A 20-party conference runs on one
core.

### P7 — Administration and operations ⬜

- `pabx_store`: SQL backend (SQLite for single node, Postgres for
  production) with migrations. Builds on `dart_sip` P23 persistence.
- `pabx_admin`: REST CRUD for all `pabx_core` entities, WebSocket
  live-call events, JWT auth, role-based access, audit log.
- Multi-tenancy: per-tenant dialplans, numbering and limits; Teams
  hosting (carrier and derived trunks). Plan:
  [docs/plans/MULTITENANCY.md](docs/plans/MULTITENANCY.md).
- Device provisioning: templated config files for common phone brands.
- Observability: `sip_obs` metrics and HEP3, media quality (MOS, jitter,
  loss) per call, health endpoints.
- Packaging: AOT-compiled executable, Docker image, systemd unit,
  backup/restore.

**Exit:** a fresh install is provisioned entirely through the API. A
Grafana dashboard shows calls, registrations and media quality.

### P8 — Hardening and scale ⬜

- Interop matrix: Yealink, Poly, Grandstream, Cisco, Linphone,
  Zoiper, SIP.js, JsSIP, and two commercial trunk providers.
- Load: SIPp call-rate tests, 1-hour RTP soak, memory-leak gates.
- Security: `sip_guard` rate limits, auto-ban on failed auth, TLS
  certificate management (ACME), toll-fraud rules in the dialplan.
- Scale: media legs in worker isolates; optional split of signalling
  and media nodes; active/standby HA with shared store.
- Conformance: RFC traceability matrix shared with `dart_sip` T6/T10.

**Exit:** 1,000 registered devices, 300 concurrent calls (50 transcoded)
on a 4-core VM for 24 hours with no leaks or call drops.

---

## 5. Upstream work required

Commit details: [docs/UPSTREAM.md](docs/UPSTREAM.md).

| Id | Repo | Item | Needed by | Status |
|---|---|---|---|---|
| U-001 | `dart-webrtc` | Real package entry point | P0 | ✅ `10f9531` |
| U-002 | `dart-webrtc` | Remove duplicate/commented-out modules (`rtp`/`rtp2`, `dtls`/`dtls3`) | P3 | ✅ `2f142f0`, `3e62cb5` |
| U-003 | `dart-webrtc` | Forward remote trickle ICE candidates to the agent | P3 | ⬜ |
| U-004 | `dart-webrtc` | DTLS client role | P3 | ⬜ |
| U-005 | `dart-webrtc` | SRTP `AES_CM_128_HMAC_SHA1_80/32` profiles (or implemented in `pabx_rtp`) | P4 | ⬜ |
| U-006 | `dart-webrtc` | TURN client (relay candidates); until then use coturn | P8 | ⬜ |
| U-007 | `dart_sip` | `Replaces` header handling (RFC 3891) | P5 | ✅ in `sip_b2bua` REFER handling (U-032) |
| U-008 | `dart_sip` | Dialog event package (RFC 4235) and message-summary (RFC 3842) in `sip_event` | P5–P6 | 🟨 dialog-info done (U-035); message-summary for P6 |
| U-009 | `dart_sip` | Session timers (RFC 4028) complete; SIP Outbound (RFC 5626) | P5 / P8 | ⬜ |
| U-010 | `dart_sip` | `sip_b2bua` route callback can reject with status and headers (407 challenge, 480, 403) | P1 | ✅ `ad4ef1e` |
| U-011 | `dart_sip` | `sip_b2bua` ring/no-answer timeout or public cancel of the pending B-leg | P1 | ✅ `ad4ef1e` |
| U-012 | `dart_sip` | `sip_b2bua` A-leg and B-leg on one shared transport (NAT-friendly) | P1 | ✅ `6a43893`, `da2ab8e` |
| U-013 | `dart_sip` | `sip_b2bua` parallel/sequential forking to several targets (ring groups, multi-device extensions) | P1 / P5 | ✅ `ad4ef1e` |
| U-014 | `dart_sip` | P23 persistence, P29 topology hiding | P7 | ⬜ |
| U-015 | `media-codecs` | Opus native build for Linux server images. Superseded: Opus is now pure Dart (bit-exact libopus 1.5.2 port), no native build needed | P4 | ✅ `5706e8b` |
| U-016 | `dart_sip` | `sip_registrar`: digest username must own the AOR (security fix), plus an admission `policy` hook | P1 | ✅ `47259bd` |
| U-017 | `dart_sip` | `sip_proxy.AuthRouter`: tie the digest username to the `From` identity (same class of gap as U-016; the PBX doesn't use the proxy) | P8 | ⬜ |
| U-018 | `dart_sip` | `sip_registrar`: keep the REGISTER's source address (received/rport, or the connection for TCP/WS) in `Binding`, so calls reach devices behind NAT and WebRTC clients | P3 | ✅ `1c631df` |
| U-019 | `dart_sip` | `sip_b2bua`: `callEvents` lifecycle stream (answered / ended with reason) | P1 | ✅ `5a5ac23` |
| U-020 | `dart_sip` | `sip_b2bua`: answer 401/407 from a B-leg with per-route credentials (carriers that use digest auth) | P1 exit (credentialed trunks) | ⬜ |
| U-021 | `dart_sip` | Per-route B-leg transport, so TCP/TLS trunks and phones work next to UDP. Done in `sip_transport` as `MultiSipTransport` (sends on the listener for the destination's protocol) | P4 | ✅ `0f751a8` |
| U-022 | `flutter_sip_ua` | CANCEL must not carry the provisional's To-tag (RFC 3261 §9.1); `stop()` crashed on a retransmitter firing after close | P1 | ✅ `1bcb9e2` |
| U-023 | `dart_sip` | `sip_uas`: match CANCEL by transaction even with a To-tag (RFC 3261 §9.2) | P1 | ✅ `b8aa076` |
| U-024 | `dart_sip` | `sip_transport`: UDP `send()` dropped datagrams when the socket returned 0 (frequent on Windows); now queued until writable | P1 | ✅ `fadaa23` |
| U-025 | `flutter_sip_ua` | Same UDP send queue for the SIP transport | P1 | ✅ `c9277a9` |
| U-026 | `flutter_sip_ua` | Same unchecked `send()` in the RTP/RTCP (`media_session.dart`) and video sockets; matters once real media is tested | P2 | ✅ `b4f05ee` |
| U-027 | `dart_sip` | `sip_b2bua`: in-dialog branches were the leading clock digits, identical for ~16 minutes, so the next BYE/re-INVITE hit "duplicate transaction key" and got 500 | P1 | ✅ `552f20a` |
| U-028 | `flutter_sip_ua` | SDES-SRTP (RFC 4568 `a=crypto`, `AES_CM_128_HMAC_SHA1_80/32`) for RTP and RTCP ([D-010](docs/DECISIONS.md#d-010-srtp-sdes-for-sip-phones-dtls-srtp-for-webrtc)) | P2 | ✅ `7848dd2` |
| U-029 | `dart_sip` | `sip_b2bua`: a re-INVITE/UPDATE 2xx body was rewritten with the request's phase, so a media anchor took the answerer's address for the offerer and audio broke after hold; phases now name the sender | P2 | ✅ `92bd3bd` |
| U-030 | `dart_sip` | `sip_b2bua`: `hangup(aCallId)` for answered calls (BYE both legs, `B2buaEndReason.terminated`), for media timeouts and admin hang-up | P2 | ✅ `02ce1b0` |
| U-031 | `dart_sip` | `sip_b2bua`: staged hunts (`B2buaHunt`, advance on busy / no answer / failure) for forwarding, follow-me and ring-group overflow; `B2buaCallAnswered.target` | P5 | ✅ `b6dea91`, `fda38d9` |
| U-032 | `dart_sip` | `sip_b2bua`: call transfer handled in the B2BUA: REFER (RFC 3515) blind transfer via `onRefer`, `Replaces` (RFC 3891) attended transfer authorised by `onJoin`, NOTIFY progress | P5 | ✅ `170912f`, `e7d3dd7`, `7740204` |
| U-033 | `flutter_sip_ua` | Call transfer in the reference client (REFER, Replaces, refer NOTIFY), and RTP that follows a re-INVITE to a new peer | P5 | ✅ `0b8d336` |
| U-034 | `dart_sip` | `sip_b2bua`: call pickup (`B2buaPickup`, offer-to-offer SDP answers), park / retrieve / ring-back, B-leg identity headers | P5 | ✅ `e7ddf3b`, `5bd6958` |
| U-035 | `dart_sip` | `sip_event`: RFC 4235 `dialog-info` bodies for BLF | P5 | ✅ `5e77fb7` |
| U-036 | `flutter_sip_ua` | BLF subscriptions (SUBSCRIBE `Event: dialog`) in the reference client | P5 | ✅ `eaa3e35` |
| U-038 | `dart_sip` | `sip_b2bua`: early media, 18x bodies relayed to the A-leg in order before the 200 | Teams | ✅ `e8e10a9` |
| U-037 | `dart_sip` | Per-peer Contact (`contactFor` in `sip_b2bua`, `sip_uac`, `sip_uas` runners) and `Allow` (`allowFor`) for Teams Direct Routing | Teams | ✅ `e93ae05` |
| U-047 | `dart-webrtc` | RTP payload formats in `rtp_codecs.dart`: G.711/G.722, RFC 4733 DTMF, RFC 2198 RED, AAC, H.265 (ported from rtp-packet) | P4.5, P4.6 | ✅ `b658d27` |

---

## 6. Standards coverage target (v1)

| Area | RFCs |
|---|---|
| SIP core | 3261, 3263, 3262, 3311, 3581, 4028, 7616 |
| Call features | 3515 (REFER), 3891 (Replaces), 3892 (Referred-By), 3325 (P-Asserted-Identity), 3323 (Privacy) |
| Events | 6665, 4235 (dialog), 3842 (MWI), 3856/3863 (presence) |
| Transport | 7118 (WebSocket), 5626 (Outbound, P8) |
| Media | 3550/3551 (RTP), 3711 (SRTP), 4568 (SDES), 5763/5764 (DTLS-SRTP), 8445 (ICE), 4733 (DTMF), 3389 (CN), 2198 (RED), 6464 (audio level), 3264 (offer/answer) |

---

## 7. Testing strategy

- **Unit:** pure logic (dialplan, call state machine, jitter buffer,
  codecs) with deterministic clocks (`sip_testnet.FakeScheduler`).
- **Scenario:** `pabx_testkit` drives virtual phones over
  `VirtualNetwork`. RTP generators and tone detectors verify that audio
  actually flows, not just that signalling completes.
- **Loopback:** real sockets on `127.0.0.1` (`loopback` tag).
- **Interop:** SIPp, real browsers via Playwright, and hardware phones
  (`interop` tag, opt-in).
- **Perf / soak:** benchmark harness in the same JSON format as
  `dart_sip/tool/bench`, with regression gates in CI.

---

## 8. Risks

| Risk | Mitigation |
|---|---|
| Dart GC pauses cause audio jitter | Pooled buffers (pattern from the ion SFU's `BytePool`), media in dedicated isolates, measure p99 packet latency from P2 onward (`relay_perf_test.dart`) |
| `dart:io` per-datagram cost (one event per packet; on Windows most back-to-back sends are refused) | Linux is the production platform; relay workers across isolates or FFI batch I/O for the P2 latency target |
| Pure-Dart SRTP/DTLS throughput | Benchmark early in P2/P3; keep the rtpengine engine option as a fallback |
| Transcoding CPU cost (Opus) | Pure-Dart Opus in `media-codecs` (bit-exact libopus port; no FFI): ~0.3 ms CPU per call per 20 ms, 50–60 translated calls per core ([P4](docs/phases/P4.md#benchmark-linux-aot-relay_bench---mode-transcode)); avoid transcoding when codecs match; a per-worker cap is still to do |
| `dart-webrtc` maturity (server-only DTLS, GCM-only SRTP) | Upstream items scheduled before the phases that need them |
| Interop quirks with hardware phones | Interop matrix from P4; SDP normalisation layer in `pabx_media_engine` |
