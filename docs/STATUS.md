# Status

Snapshot of what dart_pabx does today, how it is verified, and what is
missing. Updated 2026-12-03. Details live in the [phase logs](phases/),
[decisions](DECISIONS.md) and [upstream log](UPSTREAM.md).

## Phases

| Phase | Status | Summary |
|---|---|---|
| [P0](phases/P0.md) Workspace foundations | ✅ | Pub workspace, CI gate, test kit |
| [P1](phases/P1.md) Basic calling MVP | 🟨 | Code complete. Interop checks 1–11 are automated with real flutter_sip_ua phones; 12–15 (restart, trunk out/in, emergency) need a real carrier |
| [P2](phases/P2.md) In-process media engine | 🟨 | Relay, latching, media timeout, codec policy done; latency target (<1 ms added) and RTCP generation open |
| P3 WebRTC endpoints | ⬜ | Not started |
| [P4](phases/P4.md) Media processing | 🟨 | P4.1 G.711 µ-law ↔ A-law ↔ G.722 translation, P4.2 Opus, P4.3 RTP ⇄ SRTP termination and P4.5 DTMF (RFC 4733, INFO, in-band, in-call codes) done; jitter buffer, tones open |
| [P5](phases/P5.md) Call features | 🟨 | P5.1–P5.7 done; P5.8 music on hold waits for PBX media playback (P4) |
| P6 Applications | ⬜ | IVR, voicemail, conference, queues, recording |
| P7 Administration | ⬜ | SQL store, REST/WebSocket admin API, provisioning |
| P8 Hardening and scale | ⬜ | Interop matrix, load, security, HA |

## What works

