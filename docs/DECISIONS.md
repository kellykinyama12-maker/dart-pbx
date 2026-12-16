# Decision log

Newest last. Status is one of **accepted**, **superseded by D-NNN**, or
**proposed**.

---

## D-001 Pub workspace instead of melos-only monorepo

**Status:** accepted (P0)

`dart_pabx` uses Dart pub workspaces (`workspace:` in the root
`pubspec.yaml`, `resolution: workspace` in each package). One
`dart pub get` resolves every package against a single lockfile, and
`dart analyze packages` covers the whole tree. `dart_sip` still uses
melos 6. We depend on its packages by relative path, which works
regardless of how `dart_sip` is managed.

Consequence: sibling repos must sit next to `dart_pabx`
(`C:\projects\zteams\…`). All external dependency versions must be
compatible across the whole workspace.

## D-002 In-process media engine behind `RtpengineTransport`

**Status:** accepted (roadmap)

`sip_media.MediaAnchor` drives media through the `RtpengineTransport`
interface (`request` / `close`). `pabx_media_engine` will implement that
interface in-process instead of inventing a new seam. The B2BUA body
rewriting path stays identical whether media runs in Dart or in an
external rtpengine, and either can be chosen in config.

## D-003 Test kit uses `sip_testnet` and hand-built wire messages

**Status:** accepted (P0)

`pabx_testkit` runs every scenario on `sip_testnet.VirtualNetwork` with a
`FakeScheduler`, so tests are deterministic and need no sockets.
`Testbed.run(future)` advances virtual time until the future completes.

`VirtualPhone` v0 writes SIP messages as strings rather than through
`sip_uac` transaction runners. Requests and responses stay explicit in
the test output, and the phone can later misbehave on purpose (bad
digests, missing headers) to test the PBX. Retransmissions are not
needed on the ideal network. Lossy-network scenarios will move the phone
onto `TransactionalUacRunner` when P1 adds calls.

## D-004 P1 SIP topology: two sockets, registrar demultiplexed by method

**Status:** superseded by D-006

`sip_b2bua.B2bua` answered every non-dialog request except CANCEL with
405, and its A-leg and B-leg each needed their own `SipTransport`. The
plan was to put phones on 5060 and originate B-legs from 5062. That
breaks phones behind NAT, which only accept traffic from the address
they registered with.

## D-005 Upstream changes policy

**Status:** accepted (P0)

Small, behaviour-neutral fixes in sibling repos (for example the
`dart-webrtc` entry point in P0) are made directly and recorded in the
phase log. Behavioural changes to `dart_sip` or `dart-webrtc` are
listed as `U-NNN` items in the roadmap and done as separate, tested
changes in those repos before the dependent phase closes. Each upstream
commit is listed in [UPSTREAM.md](UPSTREAM.md).

## D-006 One SIP socket, split by `SipTransportDemux`

**Status:** accepted (P1, after U-010…U-013)

The PBX listens on a single SIP socket per transport (UDP/TCP/TLS 5060,
WSS 443/8443). `sip_transport.SipTransportDemux` gives each component
its own lane on that socket:

| Lane | Receives |
|---|---|
| `registrar` | REGISTER |
| `presence` (P5) | SUBSCRIBE, PUBLISH, out-of-dialog NOTIFY |
| `calls` | everything else, including all responses |

The `calls` lane is passed to `B2bua` as **both** `aTransport` and
`bTransport`. The B2BUA then splits it again internally, per dialog
(U-012). Phones and trunks always see a single PBX address, which keeps
NAT pinholes and firewall rules simple.

## D-007 Call policy lives in the route callback

**Status:** accepted (P1)

`pabx_call.CallRouter` is the `B2buaRouteFn`. It returns `B2buaReject`
for policy outcomes (407 challenge, 403, 404, 480, 486/DND), `B2buaRoute`
for single targets and trunks, and `B2buaFork` for multi-device
extensions and ring groups. The B2BUA stays generic, and every PBX
decision is unit-testable as "INVITE in, `B2buaRouteResult` out".

## D-008 flutter_sip_ua is the reference client

**Status:** accepted (P1.9)

