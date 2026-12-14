# dart_pabx vs Asterisk: where we stand and the road to parity

Asterisk is the reference open-source PBX: twenty-five years of features,
modules for nearly every telephony protocol, and an ecosystem of tools
built on its interfaces (AMI, AGI, ARI). This document compares
dart_pabx with it area by area, says honestly where we are ahead, level
or behind, and orders the work to close the gaps that matter.

The goal is **not** to clone Asterisk. dart_pabx is one pure-Dart
process, small enough to read, built SBC-first (Teams Direct Routing,
NAT, TLS and SRTP by default). The aim is parity in what a modern
business PBX and SBC needs, and to stay simpler everywhere else.

Status legend: ✅ have it · 🟨 partly · ⬜ not yet · ➖ out of scope

## 1. At a glance

| Area | Asterisk | dart_pabx today | Gap |
|---|---|---|---|
| Language and runtime | C, multi-threaded, loadable modules | Pure Dart, one AOT binary, one isolate | Concurrency: [CONCURRENCY.md](CONCURRENCY.md) |
| SIP stack | PJSIP (`res_pjsip`), mature | dart_sip, in-house | Breadth of RFCs and interop testing |
| Transports | UDP, TCP, TLS, WS, WSS | UDP, TCP, TLS, WS, WSS ✅; SIP over QUIC ✅ and RTP over QUIC ✅ (draft-14; experimental, our clients only) | Ahead |
| NAT handling | `rtp_symmetric`, `force_rport`, `rewrite_contact` options | Always on: replies on the registration flow, relay latches ✅ | Ahead: nothing to configure |
| Teams Direct Routing | Possible with careful manual configuration; not certified | Built in: `type: teams` ✅ (not certified either) | Ahead |
| Security | Manual; fail2ban via its logs; ACLs | Scanner guard + fail2ban jails, trunk trust per transport ✅ | Level; in-process rate limiting ⬜ |
| Media relay | Core bridging, `direct_media` | In-process relay ✅ | Level for audio |
| SRTP | SDES and DTLS | SDES ✅, DTLS ✅ (`media: inprocess`, `srtp: dtls`) | DTLS-SRTP for WebRTC |
| Codecs | G.711, G.722, G.729, GSM, iLBC, Opus (module), many more | G.711 µ/A, G.722 translation ✅; Opus ⬜ | Opus (U-015); G.729 now royalty-free, low priority |
| WebRTC | `res_pjsip` + DTLS + ICE | Signalling over WSS ✅; DTLS-SRTP + ICE-lite ✅ (engine); Chrome/Edge media ✅ (`browser_call_test`: audio, VP8 video), flutter_sip_ua web in Chrome/Edge ✅ (`web_interop_test`), Firefox ⬜ | P3 |
| Video | Pass-through, ConfBridge SFU mode | ➖ (v1 non-goal) | Later: dart-webrtc SFU |
| Call features | Everything | Transfer, forward, DND, waiting, groups, pickup, park, BLF, caller ID ✅ | Music on hold, paging, intercom, follow-me |
| Applications | Voicemail, ConfBridge, Queue, IVR via dialplan, MixMonitor | ⬜ (P6) | **Biggest gap** |
| Media termination | Playback, Record, tones, DTMF, MoH | ⬜ (P4) | Blocks every application |
| Dial plan | `extensions.conf` / AEL / Lua: a programming language | Declarative YAML rules ✅ | Scripting through the REST interface instead |
| External control | AMI (events/actions), AGI/FastAGI, ARI (REST + WebSocket) | SIP trace WebSocket only | [ARI.md](ARI.md) |
| Configuration store | Flat files, Realtime/Sorcery (ODBC, PostgreSQL) | YAML + JSON snapshot | SQL store (P7) |
| Call records | CDR, CEL, many back-ends | CSV + webhook ✅ | CEL-style event log; SQL back-end |
| Observability | CLI, AMI, `res_prometheus`, HEP (`res_hep`) | Journal logs, SIP trace ✅ | Metrics, HEP, health endpoint |
| Carrier trunks | Registration, outbound auth, every carrier quirk | IP-authenticated trunks ✅; registration and outbound digest ⬜ | U-020 |
| STIR/SHAKEN | ✅ | ⬜ | Needed for some regions' carriers |
| Fax (T.38) | ✅ | ➖ | Non-goal |
| Legacy (DAHDI, IAX2, SS7) | ✅ | ➖ | Non-goal |
| HA and scale-out | Third-party (Kamailio in front, Pacemaker, shared DB) | ⬜ | [CONCURRENCY.md](CONCURRENCY.md) §6 |
| Footprint | Larger install, many modules | One 9 MB binary; 17 MB resident on the reference 512 MB VM | Ahead |
| Testing | Testsuite (external) | Unit, loopback, real-softphone interop, real-audio CI ✅ | Ahead in automation; behind in field interop |