**Signalling**
- One SIP socket per listener; UDP, TCP, TLS, WS and WSS at once
  ([D-009](DECISIONS.md#d-009-every-sip-transport-on-one-logical-transport)).
  Calls reach phones over the flow they registered on (NAT, WebSocket).
- Registrar with digest auth; the digest user must own the AOR; device
  limits per extension.
- B2BUA call control: forking, hunts, ring timeouts, CANCEL, hold,
  re-INVITE/UPDATE relay, session refresh.

**Routing** (`pabx_dialplan`, `CallRouter`)
- Extensions, ring groups, outbound rules to trunks (Asterisk-style
  patterns), inbound DIDs, emergency numbers pinned to a trunk.
- Feature codes: `*67` withhold, `*8` group pickup, `**<ext>` directed
  pickup, park slots.

**Call features** (P5)
- Forwarding (always, busy, no answer, unreachable), DND, call waiting.
- Ring groups: ring-all, sequential, round-robin, overflow.
- Blind and attended transfer (REFER, Replaces), terminated in the PBX.
- Call pickup (group, directed); park, retrieve, ring-back on timeout.
- Caller ID: P-Asserted-Identity and `Privacy: id` to trunks, per
  extension DID, withholding, E.164 normalisation of carrier CLI.
- Busy lamp fields (RFC 4235) for extensions and park slots.
- Call detail records: CSV file, JSON webhook with retries, log line.

**Media**
- `media: direct` (phones talk to each other), `rtpengine` (external),
  or `inprocess` (the PBX relays RTP itself).
- SDES-SRTP per extension and trunk (`off | optional | required`): end
  to end when both sides allow it; with in-process media the relay
  converts RTP ⇄ SRTP when they differ (Teams Direct Routing needs SRTP)
  ([D-016](DECISIONS.md#d-016-the-in-process-engine-terminates-sdes-srtp-per-party)).
- Codec translation PCMU ↔ PCMA ↔ G.722 in the relay when callers share
  no codec (also on SRTP the relay terminates).
- Media timeout hangs up dead calls.

**Running it**
- YAML config, JSON snapshot store, `dart run pabx_server:pabx_server`.
- SIP scanners and password guessing logged as `guard` lines and banned
  by fail2ban on all ports (`deploy/fail2ban/`).
- Live SIP trace over an authenticated WebSocket (`sipTrace:`, token
  hashes, secrets redacted) and the `pabx_admin:sip_trace` client.
- Linux x64 AOT binary cross-compiled from any host
  (`dart run tool/ci.dart --linux`).

## How it is verified

| Suite | Tests | Runs with |
|---|---|---|
| dart_pabx unit tests (`tool/ci.dart`) | 224 | `dart run tool/ci.dart` (format, analyze `--fatal-infos`, test) |
| dart_pabx unit + loopback tests (`pabx_rtp`, media engine, server, simulated Teams) | 262 | `dart run tool/ci.dart --all` |
| `sip_b2bua` | 71 | `dart test` in dart_sip |
| `sip_event` | 105 | `dart test` in dart_sip |
| flutter_sip_ua | 109 | `flutter test` |
| Real-phone interop ([harness](../interop/flutter_sip_ua/README.md)) | 47 in 9 suites | `flutter test`, and again with `PBX_MEDIA=inprocess` |
| Real-audio probe on Windows | 1 scenario, many modes | `flutter test integration_test/audio_call_test.dart -d windows` |

Interop suites: softphone (P1 checks), transport matrix (every
transport pair), SRTP, forwarding, ring groups, transfer, CDR,
pickup/park/caller ID, BLF.

The audio probe has passed, with ~100 % of frames both ways, in these modes:
- UDP and TLS ↔ WSS
- SRTP required and optional
- hold/resume
- PCMU ↔ PCMA translation
- RTP ⇄ SRTP conversion (`ALICE_SRTP` / `BOB_SRTP`, in-process only),
  also with translation and hold
- blind and attended transfer
- pickup
- park/retrieve

Each mode was run with both direct and in-process media.

Performance (Linux AOT, `relay_perf_test.dart`): 200 concurrent relayed
calls, and 400 translated calls, with 0 loss; the relay adds
~1.2–1.4 ms median.

## Deployment

A reference deployment has run on a small cloud VM since
2026-12-03 (systemd, Let's Encrypt RSA 2048 TLS, UDP/TLS/WSS, in-process
media, fail2ban for SSH). Real-audio calls between NATed clients through
it pass on every transport pair, with and without SRTP. It is paired
with a Microsoft Teams tenant as a Direct Routing SBC (TLS and SIP
OPTIONS *Active*); no Teams calls yet. See [DEPLOY.md](DEPLOY.md) and
[TEAMS-SETUP.md](TEAMS-SETUP.md).

## Known gaps

- **Teams Direct Routing:** the Teams trunk (`type: teams`: source
  subnets, FQDN Contact, TLS client certificate, OPTIONS pings and
  failover, no REFER), SRTP conversion and 183 early media are done and
  tested against a simulated Teams proxy. A reference deployment is
  paired with a real tenant (TLS both ways, OPTIONS answered); real
  calls wait for the numbering plan. Handling Teams' own REFER and SDP
  trimming are open. Setup guide: [TEAMS-SETUP.md](TEAMS-SETUP.md). See
  [TEAMS-DIRECT-ROUTING.md](TEAMS-DIRECT-ROUTING.md).
- **SIP abuse protection:** scanners and password guessers are banned
  by fail2ban from the PBX's `guard` log lines; there is no in-process
  rate limiting yet (`sip_guard`, P8).
- **Trunks:** trunk REGISTER and answering a carrier's 401/407 (U-020)
  are not implemented; no real carrier tested yet (P1 checks 13–15).
- **Hardware phones:** only flutter_sip_ua has been tested. Hold
  interop, BLF lamps and TLS + SRTP on a desk phone are still open.
- **Media termination:** the PBX relays or translates but doesn't
  originate media: no music on hold, tones, IVR prompts, conferences or
  recording yet. Parked callers hear silence.
- **Latency:** the relay adds ~1.3 ms against a <1 ms target (P2).
- **BLF** shows every target of a hunt as ringing, including stages not
  rung yet. Any extension may watch any other.
- **Decline (603)** ends a hunt, so declining doesn't trigger busy
  forwarding (RFC 3261 §16.7); revisit with voicemail.
- **Unfinished calls** at shutdown get no CDR; there is no SQL store
  or admin API yet (P7).
- **One flaky run:** a full in-process harness run had transport-matrix
  timeouts once; they passed alone and in two re-runs.

## Paused here (2026-12-03)

Work is paused after connecting the PBX to Microsoft Teams Direct Routing
and hardening the deployment. Every repository is committed and clean.
dart_pabx is pushed up to `6c6f24e`; the rest is local.

| Repository | Latest commit |
|---|---|
| dart_pabx | `bec74ef` Security: trust TCP/TLS trunks only on their transport; fail2ban for SSH (not pushed) |
| dart_sip | `e8e10a9` sip_b2bua: relay early media (U-038) (not pushed) |
| flutter_sip_ua | `8de79ca` ACK retransmitted final responses to replaced INVITEs (not pushed) |

Since the last pause:
- P5.3–P5.7: CDR, caller ID, pickup/park, BLF.
- Cloud deployment ([DEPLOY.md](DEPLOY.md)), with WAN fixes in dart_sip
  and flutter_sip_ua.
- P4.3: RTP ⇄ SDES-SRTP conversion in the relay (D-016).
- Teams Direct Routing ([TEAMS-SETUP.md](TEAMS-SETUP.md)): `type: teams`
  trunk (source subnets, FQDN Contact, TLS client certificate, OPTIONS
  pings with failover, no REFER), per-peer Contact/Allow and early media
  in dart_sip (U-037, U-038), `tlsTrustedCertificates` with
  `deploy/teams-roots.pem`, RSA 2048 Let's Encrypt certificate.
- Security: TCP/TLS trunks trusted only on their own transport; fail2ban
  for SSH in `setup.sh`.

State of the reference deployment:
- Paired with a Teams tenant. The admin center shows TLS connectivity
  and SIP OPTIONS *Active*; the overall status stays *Inactive* until
  calls flow.
- Placeholder test numbers route Teams to extensions 100–102, which use
  them as caller IDs.
- fail2ban guards SSH; root password login is still enabled by choice.

To resume:
1. Check everything is green:
   ```bash
   cd dart_pabx
   dart pub get && dart run tool/ci.dart --all  # unit + loopback gate
   cd interop/flutter_sip_ua && flutter test    # real phones (47 tests)
   PBX_MEDIA=inprocess flutter test             # same, PBX relays media
   ```
2. First real Teams calls ([TEAMS-SETUP.md §7](TEAMS-SETUP.md#7-verify)).
   The tenant side needs:
   - a Direct Routing number for the test user
     (`Set-CsPhoneNumberAssignment … -PhoneNumberType DirectRouting`);
   - a voice route pattern that covers the extensions' numbers.

   Then: Teams → extension 100, extension 100 → the Teams user. Check
   audio, hold, and hang-up from both sides. Replace the placeholder
   numbers with the real numbering plan.

In flutter_sip_ua, `flutter` commands rewrite `analysis_options.yaml` and
the generated plugin files; revert them before committing
(`git checkout -- analysis_options.yaml linux macos windows`). Keep
company names, host names and addresses out of the public repository:
docs use `sbc.example.com` and `203.0.113.10`.

## Next candidates

1. Teams: first real calls, then handling Teams' REFER and SDP trimming
   ([TEAMS-DIRECT-ROUTING.md](TEAMS-DIRECT-ROUTING.md)).
2. P1 exit with a real carrier: trunk registration and outbound digest
   (U-020), checks 12–15.
3. P4 media termination: a player (music on hold, tones). Unblocks P5.8
   and P6 (DTMF events are done, P4.5).
4. P8 `sip_guard`: in-process rate limiting (banning is done by fail2ban).
5. P2 latency: relay across isolates or batched socket I/O.
6. P7 admin API and SQL store.
7. P3 WebRTC endpoints.

## Repositories touched

dart_pabx is pushed to `origin/main` up to `6c6f24e`; the other
repositories' commits are local. See [UPSTREAM.md](UPSTREAM.md) for every
upstream commit with its `U-NNN` item.

| Repository | Role |
|---|---|
| dart_pabx | The PBX |
| dart_sip | SIP stack: B2BUA (hunts, transfer, pickup, park, identity headers, per-peer Contact/Allow, early media), transport, registrar, `sip_event` dialog-info |
| flutter_sip_ua | Reference client: SRTP, transfer, BLF, media fixes |
| dart-webrtc | Module consolidation (P0); WebRTC work starts in P3 |