[`flutter_sip_ua`](../../flutter_sip_ua) (pure-Dart SIP, G.711/RTP, UDP,
WS/WSS and TCP/TLS) is the client dart_pabx is built and tested
against. Its `SipUserAgent` is fully scriptable (`start`, `makeCall`,
`answer`, `hangup`, `setHold`, `sendDtmf`, plus registration, call and
log streams), so interop runs automatically. The harness in
`interop/flutter_sip_ua` drives several UAs against the real
`pabx_server` binary over UDP (`dart run tool/ci.dart --interop`).

Consequences:

- The harness is a separate Flutter package because the UA depends on
  Flutter plugins. The core workspace stays pure Dart and runs without
  Flutter.
- The virtual-phone scenarios (`pabx_testkit`, deterministic, every CI
  run) and the flutter_sip_ua suite (real sockets, real client) are
  complementary. The latter found U-022…U-025, which the virtual
  network could not show.
- Fixes needed in the client are made in `flutter_sip_ua` itself,
  recorded in [UPSTREAM.md](UPSTREAM.md), and mirrored on the server
  side when real phones could show the same behaviour (U-023).

## D-009 Every SIP transport on one logical transport

**Status:** accepted (P1.10)

The PBX listens on any mix of UDP, TCP, TLS, WS and WSS
(`pbx.listeners` in the YAML; TLS/WSS take a certificate and key).
`pabx_server` merges them into one `sip_transport.MultiSipTransport`,
which the D-006 demux, registrar and B2BUA use unchanged.

- Devices are reached over the flow they registered on
  (`Binding.source`): same transport, address and port. Connection
  transports reuse the phone's open connection, which is the only way
  to reach WebSocket clients and phones behind NAT. Bindings without a
  source fall back to the Contact URI (`;transport=`, `sips:`).
- `CallRouter.transports` is the set of listener protocols. A device on
  a transport the PBX doesn't serve is skipped. A trunk on one gets
  503. TCP and TLS trunks work when the listener exists.
- Known limit: the B2BUA's own Contact has no `;transport=` parameter.
  The phones tested send in-dialog requests over their registration
  connection anyway.

Verified with flutter_sip_ua on every transport, every call crossing
two transports (`interop/flutter_sip_ua/test/transport_matrix_test.dart`),
and real audio over TLS↔WSS and TCP↔WS on Windows.

## D-010 SRTP: SDES for SIP phones, DTLS-SRTP for WebRTC

**Status:** accepted (P1.10); implemented in flutter_sip_ua `7848dd2`
(U-028) and the PBX policy in `fa406a9`

- Desk and soft phones use SDES (RFC 4568): keys in `a=crypto` lines,
  `AES_CM_128_HMAC_SHA1_80` and `_32`, `RTP/SAVP`. SDES keys travel in
  the SDP, so they are only safe over TLS or WSS signalling.
- In `media: direct` the B2BUA passes SDP through untouched, so SRTP
  works end to end when both phones support it. Each extension has an
  `srtp` policy that the router checks against the INVITE's offer:
  `optional` (default) admits anything; `required` refuses calls from
  or to the extension whose offer has no `a=crypto`; `off` refuses
  `RTP/SAVP` offers to it. Refusals are 488. In `media: rtpengine` the
  engine terminates SRTP per leg.
- WebRTC (P3) uses DTLS-SRTP from `dart-webrtc`. The PBX-side media
  engine bridges SDES ↔ DTLS-SRTP ↔ RTP itself (`srtp: dtls`, Dec 2026)
  rather than sending browsers through rtpengine_dart: one media hop,
  PBX features on browser calls, one process on a small server. The
  DTLS and ICE code (`media_termination` in dart-webrtc) is shared with
  rtpengine_dart, which stays the relay for proxies. The browser's
  certificate must match its SDP fingerprint; `use_srtp` picks
  `SRTP_AES128_CM_HMAC_SHA1_80` so the engine's own SRTP does the
  packets.
- The reference client flutter_sip_ua got SDES (`SrtpMode` off /
  optional / required), so both the phone and PBX sides of the policy
  are tested automatically (`interop/flutter_sip_ua/test/srtp_interop_test.dart`).

## D-011 In-process media relay

**Status:** accepted (P2)

