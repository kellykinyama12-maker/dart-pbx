# SIP over QUIC: plan (experimental)

## 1. Where the standards are (December 2026)

| Piece | Status |
|---|---|
| QUIC | Standard: RFC 9000 (transport), RFC 9001 (TLS 1.3 in QUIC), RFC 9002 (recovery) |
| Unreliable datagrams in QUIC | Standard: RFC 9221 |
| HTTP/3, WebTransport | RFC 9114; WebTransport over HTTP/3 is an IETF draft with a W3C browser API |
| **SIP over QUIC** | **No standard.** The IETF datatracker has no SIP-over-QUIC document, in SIPCORE or elsewhere |
| RTP over QUIC (RoQ) | Internet-Draft `draft-ietf-avtcore-rtp-over-quic` (revision 14), in IESG evaluation |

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
| Certificate validation with a trust store | ✅ Roots must be supplied (no OS root store yet) |
| Loss recovery and congestion control (Reno, CUBIC, BBRv2) | ✅ |
| `DATAGRAM` frames (RFC 9221), for media (RoQ) | ✅ |
| 0-RTT | ✅ in-process (a public-server interop issue is open) |
| Retry and `NEW_TOKEN` (address validation) | ✅ |
| WebTransport over HTTP/3 (for browsers, Q4) | ✅ |
| Connection migration | 🟨 The protocol state machine is ready; rebinding the socket when the network changes is the application's job, so the client transport must do it |

Open questions for the Q0 spike:
- **CPU cost.** Packet protection runs in Dart (pointycastle). SIP
  signalling is light, but media over QUIC (Q3) at 50 packets a second
  per call needs measuring against the in-process SRTP relay.
- **API fit.** How connections, streams and datagrams surface (polling
  or streams), and how that maps onto `SipTransport`.

FFI to a native stack (msquic, MIT; quiche itself, BSD-2) stays the
fallback if Q0 shows the pure-Dart cost is too high for media.

## 4. Design

- **Package** `sip_transport_quic` (in dart_sip, depending on
  `dart_quiche`) implementing the existing `SipTransport` interface, so the PBX, `MultiSipTransport`,
  the SIP trace tap and the scanner guard work unchanged. Upstream:
  add `TransportProtocol.quic`.
- **Connection:** QUIC on UDP (default port 5063, configurable; 443
  where firewalls allow only that), ALPN `x-sip` (private until a
  standard exists), server certificate as for TLS.
- **Framing:** one bidirectional stream per connection carrying SIP
  exactly as over TCP (Content-Length framing; the existing
  `StreamFramer`). Simple and enough for migration. Later, measure one
  stream per dialog to remove head-of-line blocking between calls.
- **Addressing:** `transport=quic` URI parameter and `SIP/2.0/QUIC` in
  Via (a token the SIP grammar allows, but registered nowhere).
  Registration flows work as for TLS: calls go back over the client's
  connection, now surviving address changes.
- **Config:**
  `- {transport: quic, port: 5063, certificate: ..., privateKey: ...}`.
- **Security:** the same digest auth and guard as other transports;
  QUIC's address validation (Retry) against spoofed floods.

## 5. Stages

| Stage | Work | Exit |
|---|---|---|
| Q0 Spike | A SIP-framed echo over dart-quiche (its `bin/echo_server.dart` as a start); measure handshake time, CPU per message and per media-sized datagram, and a client network switch with socket rebind | A short report: go or no-go, and whether media (Q3) is affordable in pure Dart |
| Q1 Server transport | `sip_transport_quic` with framing, connection table, keepalive; the PBX listens on QUIC | Loopback tests: register and call over QUIC; QUIC ⇄ UDP calls through the PBX |
| Q2 Client | QUIC transport in flutter_sip_ua (Android, iOS, Windows) | A call survives switching Wi-Fi off and on, on a real phone |
| Q3 Media over QUIC | RoQ (RTP in QUIC datagrams, RFC 9221) between flutter_sip_ua and the relay, negotiated in SDP; relay converts to RTP/SRTP for other parties | Audio survives the same network switch |
| Q4 Browsers (optional) | SIP over WebTransport (HTTP/3), if browser support and a use case exist | A browser registers over WebTransport |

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
