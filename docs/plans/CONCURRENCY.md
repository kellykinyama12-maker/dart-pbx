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

### C4. Signalling offload (only if C0 shows the need)

The parts of signalling that parallelise without shared state:

- **Parse and guard in transport isolates.** Each listener's isolate
  receives, parses, applies the scanner guard and rate limits, and
  forwards parsed messages to the call-control isolate. Scanner floods
  then cost the transport isolate, not call control. UDP can be spread
  with `reusePort` across several transport isolates on Linux.
- **Side services in their own isolates:** CDR writing and webhooks,
  the SIP trace and REST server, TLS handshakes for the trace.
- Call control (dialogs, registrar, routing) stays in one isolate. If
  it ever saturates, the next step is C5, not shared-state threading.
- **Exit:** 1 000 registered devices re-registering every 60 s plus 50
  call attempts per second on a 4-core VM with signalling p99 under
  50 ms.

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
| C4 Signalling offload | Large | C0 data showing need |
| C5 Multi-process, HA | Large | P7 SQL store, REST interface |

C0 and C1 are worth doing soon: C1 isolates audio from signalling
bursts even on today's single-core server. C2 onward waits for a
deployment that needs more than one core.