`media: inprocess` anchors call media in the PBX process with
`pabx_media_engine.InProcessMediaEngine`, which implements
`RtpengineTransport` (D-002). `MediaAnchor` and `RtpengineClient` drive
it exactly as they drive an external rtpengine.

- **Sender model.** Every request carries the SDP of the party that
  sent it: `offer` the `fromTag`'s, `answer` the `toTag`'s. The engine
  points that party's legs at its SDP and returns the SDP rewritten to
  the legs facing the other party. This requires the B2BUA to label
  each body with the leg that sent it, including re-INVITE answers
  (U-029).
- **One leg per party per `m=` line.** An RTP/RTCP port pair facing
  each party, from `rtpPorts`. Ports stay the same for the call, so
  re-INVITEs (hold) change nothing on the wire.
- **Opaque relay.** Datagrams are forwarded unchanged. No transcoding,
  and SDES-SRTP keys stay end to end (the PBX can't read the media).
  Terminating media (recording, IVR, transcoding, SRTP↔RTP) is P4.
- **Symmetric RTP.** The first packet's source after each SDP update
  becomes the target, so phones behind NAT work. Before that packet,
  anyone who can reach the port could claim the stream (same as
  rtpengine's default); strict-source mode is a later option.
- **Media timeout.** An answered, un-held call with no packets for
  `mediaTimeoutSeconds` is hung up with `B2bua.hangup` (U-030).
- The SDP must name an IP the phones can reach: `advertiseAddress`, or
  the bind address when it is one.

## D-012 Codec translation: per-leg negotiation, RTP translator

**Status:** accepted (P4, first slice)

- **Who decides.** `Extension.codecs` lists what an extension's phones
  may use, preferred first. The router records the caller's and the
  dialled callee's lists per call; the in-process engine asks for them
  through its `CodecPolicy`. No lists, no change: SDP and media pass
  through exactly as before (D-011).
- **Negotiation, first audio stream.** The offer to the callee lists
  its allowed codecs, the ones the caller also offered first, so the
  callee picks a common codec when it can. A common pick is relayed
  untouched (no CPU, no quality loss). Otherwise the caller is answered
  with its own first allowed codec and the engine translates each
  direction. Re-INVITEs keep each leg on its codec.
- **RTP translator, not mixer** (RFC 3550 §7). PCMU, PCMA and G.722
  share an 8 kHz RTP clock and frame length, so SSRC, sequence numbers,
  timestamps and the marker bit are kept and only payload type and
  payload change. The phones' own RTCP stays valid and is relayed; no
  stream rewriting or RTCP generation is needed yet. Opus (48 kHz
  clock) will need timestamp scaling and PBX-generated RTCP.
- **DTMF.** telephone-event packets are passed with their payload type
  mapped between legs. Other payload types (e.g. comfort noise) are
  dropped on translated legs.
- **End-to-end SRTP is never translated.** Its keys are end to end
  (D-010), so a call whose offer carries `a=crypto` is offered only
  common codecs. Streams the engine terminates (D-016) are translated
  like RTP.
- **Limits of this slice.** The callee's list applies to its forward
  targets too; trunks have no codec list yet; there is no jitter buffer
  in front of the decoder (stateless G.711 doesn't need one; G.722's
  ADPCM tolerates loss with a short glitch).

## D-013 The PBX terminates REFER

**Context.** A B2BUA can relay REFER to the far party (which then calls
the target itself) or act on it. Relayed, the far party would dial the
target directly, around the PBX's dial plan, policy and media anchor,
and the far party may be a trunk that refuses REFER.

**Decision.** `sip_b2bua` handles REFER itself when given `onRefer`
(U-032): the PBX dials the Refer-To through its dial plan as the
transferor, re-INVITEs the transferee, and reports progress with NOTIFY.
`Replaces` joins two calls of the same transferor (`onJoin`). Park is
the same machinery with no target (`B2buaPark`).

**Consequences.** Transfers obey the dial plan, caller ID and SRTP/codec
policy, work with trunks, and keep the call's CDR (one call id
throughout). The B2BUA has to re-target media: phones and relay legs
follow re-INVITEs and ignore the old source's in-flight packets.

## D-014 Call pickup answers each offer with the other

**Context.** In a pickup, the ringing caller's INVITE and the picker's
INVITE both carry SDP offers, and both need a 200 with an answer. No
party is left to answer either offer.

**Decision.** The B2BUA turns each offer into an answer to the other
(`sdpAnswerFromOffer`): the codecs both offered, each side's own payload
type numbers (each receives on its own numbers), the peer's RTP profile,
and the SDES key whose suite both offered, re-tagged. Both answers follow
the picker's codec preference, so a media anchor and both phones pick
the same codec. No common codec answers the picker 488 and leaves the
call ringing.

**Consequences.** Pickup works with direct media, the in-process relay
and SDES-SRTP without the PBX generating media. Codecs the two phones
don't share can't be bridged by pickup (the translator negotiates only
on a normal offer/answer).

## D-015 BLF runs on its own lane and transactions

**Context.** SUBSCRIBE creates dialogs the B2BUA doesn't know, and NOTIFY
needs UDP retransmission. The registrar's runner answers each request
afresh, which would turn a retransmitted initial SUBSCRIBE into a second
subscription.

**Decision.** `pabx_presence.BlfServer` gets `PabxLane.presence`
(SUBSCRIBE, plus NOTIFY responses for its own Call-IDs) and its own
`TransactionManager`. State comes from `ExtensionActivity.changes`, which
is coalesced per microtask, so one event burst sends one NOTIFY.

**Consequences.** The B2BUA's REFER NOTIFYs and the BLF NOTIFYs share
the socket without seeing each other's responses. Message-summary (MWI,
P6) can reuse the same server.

