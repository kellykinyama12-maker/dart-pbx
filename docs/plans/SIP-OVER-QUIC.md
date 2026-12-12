# SIP over QUIC: plan (experimental)

## 1. Where the standards are (December 2026)

| Piece | Status |
|---|---|
| QUIC | Standard: RFC 9000 (transport), RFC 9001 (TLS 1.3 in QUIC), RFC 9002 (recovery) |
| Unreliable datagrams in QUIC | Standard: RFC 9221 |
| HTTP/3, WebTransport | RFC 9114; WebTransport over HTTP/3 is an IETF draft with a W3C browser API |
| **SIP over QUIC** | **No standard.** The IETF datatracker has no SIP-over-QUIC document, in SIPCORE or elsewhere |
| RTP over QUIC (RoQ) | Internet-Draft `draft-ietf-avtcore-rtp-over-quic-14`, in IESG evaluation (no RFC yet: ALPN `roq-14`). SDP: `draft-dawkins-avtcore-sdp-rtp-quic-00` (expired; `QUIC/RTP/AVP`, `a=setup`, `a=connection`) |

**What that means:** no phone, carrier, SBC or Microsoft Teams speaks
SIP over QUIC, and none will soon. Anything we build talks only to our
own clients ([flutter_sip_ua](https://github.com/KellyKinyama/flutter_sip_ua),
[ZTeams Phone](https://github.com/kellykinyama12-maker/zteams_phone)).
It is an experiment and a differentiator, not an interop feature, and it
is ranked last in [ASTERISK-COMPARISON.md](ASTERISK-COMPARISON.md) §4.
Asterisk doesn't support it either.

## 2. Why it could be worth it

The case is **mobile softphones**:

| Problem today | What QUIC changes |
|---|---|
| A phone moving from Wi-Fi to mobile data gets a new address; its TLS connection dies, calls drop and it must re-register | **Connection migration** (RFC 9000 §9): the connection ID survives the address change, so signalling and calls continue |
| NAT bindings for UDP SIP expire; keepalives drain batteries | One QUIC connection with built-in keepalive (PING frames) and idle timeout |
| TLS over TCP: a lost packet stalls everything behind it | Independent streams: a lost packet delays only its own stream |
| A TCP + TLS handshake costs two or more round trips per (re)connection | 1 round trip, 0-RTT on resumption |
| Signalling (TLS) and media (UDP/SRTP) take different paths through firewalls | Both can share one QUIC connection on UDP 443 (with RoQ) |

## 3. The QUIC stack: dart-quiche

`dart:io` has no QUIC, but
[dart-quiche](https://github.com/KellyKinyama/dart-quiche) is a
**pure-Dart port of Cloudflare's quiche** (BSD-2-Clause, like quiche),
with no FFI and no BoringSSL. That keeps dart_pabx pure Dart, one binary,
on every platform Dart runs on. All 521 of its tests pass on Dart 3.13.

What it provides that this plan needs:

| Need | dart-quiche |
|---|---|
| QUIC v1/v2 client and **server** (RFC 9000, 9369) | ✅ |
| TLS 1.3 inside QUIC (RFC 9001), RSA or ECDSA server certificates from PEM | ✅ The SBC's Let's Encrypt RSA certificate works as is |
| Certificate validation with a trust store | ✅ Against supplied roots or the OS's (`loadSystemTrustStore`: Linux/BSD/macOS bundles, Android, Windows; not iOS) |
| Loss recovery and congestion control (Reno, CUBIC, BBRv2) | ✅ |
| `DATAGRAM` frames (RFC 9221), for media (RoQ) | ✅ |
| 0-RTT | ✅ in-process (a public-server interop issue is open) |
| Retry and `NEW_TOKEN` (address validation) | ✅ |
| WebTransport over HTTP/3 (for browsers, Q4) | ✅ |
| Connection migration | ✅ Path validation per challenge (`isPathChallengeAnswered`); routing by connection ID and the socket rebind are the transport's job, done in `sip_quic` and flutter_sip_ua |

Open questions for the Q0 spike:
- **CPU cost.** Packet protection runs in Dart (pointycastle). SIP
  signalling is light, but media over QUIC (Q3) at 50 packets a second
  per call needs measuring against the in-process SRTP relay.
- **API fit.** How connections, streams and datagrams surface (polling
  or streams), and how that maps onto `SipTransport`.

FFI to a native stack (msquic, MIT; quiche itself, BSD-2) stays the
fallback if Q0 shows the pure-Dart cost is too high for media.

## 4. Design (as built, Q1)

- **Package** `sip_quic` (in dart_sip, depending on `dart_quiche`):
  `QuicSipTransport` implements the existing `SipTransport` interface, so
  the PBX, `MultiSipTransport`, the SIP trace tap and the scanner guard
  work unchanged. `TransportProtocol.quic` (`SIP/2.0/QUIC` in Via,
  `transport=quic` in URIs) is in `sip_transport`; `TransportProtocol.secure`
  (TLS, WSS, QUIC) marks dialogs secure.
- **Connection:** QUIC v1 on UDP **port 443** (configurable), ALPN
  **`sip`**, the server certificate as for TLS (the SBC's Let's Encrypt
  RSA chain loads as is). One UDP socket accepts connections and dials
  peers; a registered phone is reached over its own connection.
- **One bidirectional stream per transaction** (no head-of-line blocking
  between transactions or calls): a request opens a stream from its
  sender, and its responses come back on it; messages on a stream are
  framed as over TCP (`Content-Length`, `SipStreamFramer`). A non-INVITE
  request goes with FIN; an INVITE's sender keeps its side open until the
  final response (after a 2xx it ends it, since the ACK of a 2xx is its own
  transaction on a new stream; after a non-2xx the ACK goes on the
  INVITE's stream, then FIN). The responder ends its side with the final
  response; a final response repeated after that (a 2xx retransmission)
  is dropped, QUIC being reliable.
- **Keep-alive:** the side that opened a connection sends a QUIC PING
  every 25 s, and both sides set a 5-minute QUIC idle timeout.
- **Migration** (RFC 9000 §9): datagrams are matched to connections by
  connection ID. When an authenticated 1-RTT packet newer than any before
  comes from a new address, the server moves the connection there and
  validates it with a PATH_CHALLENGE, sending at most three times what
  it received from it until answered; an address that doesn't answer in
  3 s is dropped for the last validated one. Replayed or delayed packets
  move nothing; only clients migrate. Every address a client had stays an
  alias of its connection, so the registrar's binding (the address it
  registered from) keeps reaching it. Clients rebind their socket when
  the host's addresses change or the socket fails (`rebind()`, and
  `SipUserAgent.networkChanged()` in flutter_sip_ua), announcing the move
  with a PING.
- **Config:**
  `- {transport: quic, port: 443, certificate: ..., privateKey: ...}`
  next to `wss` on TCP 443; open `ufw allow 443/udp`.
- **Security:** the same digest auth and guard as other transports. A
  dialled peer's certificate chain is validated against the configured
  roots or the OS's, and its host name when the caller names it.

The ALPN, port and per-transaction streams differ from the first draft
of this plan (`x-sip`, 5063, one stream per connection): chosen when Q1
started. Revisit them if the IETF takes up SIP over QUIC.

## 5. Stages

| Stage | Work | Exit |
|---|---|---|
| Q0 Spike | A SIP-framed echo over dart-quiche (its `bin/echo_server.dart` as a start); measure handshake time, CPU per message and per media-sized datagram, and a client network switch with socket rebind | A short report: go or no-go, and whether media (Q3) is affordable in pure Dart |
| Q1 Server transport ✅ | `sip_quic` with framing, connection table, keepalive; the PBX listens on QUIC | Loopback tests: register and call over QUIC; QUIC ⇄ UDP calls through the PBX (both ways, `quic_call_test.dart`) |
| Q2 Client 🟨 | QUIC transport in flutter_sip_ua (Android, iOS, Windows) | A call survives switching Wi-Fi off and on, on a real phone (done: in tests, through a NAT rebinding and a socket rebind, locally and against the SBC) |
| Q3 Media over QUIC ✅ | RoQ (RTP in QUIC datagrams, RFC 9221) between flutter_sip_ua and the relay, negotiated in SDP; relay converts to RTP/SRTP for other parties | Audio survives the same network switch (done: in tests; the real-phone test is Q2's) |
| Q4 Browsers (optional) | SIP over WebTransport (HTTP/3), if browser support and a use case exist | A browser registers over WebTransport |

**Q1 done (Dec 2026)** without a separate Q0 report: SIP signalling is
light, and the handshake costs are those measured for DTLS (about 12 ms
of CPU on the 1-vCPU server).

**Q3 (Dec 2026): RTP over QUIC**, per draft-ietf-avtcore-rtp-over-quic-14
(ALPN `roq-14`, as the draft requires until it is an RFC):

- **Wire format and endpoint** in dart-quiche (`package:dart_quiche/roq.dart`):
  flow identifiers, DATAGRAM and unidirectional-stream framing, the draft's
  error codes, and `RoqSession`, a QUIC endpoint on its owner's UDP socket
  (server or client, certificate pinned by SDP fingerprint, migration as
  for SIP: a newer packet from a new address moves the connection after a
  PATH_CHALLENGE, within the 3x amplification limit).
- **SDP** (draft-dawkins-avtcore-sdp-rtp-quic): `m=audio <port> QUIC/RTP/AVP`.
  The PBX is always the QUIC server (`a=setup:passive`, `a=connection:new`,
  `a=fingerprint` of its self-signed certificate, `a=rtcp-mux`); phones
  dial it (`a=setup:active`, port 9). RTP and RTCP share flow 0; packets go
  in DATAGRAMs, ones too big for a datagram on a stream of their own; both
  are accepted. SRTP inside QUIC (`QUIC/RTP/SAVP`) and the PBX as QUIC
  client get 501.
- **PBX**: `pabx_roq`'s `RoqLeg` terminates the connection on the call's
  media port (the whole socket is QUIC's: QUIC long headers can't be told
  apart from RTP, RFC 9443) and the media engine converts to RTP/SRTP for
  the other party. A RoQ offer is recognised from its SDP; `srtp: roq` on
  an extension makes the PBX offer RoQ to it. RoQ needs `media: inprocess`:
  with direct media a RoQ offer gets 488 (both ends would dial).
- **flutter_sip_ua**: with `transport=quic` (and `rtpOverQuic`, on by
  default) calls offer RoQ, falling back to RTP on 488; RoQ offers are
  always accepted. The media socket carries the QUIC connection; on a
  network change (`networkChanged()`, or the SIP transport noticing) it
  moves to a new socket and the PBX follows.
- **Tested**: wire format and sessions (dart-quiche), `RoqLeg` with
  migration (pabx_roq), the engine both ways and its refusals, and real
  audio on Windows (`audio_call_test`): a RoQ phone calling a UDP phone
  through hold and a network change, a UDP phone calling a RoQ phone, and
  RoQ to RoQ, each with no packet dropped.
- **Closed since** (Dec 2026):
  - *Who gets in*: the phone's SDP names its own certificate
    (`a=fingerprint`) and the PBX requires that certificate in the QUIC
    handshake (mutual TLS, as DTLS-SRTP binds parties, RFC 8122); its
    first packets wait if they outrun the SDP. RoQ without a SHA-256
    fingerprint gets 501. Before, the first client to finish the
    handshake on the port got the leg.
  - *Several streams per connection, video*: all of a party's RoQ
    streams share one connection on the first one's port (the first
    `a=connection:new`, the rest `a=connection:existing`), each stream's
    flow identifier its `m=` index (draft-14 §5.1 allows static
    mapping). flutter_sip_ua sends video on it (flow 1).
  - *Congestion control*: dart-quiche computed a congestion window but
    never applied it. It now holds new STREAM and DATAGRAM data while
    the window is full; DATAGRAMs count as in flight; queued ones beyond
    32 drop the oldest. The rate it allows (window / RTT) drives a
    `RateAdaptiveEncoder` for video (draft-14 §8.2) and shows in the
    engine's call stats (`roqSendRateBps`, `roqRttMs`,
    `roqDatagramsDropped`).
  - A flutter_sip_ua bug found on the way: re-offers of a video call
    (the INVITE after a 407, hold) dropped its video.
- **Left**: G.711 audio has no rate to adapt (a codec like Opus would).

**Gaps closed after Q3:** a new connection ID per move (RFC 9000 §9.5):
both ends keep the other supplied with spare IDs, and a client's rebind
or the server following a client switches to an unused one and retires
the old (dart-quiche, `sip_quic`, RoQ, flutter_sip_ua), so an observer
can't link a phone's addresses; and the congestion window and RTT
estimate restart on a new path (§9.4; not for a port-only NAT
rebinding). Found on the way: a NEW_CONNECTION_ID retiring the active ID
left the connection sending to it.

**Q2 (Dec 2026), all but the real-phone test:** connection migration in
`sip_quic` (server and client sides) and the `SipQuicTransport` in
flutter_sip_ua (`sip:host;transport=quic`), with chain validation against
the OS roots. Tested: a NAT that changes its mapping, a client that
rebinds its socket, a replayed packet, a diverted packet whose path never
answers (`sip_quic`); a flutter_sip_ua call kept through a rebind
(interop matrix); a call kept through a rebind against the SBC
(`remote_quic_test`). The dart-quiche gaps found in Q1 are fixed upstream:
`ping()`, `readableStreamIds`, the `installInitialKeys` export, a FIN
written after the data (it was never sent: streams never closed), and
the debug prints. Q2 also found and fixed a loss-recovery bug: data lost
in 1-RTT packets after the handshake was never retransmitted (the
dropped Initial space stayed in flight, so every PTO probed it).

Left: the real-phone test (Wi-Fi off and on mid-call) and iOS chain
validation (no file access to its roots: validity and name only). The
connection-ID and congestion-reset gaps are closed (below Q3).

**Gate:** start Q0 when there is a concrete mobile client to serve. Q1
onward only after a "go" from Q0. Track the IETF in case SIPCORE takes
up a SIP-over-QUIC draft; if one appears, align ALPN, Via token and
framing with it.

## 6. Risks

| Risk | Mitigation |
|---|---|
| UDP 443 blocked on some corporate networks | Clients fall back to TLS or WSS automatically |
| No standard: our choices may conflict with a future one | Private ALPN (`x-sip`), isolated package, easy to change |
| Pure-Dart crypto too slow for media at scale | Measure in Q0; keep media on SRTP/UDP and QUIC for signalling only, or fall back to FFI for media |
| dart-quiche is young (0.1.0-dev) | It is our own code: fix gaps upstream (U-items), and interop-test against other QUIC stacks as it already does |
| Effort spent on a feature only our clients use | Gate at Q0; keep it behind the parity work |
