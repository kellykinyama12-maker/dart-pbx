# Plans (dev branch)

Forward-looking plans that extend the [ROADMAP](../../ROADMAP.md). Each
is a proposal to discuss and refine on the `dev` branch before work
starts; when a plan is accepted, its stages become roadmap items with
the usual status markers.

| Plan | Question it answers |
|---|---|
| [ASTERISK-COMPARISON.md](ASTERISK-COMPARISON.md) | How does dart_pabx compare with Asterisk, and in what order do we close the gaps? |
| [CONCURRENCY.md](CONCURRENCY.md) | How do we go from one isolate to many cores, several processes and HA? |
| [ARI.md](ARI.md) | How do other programs watch, provision and control the PBX (REST + events, ARI-style), and how do we write our own call apps, including Asterisk-style apps, on that API? |
| [SIP-OVER-QUIC.md](SIP-OVER-QUIC.md) | Should we carry SIP (and media) over QUIC, and how? |
| [MULTITENANCY.md](MULTITENANCY.md) | How does one process serve many customers, each with its own domain, extensions, dial plan, numbers and Teams tenant? |

## Other tracks

Smaller items the plans above refer to, kept here so nothing is lost:

| Track | Summary | Roadmap |
|---|---|---|
| Teams production | First real calls, Teams REFER, SDP trimming | Teams |
| Carrier trunks | Trunk REGISTER, answering a carrier's 401/407 (U-020), one real carrier | P1 exit |
| Media termination | Player, recorder, tones, RFC 4733 DTMF, jitter buffer | P4 |
| Applications | Voicemail + MWI, IVR, recording, conference, queues, music on hold | P6 |
| Observability | `/metrics` (Prometheus), health endpoint, HEP3 export to Homer, per-call MOS/jitter/loss | P7 |
| In-process rate limiting | `sip_guard` limits per source before fail2ban acts | P8 |
| WebRTC endpoints | DTLS-SRTP, ICE-lite, Opus (U-003–U-006, U-015) | P3 |
| STIR/SHAKEN | Sign and verify caller identity where carriers require it | P8 |
| SQL store, multi-tenancy | SQLite/Postgres, tenants ([MULTITENANCY.md](MULTITENANCY.md)), phone provisioning | P7 |

## Proposed order

```text
 now ──────────────────────────────────────────────────────────────────────► later
 Teams production ─ Carrier trunks ─ Media termination (P4) ─ Applications (P6)
        │                                   │
        ├─ ARI A0 (events) ─ A1 (read) ─ A2 (call control) ─ A3 (Stasis) ─ A4 (media apps) ─ A5/A6 (queues, conf, voicemail)
        │
        └─ Concurrency C0 (metrics) ─ C1 (media isolate) ─ C2/C3 (workers, batched I/O) ─ C4/C5 (scale, HA)

 WebRTC (P3), STIR/SHAKEN, SQL store: alongside, as deployments need them
 SIP over QUIC: Q0 spike only when a mobile client needs it
```

**Next three, in parallel with Teams testing:** ARI A0–A1 (live calls and
trunk state without SSH), concurrency C0 (numbers before any
redesign), and carrier trunks (PSTN without Teams).