## 2. Where dart_pabx is ahead

- **SBC behaviour without configuration.** NAT, symmetric media,
  transport per peer, TLS trunk trust, early media and the Teams
  profile all work out of the box. An Asterisk Direct Routing setup
  needs careful tuning of dozens of PJSIP options.
- **Security by default.** Only HA1 hashes in config, trunks trusted
  only on their own transport, trunk calls can't reach outbound rules
  (no toll fraud through a trunk), a scanner guard feeding fail2ban,
  and an authenticated, redacted live SIP trace.
- **One binary, testable.** Every feature has automated tests, including
  real softphones on every transport pair and real audio.
- **Footprint.** Runs comfortably on the smallest cloud VMs.

## 3. Where Asterisk is far ahead

1. **Applications.** Voicemail, conferences, queues, IVR, recording and
   music on hold. Most businesses need at least voicemail and an
   auto-attendant.
2. **External control.** ARI and AMI let developers build products on
   Asterisk (contact centres, IVR platforms, CRM integrations).
3. **Interop breadth.** Decades of quirks handled for desk phones,
   carriers and SBCs.
4. **Codecs and protocols.** Opus, G.729, T.38, video, legacy telephony.

## 4. The road to parity, in order

Each step lists what it unlocks. Steps 1–3 are the minimum for a
business PBX; 4–6 make dart_pabx a platform.

| # | Step | Existing phase | Unlocks |
|---|---|---|---|
| 1 | **Teams production**: real calls, Teams REFER, SDP trimming | Teams | The current deployment's purpose |
| 2 | **Carrier trunks**: registration, outbound digest (U-020), one real carrier | P1 exit | PSTN without Teams |
| 3 | **Media termination**: player, recorder, tone generator, RFC 4733 DTMF, jitter buffer | P4 | Music on hold, prompts, IVR, voicemail, recording |
| 4 | **REST interface v1**: events, call control, provisioning | P7 | Integrations; replaces AMI/ARI use cases; Asterisk's apps rebuilt on it ([ARI.md](ARI.md)) |
| 5 | **Applications**: voicemail + MWI, IVR / auto-attendant, recording, conference, queues | P6 | Business PBX parity |
| 6 | **Concurrency and scale**: media isolates, metrics, load tests | P2 latency, P8 | Hundreds of calls per server ([CONCURRENCY.md](CONCURRENCY.md)) |
| 7 | **WebRTC endpoints**: DTLS-SRTP, ICE-lite, Opus | P3 | Browser softphones without a gateway |
| 8 | **SQL store, multi-tenancy, provisioning** | P7 | Hosted PBX |
| 9 | **STIR/SHAKEN, HA** | P8 | Carrier requirements, uptime |
| 10 | **Experimental transports**: SIP over QUIC | new | Mobile clients ([SIP-OVER-QUIC.md](SIP-OVER-QUIC.md)) |

## 5. Interface equivalents

How Asterisk's extension points map onto dart_pabx's plan:

| Asterisk | Purpose | dart_pabx equivalent |
|---|---|---|
| `extensions.conf` dialplan | Routing logic | YAML dial plan for routing; REST apps for logic |
| AGI / FastAGI | Script a call from the dialplan | A dial-plan rule handing the call to a REST application |
| AMI | Event stream + actions over TCP | `/events` WebSocket + REST actions |
| ARI (Stasis) | Full call control from an app | REST interface v2 (with media) |
| Realtime / Sorcery | Config in a database | SQL store + provisioning endpoints |
| CEL | Channel event log | The event bus, exposed on `/events` and stored |
| `res_prometheus` | Metrics | `/metrics` endpoint |
| `res_hep` | SIP capture to Homer | HEP3 export next to the SIP trace |

## 6. How we keep score

- This table is reviewed at the end of every phase.
- A feature counts as ✅ only with an automated test and, for anything a
  phone or carrier touches, an interop test with a real client.
- [STATUS.md](../STATUS.md) remains the source of truth for what works.
