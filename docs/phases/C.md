# Concurrency (C) — log

Plan: [docs/plans/CONCURRENCY.md](../plans/CONCURRENCY.md). Branch: `dev`.

## Regression protocol

`dev` is what runs on the reference server: deploy only a commit that
passed the full protocol below.

Every concurrency change must pass, before it is committed:

```bash
dart run tool/ci.dart --full
```

which runs, and stops at the first failure:

| Step | What it guards |
|---|---|
| Format, analyzer (`--fatal-infos`) | Code health |
| Unit tests, every package | Logic |
| Loopback tests | Real sockets: PBX, phones, relay, simulated Teams |
| Interop, `PBX_MEDIA=direct` | 47 tests: real flutter_sip_ua phones, PBX out of the media path |
| Interop, `PBX_MEDIA=inprocess` | The same 47 tests with the PBX relaying media |
| Perf gate (`tool/perf_regress.dart`) | Relay latency and loss against `tool/perf_baseline.json` |

The interop suites fail any test that leaves a call open in the PBX
(`PbxProcess.expectNoOpenCalls`), so state can't leak from one test into
the next. `PBX_SIP_LOG=1` makes failing tests print every SIP message.

The perf gate builds `relay_bench` as a Linux AOT binary (run in WSL on
Windows) and fails a scenario that loses more than 0.1 % of packets or
whose latency exceeds 1.25 × baseline p50 + 0.3 ms or 1.5 × baseline
p99 + 1.5 ms. A failing scenario is re-run twice and the best run counts.
Re-record the baseline only for an intended change, on the machine that
compares (`dart run tool/perf_regress.dart --update`), and say why in the
commit.

**The gate was tested both ways:** it passes unchanged code, and a
deliberate 40 µs of work per packet in `RelayLeg` failed all three
engine scenarios (and not `bare`, which doesn't use that code).

## Baseline (2026-12-10, before any concurrency change)

**Tests:** CI with loopback, 296 tests (14 packages); interop 47/47 in
both media modes, 4 runs out of 4.

**Relay** (`relay_bench`, Linux AOT in WSL2, 16 vCPU; 200 G.711 calls,
20 000 packets/s, 10 s; median of 3 runs; µs):

| Scenario | Loss | p50 | p99 | Loop lag p99 |
|---|---|---|---|---|
| bare `dart:io` relay | 0 | 1570 | 5824 | 5.1 ms |
| engine | 0 | 1928 | 5600 | 5.9 ms |
| engine + 20 000 SIP msg/s parsed on its isolate | 0 | 2240 | 6199 | 6.1 ms |
| transcode (PCMU ⇄ PCMA, every packet) | 0 | 2256 | 6695 | 6.7 ms |

Findings:
- The engine now adds ~0.35 ms over the bare relay at the median (the
  P2 log measured them equal). Not a regression from this work; worth
  profiling in C3.
- The relay alone keeps its event loop busy: loop lag p99 is ~6 ms with
  no SIP load. Parsing SIP is cheap (50 000 INVITEs/s added ~1.3 ms to
  the median in a sweep), so the contention scenario understates real
  signalling cost (transactions, routing, logging); C1's benefit will
  show more on the real server than in this scenario.

## C0 — Instrument 🟨

- ✅ `pabx_metrics`: `LatencyRecorder` (bounded, nearest-rank
  percentiles, exact max) and `LoopLagMonitor` (one-shot 10 ms timers,
  records lateness). 6 tests, including one that detects an 80 ms block.
- ✅ The server logs a `stats` line every minute:
  `loop lag p50 … p99 … max … ms (n …), calls N active, N ringing, N
  relayed, rss N MB`.
- ✅ `relay_bench --load N` (SIP parsing on the relay's isolate) and loop
  lag in every result; `tool/perf_regress.dart` and `ci.dart --perf /
  --full`.
- ✅ Interop isolation: leaked calls fail the test; three leaky tests
  fixed (the cause of a consistent pickup failure, see below);
  `pabx_server --sip-log`.
- ⬜ GC pause measurement; `/metrics` endpoint (with REST R1).
- ✅ Stall diagnosis: stalls logged with their cause; the reference
  server's stalls are host pauses of the shared-CPU VM (below).
- 🟨 Reference server baseline. From 2026-12-10 the reference server
  runs `dev` (deployed only after `ci.dart --full` passes; the previous
  binary is kept as `/opt/pabx/pabx_server.prev` for rollback). First
  `stats` line, idle (1 vCPU, Teams OPTIONS pings and scanners only):
  `loop lag p50 1.0 p90 1.0 p99 1.1 max 26.3 ms, rss 16 MB`. The ~1 ms
  floor is timer granularity, not load; the 26 ms max is worth watching
  (a GC or a burst of scanner traffic). Collect a day of lines before
  C1.

## C1 + C2 — Media worker isolates ✅

`pbx.mediaWorkers` (default `auto`): `media: inprocess` runs on worker
isolates started with the server, like Asterisk's thread pools sized at
start-up. `auto` is one per CPU core but one (left to signalling), 1 to
8; `0` keeps the relay on the main isolate.

- `MediaWorkerPool` implements `RtpengineTransport`, like the single
  engine, so `MediaAnchor` and the B2BUA are unchanged. Each worker runs
  an `InProcessMediaEngine` on its own slice of `rtpPorts`
  (`splitPortRange`: whole RTP/RTCP pairs).
- A call's first offer goes to the worker with the fewest calls; every
  later request for that Call-ID to the same worker. No packet crosses
  isolates; only offer/answer/delete messages do.
- The per-call codec and SRTP policies (from the call router on the main
  isolate) are evaluated when an offer is sent and travel with it.
- Media timeouts come back as events; `/stats` and `/calls` aggregate.
- Workers survive errors (an exception becomes a 500 reply). A worker
  that dies anyway is logged, its calls get 503 and new calls go to the
  others. **Found by testing:** a killed isolate's UDP sockets stay
  bound until garbage collected, so a dead worker's port slice is lost
  until restart; documented on the class.

**Found by the interop suite with workers: a pickup race in dart_sip**
(U-040, `5b24eb2`). With the media rewrite on another isolate, the rung
phone's 487 (its answer to the pickup's CANCEL) reached the hunt before
the pickup's answer was ready, and the caller was answered 487 while the
picker got 200. Latent with any slow media engine (an external
rtpengine, a loaded server). Fixed; regression test holds the rewrite
until after the 487.

**Tests:** `port_split_test` (7), `worker_pool_test` (8, loopback: relay
through a worker, spreading and stickiness, stats, policies across
isolates, timeouts, a dead worker, close), config parsing, engine
selection; the interop suite now runs in-process media both on workers
(`auto`) and on the main isolate (`0`), 47/47 each.

**Results** (`relay_bench`, Linux AOT in WSL2, 16 vCPU, 200 calls,
20 000 packets/s; µs):

| Relay | SIP load on the main isolate | p50 | p99 |
|---|---|---|---|
| main isolate | 20 000 msg/s | 2359 | 7933 |
| 1 worker | 20 000 msg/s | 2060 | 6139 |
| **4 workers** | 20 000 msg/s | **969** | **3034** |
| main isolate | 50 000 msg/s | 3516 | 11471 |
| **4 workers** | 50 000 msg/s | **916** | **3410** |

With 4 workers the relay's median is below 1 ms for the first time (the
open P2 target), and signalling load no longer moves it. The perf gate
gained `pool4` and `pool4+sip20k` (`perf_regress.dart --add` records
new scenarios without touching existing baselines).

