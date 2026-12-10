# Concurrency plan

How dart_pabx moves from one isolate to many, then to several
processes and machines, and how each step is measured.

Progress, the baseline and the regression protocol (`tool/ci.dart
--full`) are logged in [docs/phases/C.md](../phases/C.md).

## 1. Where we are

The whole PBX runs on **one Dart isolate**: SIP transports and parsing,
transactions, the registrar, the B2BUA and call router, the media relay,
CDRs, the SIP trace and the scanner guard. The process has a few OS
threads (4 on the reference server), but those are the VM's I/O and
garbage-collection helpers. All of our code runs on one event loop.

That has been a deliberate simplicity choice, and it holds up well:

| Measure (P2 benchmark, Linux AOT) | Result |
|---|---|
| 200 concurrent G.711 calls relayed (20 000 packets/s) | 0 % loss |
| Latency the relay adds, median | 1.35–1.5 ms (the same as a bare `dart:io` relay) |
| Latency added, p99 | 6.5–55 ms (wide spread, attributed to VM scheduling noise) |
| Footprint on the reference server | 9 MB binary, 17 MB resident |

Limits of one isolate:

1. **One core.** CPU-heavy work (codec translation, later mixing and
   Opus) competes with everything else.
2. **Signalling and media share an event loop.** A burst of SIP (a
   registration storm, a scanner, a large SUBSCRIBE fan-out) delays
   audio packets, and a long garbage collection pauses both.
3. **`dart:io` delivers one event per datagram.** That, not our code,
   is the ~1.2 ms floor measured above.
4. **One process.** A crash or restart drops every call.

The design already prepared for splitting: media packages never import
signalling or domain packages, and the media engine sits behind the
`RtpengineTransport` interface (the same interface as an external
rtpengine), so call control talks to it through offer/answer/delete
messages rather than shared objects.

## 2. Principles

- **Measure first.** No step lands without a benchmark showing it
  helps, and none may make the 1-vCPU deployment slower.
- **Shard by call, not by layer, for media.** A call's packets stay in
  one isolate; no packet crosses isolates.
- **Keep signalling single-threaded until it is the bottleneck.** SIP
  state (dialogs, transactions, registrations) is the hard part to
  share; one isolate can parse and route thousands of messages a second.
- **Message passing only.** Dart isolates share no memory. Messages are
  small control records; bulk data moves with `TransferableTypedData`
  or not at all.
- **Same behaviour at any size.** `workers: 1` must behave exactly like
  today, so tests and small servers are unaffected.

## 3. Stages

### C0. Instrument (first, small) 🟨

- Event-loop lag gauge: schedule a 10 ms timer and record how late it
  fires; log p50/p99 every minute.
- Per-call relay latency and jitter from RTP timestamps; packets per
  second; isolate heap size and GC pauses (`dart:developer` where
  available, else heap sampling).
- Expose them on the future `/metrics` endpoint
  ([REST-INTERFACE.md](REST-INTERFACE.md)) and in a log line.
- **Exit:** a dashboard-ready baseline for the reference server and for
  the 200-call benchmark.

### C1. Media in its own isolate ✅

- Run `InProcessMediaEngine` in a **media isolate**. The main isolate
  keeps a thin `RtpengineTransport` proxy that sends offer, answer,
  delete and query requests over a `SendPort`, and gets replies and
  media-timeout events back.
- The media isolate binds the RTP sockets itself (sockets can't move
  between isolates).
- Codec translation and SRTP move with it, off the signalling loop.
- **Exit:** the interop suites pass with `PBX_MEDIA=inprocess`; a SIP
  registration storm (SIPp, 500 REGISTER/s) during 200 relayed calls no
  longer moves the relay's p99; the 1-vCPU server shows no regression.

### C2. Several media workers ✅

- `pbx.mediaWorkers: N` (default 1; `auto` = cores − 1). Each worker
  owns a slice of `rtpPorts` and a set of calls. New calls go to the
  least-loaded worker; a call never moves.
- Calls needing the same media (conference, recording, music on hold)
  are placed on one worker.
- **Exit:** relayed calls with 50 transcoded scale near-linearly from 1
  to 4 workers on a 4-core VM (benchmark: `relay_bench --workers N`).

### C3. Batched socket I/O