## D-016 The in-process engine terminates SDES-SRTP per party

**Context.** Microsoft Teams Direct Routing sends and requires
SDES-SRTP. Most phones (and many carriers) do plain RTP. D-010 kept
SRTP end to end and answered 488 when policies didn't match.

**Decision.** `Extension.srtp` and the new `Trunk.srtp` are per-party
policies. The router records the caller's and the callee's policy per
call (`ExtensionActivity.srtpFor`, kept through transfers, pickup and
park), and the in-process engine asks for them (`MediaSecurityPolicy`):
`required` → SRTP, `off` → RTP, `optional` → whatever the other side
offers. When the two differ on a stream, the engine terminates SRTP on
that party's relay leg with its own SDES key
(`AES_CM_128_HMAC_SHA1_80` when it offers; the offerer's suite when it
answers). With `media: inprocess` the router therefore no longer
refuses callees over SRTP (a `required` caller must still offer
`a=crypto`); with direct media or rtpengine D-010's 488s stay.

**Consequences.** RTP phones can call Teams (and SRTP phones RTP
trunks); terminated streams can be codec-translated. Media is in clear
inside the PBX process, as with any SBC. SRTP stays end to end whenever
both sides allow it. No MKI, no DTLS-SRTP yet (WebRTC, P3), and only
the first usable `a=crypto` of an offer is used.

## D-017 One process serves many tenants, the Teams hosting way

**Status:** accepted (plan; implementation stages T0–T5 on
`feature/multitenant`)

**Context.** The hosted SBC serves many customers, most of them
Microsoft Teams Direct Routing customers. The code assumes one tenant
(one domain, realm, dial plan and number space). Microsoft's model for
one SBC serving many Teams customers is a carrier trunk on the
hoster's base domain and a derived trunk per customer on a subdomain,
with one wildcard certificate; Microsoft finds the customer by the
subdomain in the SBC's Contact header, not by number.

**Decision.** Tenants work the same way
([plans/MULTITENANCY.md](plans/MULTITENANCY.md)):
- a tenant is an id with domains; its derived-trunk FQDN
  `<id>.<base domain>` identifies its Teams traffic both ways, and an
  optional SIP domain its phones;
- the tenant of a message is found by name (FQDN, domain, trunk), never
  by number; private numbers may repeat across tenants, public DIDs are
  unique;
- shared carrier trunks by default; tenants reach each other only by
  DID;
- tenants inherit platform settings and override little; today's
  configuration is the `default` tenant;
- one Teams keepalive per SBC; per-tenant number translation.

**Consequences.** Hosted Teams customers come first (stage T1), phones
per tenant after (T2). Every lookup must go through a tenant-scoped
store view; a missed scope is a security bug. The SBC's Teams
certification position applies to the hosting scenario too.