On the 1-vCPU reference server `auto` is 1 worker: media is off the
signalling loop, but shares the one core. Deployed 2026-12-10 (`media
relayed on 1 worker isolate (1 CPUs)`); the remote smoke test passed
through it with real audio: TLS ⇄ WSS with SRTP required, and UDP ⇄ UDP
(both sides heard 3–3.6 s of a ~4 s call; relay counters 0 dropped).

### The reference server's stalls are the VM, not the PBX

The first day of `stats` lines (idle: no calls) showed the event loop
more than 20 ms late in 113 of 156 minutes, up to 179 ms. To find out
why, the PBX now classifies each stall from Linux scheduler statistics
(`/proc/self/task/*/schedstat`): busy on the CPU (our code, GC),
waiting for the CPU (other processes), or neither.

1. **All stalls were "blocked".** During each 20–50 ms stall the PBX
   was on the CPU for 1–2 ms and waited for it under 3 ms; the PBX uses
   ~2 % CPU overall. Not our code, not GC, not other processes.
2. **A Python sleep loop on the same server stalls at the same
   moments.** Over 10 minutes, all 8 PBX stalls coincided with a Python
   stall within 1 ms, of the same size (e.g. 08:10:20.68: PBX 49.7 ms,
   Python 49.5 ms; 08:05:16.78: 27.0 vs 26.9 ms).

**Conclusion:** the hypervisor pauses the whole shared-CPU VM (1 vCPU,
"DO-Regular") a few times a minute for 10–50 ms. Nothing inside the VM
runs then, so no change to dart_pabx can help, and C1 (a media isolate)
would not help on this server. Phone and Teams jitter buffers absorb
most such pauses; the longest may cause a brief audio glitch.

**Action:** run production on dedicated vCPUs (DigitalOcean General
Purpose or CPU-Optimized), then repeat this test (PBX stall lines next
to a Python sleep loop) to confirm. Concurrency work continues on the
benchmark (where it does matter), with C1's server measurements taken on
a dedicated-CPU host.

The stall classifier costs little: one scheduler sample is ~170 µs on
this server, so it samples every 10th tick (and at each stall), ~0.2 %
of a core.

### Found on the way: interop test isolation

`pickup_park_interop_test` failed on every run at the start of this
work. A test hung up a ringing call and `tearDown` stopped the phones at
once; the CANCEL lost the race, the call kept ringing in the shared PBX
for 30 s, and the next test's `*8` picked up that stale call instead of
its own (the PBX's "duplicate transaction key" error was it still
cancelling toward the dead phone). Earlier code was just slow enough to
hide it. Fixed by the open-call check, which also found two tests that
left answered calls up; with direct media those never end.
