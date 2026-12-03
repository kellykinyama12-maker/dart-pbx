# Microsoft Teams Direct Routing: requirements and gaps

What it takes for dart_pabx to act as a Direct Routing SBC (written
here as `sbc.example.com`), checked against Microsoft's documentation
(Plan Direct Routing; Direct Routing SIP protocol; Direct Routing media,
all updated 2026-09/11).

**To set it up, follow [TEAMS-SETUP.md](TEAMS-SETUP.md).** This page is
the requirements checklist and what is still missing.

Status: ✅ already works · 🟨 partly · ❌ missing. Priority: **M** must
have for calls to work, **S** should have (reliability, Microsoft
expectations), **O** optional.

## Tenant and certificate

| Requirement | Status | Notes |
|---|---|---|
| SBC FQDN's domain (`example.com`) is a verified domain in the Microsoft 365 tenant, not `*.onmicrosoft.com` | — | Tenant admin task ([setup §1](TEAMS-SETUP.md#1-prerequisites)); a Teams-licensed user on that domain may be needed for provisioning (up to 24 h) |
| Public DNS A record for the FQDN | — | Deployment task: `sbc.example.com` → the PBX's public IP |
| Certificate for the FQDN from a CA in the Microsoft Trusted Root Program, Server Authentication EKU, ≥ 2048-bit key | ✅ | Let's Encrypt works: its root (ISRG Root X1) is in the Microsoft Trusted Root Program, and its certificates name the FQDN with the Server Authentication EKU. `deploy/setup.sh` gets an RSA 2048 one (chaining to ISRG Root X1; the ECDSA default chains to ISRG Root X2) and renews it. Commercial CAs (e.g. Sectigo) work too. GCC High / DoD accept DigiCert roots only |
| Users licensed for Teams Phone, the SBC paired (`New-CsOnlinePSTNGateway`) and voice routing configured | — | Tenant admin task ([setup §6](TEAMS-SETUP.md#6-teams-configuration)) |

## SIP signalling

| # | Requirement | Status | Pri |
|---|---|---|---|
| 1 | SIP over TLS to `sip.pstnhub.microsoft.com:5061`, with `sip2` and `sip3` as failover (try in order; on 503 + Retry-After try the next) | ✅ `type: teams` trunk: the three hosts in order, the next on 5xx/timeout/unreachable; hosts missing their pings tried last | M / S |
| 2 | The SBC **presents its certificate** when it connects to Teams (Teams matches it against the Contact FQDN) | ✅ outbound TLS presents the TLS listener's certificate and verifies the peer (SNI and name from the looked-up host). Teams' certificates chain to DigiCert Global Root CA, which current Linux CA bundles (e.g. Ubuntu ca-certificates 20261130) no longer carry: `pbx.tlsTrustedCertificates: [/etc/pabx/tls/teams-roots.pem]` (`deploy/teams-roots.pem`: DigiCert Global Root CA and G2, Microsoft RSA Root 2017) | M |
| 3 | Teams connects in on TLS 5061 from **any IP in 52.112.0.0/14 and 52.120.0.0/14**; those calls must be accepted as the Teams trunk | ✅ `Trunk.sourceSubnets` (defaults to both for `type: teams`) | M |
| 4 | **Contact** (and any Record-Route) on everything sent to Teams uses the SBC **FQDN**, not an IP, with `transport=tls`: `<sip:+number@sbc.example.com:5061;transport=tls>`. An IP gets 403 | ✅ `fqdnContact`: `<sip:pbx@contactHost:5061;transport=tls>` on calls, responses, in-dialog requests and pings toward the trunk; other peers unchanged | M |
| 5 | The SBC **sends OPTIONS** to Teams periodically (Contact = FQDN) and answers Teams' OPTIONS with 200; Teams marks the SBC active only then | ✅ `TrunkMonitor` pings each host every 60 s (`optionsIntervalSeconds`) and logs hosts going up/down; answers Teams' OPTIONS | M |
| 6 | Request-URI to Teams: `sip:+E164@sip.pstnhub.microsoft.com:5061;user=phone`; **From** user is `+E164`, host the SBC FQDN | ✅ `userPhone` adds `user=phone` to `+` numbers; From host is the FQDN; the dial plan must produce `+E164` (e.g. a `_+.` rule) | M |
| 7 | Inbound from Teams: Request-URI `sip:+E164@sbc…` matched to a DID; From `+E164` | ✅ DID lookup with/without `+`; CLI normalisation | — |
| 8 | No delayed offer (INVITE without SDP) | ✅ phones always offer | — |
| 9 | Teams forks: several 180s with different To-tags, a **183 with SDP** (media processor), then 200 | ✅ 18x with SDP are relayed with their (media-anchored) body; the 200 repeats it when it has no SDP; SRTP conversion applies to both (U-038) | S |
| 10 | Transfers: if the SBC's `Allow` lists REFER, Teams sends REFER and expects the SBC to make the new call (RFC 5589 §6, Refer-To up to 400 chars, `x-m`/`x-t` params); otherwise Teams transfers itself | 🟨 REFER left out of `Allow` toward Teams (`allowRefer: false`), so Teams transfers itself; handling Teams' REFER is open | M ✅ / S |
| 11 | Don't send `Replaces` headers to Teams | ✅ the PBX terminates transfers | — |
| 12 | 603 Decline must not be retried | ✅ 6xx ends a hunt | — |
| 13 | Messages may exceed 1,500 bytes (large SDP); strip ICE candidates and unused codecs before UDP phones | 🟨 the relay rewrites addresses but keeps candidates/codec list | S |
| 14 | Session timers offered by Teams | ✅ relayed / refreshed | — |
| 15 | History-Info, `cause` param for forwarding from Teams | — | O |
| 16 | SIPS URIs not used | ✅ | — |

## Media

| # | Requirement | Status | Pri |
|---|---|---|---|
| 17 | **SRTP** on the Teams leg: `RTP/SAVP`, SDES `AES_CM_128_HMAC_SHA1_80` (`inline:key\|2^31`) | ✅ with `media: inprocess` and `srtp: required` on the Teams trunk, the relay converts RTP ⇄ SRTP for plain-RTP phones (P4.3, [D-016](DECISIONS.md#d-016-the-in-process-engine-terminates-sdes-srtp-per-party)); SRTP phones stay end to end | M |
| 18 | Codecs: G.711, G.722, G.729, SILK (AMR-WB non-bypass) | ✅ G.711/G.722 common with phones; translation between them also on terminated SRTP | — |
| 19 | RTCP: Teams offers `a=rtcp-mux` | 🟨 relay uses separate RTCP ports; mux is declined in the answer, which is allowed | S |
| 20 | Non-bypass: media to Microsoft media processors (52.112.0.0/14, 52.120.0.0/14, ports 3478–3481, 49152–53247) | ✅ outbound UDP allowed; relay ports 10000–20000 open | — |
| 21 | Media bypass (ICE-lite, STUN responses, ICE restart) | ❌ | O (use non-bypass) |
| 22 | Non-audio m-lines rejected with port 0 | ✅ engine leaves unknown streams | — |
| 23 | Don't re-target media mid-call (Teams ignores new address in re-INVITE) | ✅ the relay keeps its ports toward Teams through transfers | — |

## Support boundary

Microsoft supports Direct Routing only with **certified SBCs**. A
non-certified SBC (dart_pabx, or Kamailio/rtpengine) can work, but
Microsoft may decline support cases. The phones behind it are our
responsibility either way.

## Plan to make dart_pabx a working Direct Routing SBC (non-bypass)

1. ✅ **Teams trunk type** (`type: teams`): connection points `sip`,
   `sip2`, `sip3`, the two source subnets; inbound from those subnets is
   the Teams trunk (#3).
2. ✅ **Identity toward Teams**: Contact/From with the FQDN and
   `transport=tls`, `user=phone` (#4, #6), through per-peer `contactFor`
   in `sip_b2bua` (U-037).
3. ✅ **TLS client certificate** on outbound connections, from the TLS
   listener certificate; Teams' certificate is verified (#2).
4. ✅ **OPTIONS keepalive** to each connection point every 60 s; calls go
   to hosts that answer first and fail over on 5xx/timeout (#1, #5).
5. ✅ **REFER toward Teams** left out of `Allow` (#10); handling Teams'
   own REFER is later.
6. ✅ **183 early media** relayed with SDP through the B2BUA and media
   engine (#9).
7. ✅ **SRTP**: `srtp: required` on the Teams trunk with
   `media: inprocess`; the relay terminates SRTP toward Teams (P4.3,
   #17).
8. **SDP trimming** toward phones: drop `a=candidate`, unused codecs
   (#13).
9. ✅ Firewall: 5061/tcp and the RTP range open (see
   [setup §4](TEAMS-SETUP.md#4-firewall)); restricting 5061 to
   Microsoft's ranges is optional.

Steps 1–7, the minimum for two-way calls plus early media, are done and tested
against a simulated Teams proxy (`pabx_server/test/teams_trunk_test.dart`:
TLS with client certificate, FQDN Contact, OPTIONS, inbound from a source
subnet without a digest challenge, no REFER in `Allow`, an outbound call
with `user=phone` whose 183 SDP reaches the phone before the 200). 8
(SDP trimming) and handling Teams' own REFER remain.

A reference deployment is paired with a real tenant: the PBX verifies
Teams' certificates (with `deploy/teams-roots.pem`), holds TLS
connections both ways with `sip`, `sip2` and `sip3`, and all three
answer its OPTIONS; the Teams admin center shows TLS connectivity and
SIP OPTIONS *Active*. First real calls are next, with placeholder test
numbers until the numbering plan is set.

## Configuration

See [TEAMS-SETUP.md §5](TEAMS-SETUP.md#5-pbx-configuration) for the PBX
configuration and what `type: teams` sets.