- Inside each worker, replace one-event-per-datagram `RawDatagramSocket`
  reads with batched `recvmmsg` / `sendmmsg` through FFI (Linux), with
  `dart:io` as the fallback on other platforms.
- **Exit:** the relay's added median latency drops below 1 ms (the open
  P2 target), and packets per core at least double.

### C4. Call workers: sharded SIP signalling 🟨 (S1 ✅ S2 ✅)

**Measured first** (C4.0, `benchmark/sip_bench.dart`): one isolate
handles ~400 calls/s (digest-authenticated, ~16 SIP messages each)
cleanly; at 800 calls/s its loop lags ~90 ms at p99 (the 3–4 % failures
first measured were partly a generator bug, see the C log); at 1 200 it
collapses (29 % fail). **Target: 1 000 calls/s on a 4-core server.**

Signalling has shared state that media didn't: registrations, the
store, and **cross-call features**: busy (call waiting off), pickup
(`*8`, `**ext`), park and retrieve, and attended transfer, which joins
two calls inside one B2BUA. Dart isolates share no memory, so the
design keeps a single owner for each piece of state and routes work to
it.

```text
                      ┌─ front (main isolate) ─────────────────────────────────┐
 phones, trunks ─ UDP/TCP/TLS/WSS ─ listeners · guard · trace · demux:         │
                      │   registrar · presence (BLF) · trunk monitor · CDR     │
                      │   media pool · call dispatcher ──┬──────────┬──────────┘
                                                         ▼          ▼
                                              call worker 0 … call worker N-1
                                              (CallRouter + B2BUA for its calls)
```

- **Front** owns every socket and connection, the scanner guard and SIP
  trace, the registrar (bindings), presence, trunk OPTIONS pings, CDRs
  and the media worker pool. Registrations and subscriptions are a small
  share of traffic; calls are the bulk.
- **Call workers** (`pbx.sipWorkers`: a count, `auto` = cores − 1
  between 1 and 8, or 0 = the single isolate, the default until S3)
  each run a `PabxCallEngine` (`CallRouter`, `B2bua`, call events, park
  timers: the same code the single-isolate stack runs) over an isolate
  transport whose `send` goes back to the front. They get a copy of the
  store at start, look registrations up on the front's registrar, get
  trunk host states and resolved addresses pushed, and use the front's
  media engine with the call's codec/SRTP policy attached to each offer
  (activity lives on the worker; `PabxSipStack.codecsFor` reads it).
  Their call events are published on the front's `EventBus`, so CDRs,
  logs and media teardown don't know the difference.
- **Routing at the front** (`callWorkerFor`), only for the calls lane:
  - responses by the worker tag in their top Via branch
    (`z9hG4bKw<k>-…`; every branch a worker creates carries it);
  - requests by the worker tag in their Call-ID (`w<k>.…`; B-leg dialogs:
    Call-IDs the worker creates);
  - any other Call-ID (A legs) by a **stable hash** of it, so a dialog's
    every message (the 407'd INVITE and its authenticated retry, CANCEL,
    ACK, BYE) reaches one worker with no table to keep or expire;
  - everything else (REGISTER, SUBSCRIBE, OPTIONS pings) stays on the
    front's other lanes.

  *Changed from the first design:* a Call-ID → worker pin table needed
  to know when every dialog (including challenged INVITEs that never
  became calls) is dead; hashing needs no state. The calls that must be
  elsewhere are pinned instead (below).
- **Global activity** (S2): each worker owns the activity of its calls
  and reports each changed call as a `CallSnapshot`; the front merges
  them (`MergedActivity`: BLF lamps and park slots read it) and tells
  each worker which extensions are in an answered call *on another
  worker*, so "is 101 in a call?" (call waiting off) stays a local
  lookup. The owner stays authoritative: two pickups racing for one
  call both reach its worker, which picks one.
- **New INVITEs that must meet a call** (S2) are classified at the
  front, synchronously, as the dial plan would read them (feature codes
  after the withhold prefix; the caller from `From`): a pickup or
  directed pickup goes to the worker of the oldest matching ringing
  call, a park retrieve to the worker of the parked call, and any other
  call from an extension (not a PBX trunk extension) to the worker of
  that extension's latest call, so a transferor's consultation call
  meets the first call in one B2BUA. The choice is pinned by Call-ID so
  the challenged INVITE's retry, CANCEL and ACK follow it; pins are
  swept once their call has ended and no message came for 64 s.
  *Changed from the first design:* no handoff between workers (a
  worker would have to give up an INVITE transaction it already
  started); the front decides before any worker sees the INVITE.
