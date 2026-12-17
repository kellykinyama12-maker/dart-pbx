# dart_pabx documentation

| Document | Purpose |
|---|---|
| [plans/](plans/README.md) | Proposals: Asterisk comparison and parity order, concurrency (isolates to HA), REST interface (ARI-style), SIP over QUIC |
| [manual/](manual/README.md) | **Training manual**: concepts, building, configuration, deployment, Teams Direct Routing, security, testing, monitoring and troubleshooting, multitenancy, with labs and checklists |
| [manual/09-MULTITENANCY.md](manual/09-MULTITENANCY.md) | Multitenancy: architecture (how traffic finds its tenant, what is scoped), configuration reference, onboarding, limits |
| [REPOSITORIES.md](REPOSITORIES.md) | Links to dart_pabx and the repositories it depends on, and how to clone them side by side |
| [STATUS.md](STATUS.md) | What works today, how it is tested, known gaps, next steps |
| [TEAMS-SETUP.md](TEAMS-SETUP.md) | Connecting dart_pabx to Microsoft Teams as a Direct Routing SBC, step by step: certificate, trust, firewall, PBX and Teams configuration, verification, troubleshooting |
| [TEAMS-DIRECT-ROUTING.md](TEAMS-DIRECT-ROUTING.md) | Microsoft Teams Direct Routing: requirements, gaps, plan |
| [DEPLOY.md](DEPLOY.md) | Cloud deployment (systemd, TLS, firewall), operations, Teams Direct Routing notes |
| [../ROADMAP.md](../ROADMAP.md) | Phases, packages, upstream work, standards targets |
| [DECISIONS.md](DECISIONS.md) | Architecture decision log (why things are the way they are) |
| [UPSTREAM.md](UPSTREAM.md) | Commits made in `dart_sip`, `dart-webrtc` and `flutter_sip_ua` for dart_pabx, with API notes |
| [phases/P0.md](phases/P0.md) | P0 Workspace foundations: plan, log, verification |
| [phases/P1.md](phases/P1.md) | P1 Basic calling MVP: work plan and log |
| [phases/P2.md](phases/P2.md) | P2 In-process media engine: plan, log, benchmarks |
| [phases/P4.md](phases/P4.md) | P4 Media processing: slices, codec translation, benchmarks |
| [phases/P5.md](phases/P5.md) | P5 Call features: forwarding, ring groups, CDR, caller ID, transfer, pickup/park, BLF |
| [phases/C.md](phases/C.md) | Concurrency: regression protocol (`ci.dart --full`), baseline, C0 instrumentation |
| [interop/p1-softphones.md](interop/p1-softphones.md) | P1 exit check; checks 1–11 automated with flutter_sip_ua |

## How we work

1. Each roadmap phase gets a file in `phases/`. It starts as a **plan**
   (work items, design notes, exit criteria) and becomes a **log** as
   items land (what changed, how it was verified, what was deferred).
2. Any choice that constrains later work goes into
   [DECISIONS.md](DECISIONS.md) with a `D-NNN` id, and the phase file
   links to it.
3. Gaps found in sibling repos (`dart_sip`, `dart-webrtc`, …) are added to
   the **Upstream work** table in [ROADMAP.md](../ROADMAP.md#5-upstream-work-required)
   with a `U-NNN` id and the phase that needs them.
4. A phase is closed only when its exit criteria pass via
   `dart run tool/ci.dart` (plus any listed manual checks). The roadmap
   status marker is updated in the same change, and so is
   [STATUS.md](STATUS.md).