- **Round-robin ring groups** (S2) take their next start position from
  the front, so the rotation is shared.

**Stages**, each behind `sipWorkers: 0` until it passes the full
protocol plus the SIP benchmark:

| Stage | Work | Exit |
|---|---|---|
| S1 ✅ | dart_sip: B2BUA takes Call-ID/branch factories (U-041). `PabxCallEngine`; isolate transport, dispatcher, call workers with the store copy, remote locations, trunk states, events and media through the front | Done: interop passes with `sipWorkers` 2 (39 pass; the 8 cross-call tests are skipped until S2); `sip_bench` 1 600 calls/s with 0 failures on 2 or 4 workers (one isolate: 29 % fail at 1 200); perf gate `sip1000cps+w4` |
| S2 ✅ | Call snapshots and merged view; BLF from it; busy pushed to workers; pickup, retrieve and affinity by classifying new INVITEs at the front; shared round-robin | Done: the whole interop suite (47) passes with `sipWorkers` 2 and 4 (7 runs); real-UDP tests force a pickup and a busy across workers (and fail without S2); `sip_bench` unchanged (1 600 calls/s, 0 failures, 4 workers) |
| S3 | Load: 1 000 calls/s on a 4-core server (not just 4 workers on 16 cores); soak; default `sipWorkers: auto` (and what `auto` means on 1–2 cores) | Target met with 0 failures on a 4-vCPU machine |

Known limits:
- A call stays on its worker for life. An attended transfer between
  calls on different workers (both set up at the same instant from
  different devices of one extension, or the consultation call placed
  from a device whose `From` isn't the extension's SIP user) is refused
  (the worker doesn't know the call `Replaces` names) rather than
  bridged across workers.
- Busy and pickup see other workers' calls a moment late (one message
  hop); two calls to a call-waiting-off extension within that moment
  may both ring, as two simultaneous calls could on any PBX.
- Workers copy the store at start: extension, trunk and route changes
  need a restart while `sipWorkers` is above 0.

### C5. Several processes and machines

- **Media nodes.** The media engine already speaks the rtpengine model;
  expose it over the rtpengine NG protocol (or a small HTTP API), so a
  signalling node can drive media nodes on other machines.
- **Active/standby.** Registrations and call state replicated to a
  standby node through the SQL store (P7) plus a shared virtual IP;
  calls in progress survive a signalling failover by re-INVITE.
- **Sharding by tenant** for hosted PBX: one process per tenant group
  behind a SIP load balancer.
- **Exit:** the P8 target: 1 000 devices and 300 concurrent calls (50
  transcoded) on a 4-core VM for 24 hours with no leaks or drops; a
  standby takes over within 30 s.

## 4. Risks

| Risk | Mitigation |
|---|---|
| Message passing cost between isolates | Only per-call control messages cross isolates, never per-packet ones |
| Isolates from `Isolate.spawn` share one heap (an isolate group), so a major GC can still pause media | Measure GC pauses in C0; if they show in audio latency, start media with `Isolate.spawnUri` (its own isolate group and heap) |
| Isolate start-up time | Workers start at boot, not per call |
| Harder debugging across isolates | Each isolate logs with its name; the SIP trace and metrics include worker ids |
| A worker crash takes down its calls | Supervisor restarts it, ends its calls cleanly with CDRs; later, migrate calls by re-INVITE |
| Windows `dart:io` UDP send limits | Linux is the production platform; Windows stays a development target |

## 5. Order and size

| Stage | Size | Depends on |
|---|---|---|
| C0 Instrument | Small | — |
| C1 Media isolate | Medium | C0 |
| C2 Media workers | Medium | C1 |
| C3 Batched I/O (FFI) | Medium | C1 |
| C4 Call workers (sharded signalling) | Large | C0 data (C4.0: one isolate ~400 calls/s) |
| C5 Multi-process, HA | Large | P7 SQL store, REST interface |

C0 and C1 are worth doing soon: C1 isolates audio from signalling
bursts even on today's single-core server. C2 onward waits for a
deployment that needs more than one core.
