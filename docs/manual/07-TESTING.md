# 7. 🧪 Testing

dart_pabx is tested at six levels, from pure logic in milliseconds to
real calls with Teams. This chapter shows what each level covers, how to
run it, and ends with an acceptance checklist to sign off a deployment.

```text
 fast, automatic ◄──────────────────────────────────────────────► slow, needs people
 1 unit + analyze   2 loopback   3 interop   4 real audio   5 remote smoke   6 acceptance
   tool/ci.dart       --all       --interop    -d windows    against server   by hand + Teams
```

## 1️⃣ Unit tests and static checks

```bash
$ dart run tool/ci.dart
```

Checks formatting, runs the analyzer with all lints (`--fatal-infos`),
and runs every package's tests tagged `unit`. These cover the dial plan,
config parsing, the call router on a virtual network, SDP rewriting,
SRTP, codec translation, call records, the SIP trace, the scanner guard,
and more. They take about a minute and need no network. **Run them
before every commit and every deployment.**

To run one package or one file while working on it:

```bash
$ cd packages/pabx_dialplan && dart test
$ cd packages/pabx_server && dart test test/server_config_test.dart
```

## 2️⃣ Loopback tests

```bash
$ dart run tool/ci.dart --all
```

Adds tests tagged `loopback`: a real `pabx_server` on 127.0.0.1 with
virtual phones over real sockets on every transport, the media engine
relaying real UDP, and a simulated Teams (TLS with test certificates,
FQDN Contact checks, 183 early media). `--all` also runs the relay
benchmark. Windows may ask to allow network access the first time.

### The full regression protocol

```bash
$ dart run tool/ci.dart --full
```

Runs everything below in one go and stops at the first failure: format,
analyzer, unit and loopback tests, both interop suites (direct and
in-process media), and the relay performance gate. Run it before every
change to call handling, media or concurrency.

**Performance gate** (`dart run tool/perf_regress.dart`, also
`ci.dart --perf`): builds the relay benchmark for Linux (run in WSL on
Windows), runs four scenarios of 200 concurrent calls, and fails if
packets are lost or latency grows past the tolerance against
`tool/perf_baseline.json`. Baselines are per machine: record one with
`--update` on the machine you compare on.

## 3️⃣ Interop with real softphones

Requires the Flutter SDK.

```bash
$ dart run tool/ci.dart --interop
# or
$ cd interop/flutter_sip_ua && flutter test
$ PBX_MEDIA=inprocess flutter test               # PowerShell: $env:PBX_MEDIA='inprocess'; flutter test
```

Starts a real PBX process and drives real
[flutter_sip_ua](https://github.com/KellyKinyama/flutter_sip_ua)
softphones against it. The suites cover registration and calls, every
pair of transports, SRTP in each mode, forwarding, ring groups,
transfers, pickup and park, busy lamps, and CDRs. On a failure, each
phone's full SIP log is printed with the test; add `PBX_SIP_LOG=1` to
also print every SIP message the PBX sent and received. A test also
fails if it leaves a call open in the PBX, so no state leaks into the
next test.

## 4️⃣ Real audio on Windows

Microphone and speakers, two phones in one app, on Windows:

```bash
$ cd interop/flutter_sip_ua
$ flutter test integration_test/audio_call_test.dart -d windows \
    --dart-define=TALK_SECONDS=20 --dart-define=MEDIA=inprocess \
    --dart-define=ALICE_TRANSPORT=tls --dart-define=BOB_TRANSPORT=wss --dart-define=SRTP=required
```

Each side must receive at least 75 % of the expected audio frames.
Variations:

| Define | Tests |
|---|---|
| `ALICE_CODECS=pcmu`, `BOB_CODECS=pcma` | Codec translation in the relay |
| `HOLD=true` | Hold and resume |
| `TRANSFER=blind` or `attended`, `park`, `pickup` | Transfers, park and pickup with audio afterwards |

## 5️⃣ Remote smoke test against the deployment

Two real softphones on your PC register to the **deployed** SBC over the
internet and call each other with real audio. Run it after every
deployment:

```bash
$ cd interop/flutter_sip_ua
$ flutter test integration_test/remote_call_test.dart -d windows \
    --dart-define=DOMAIN=sbc.example.com \
    --dart-define=A_USER=ext100 --dart-define=A_PASS=... \
    --dart-define=B_USER=ext101 --dart-define=B_PASS=... --dart-define=B_NUMBER=101 \
    --dart-define=A_TRANSPORT=tls --dart-define=B_TRANSPORT=wss --dart-define=SRTP=required
```

Passwords come from `/etc/pabx/credentials.txt`. Repeat with
`A_TRANSPORT=udp` and `B_TRANSPORT=udp`. Watch the server at the same
time:

```bash
# journalctl -u pabx -f -o cat | grep -E 'event|media|cdr'
```

A good run shows `registered` for both phones, `started`, `answered`,
`ended`, a `media` line with `dropped 0`, and a `cdr` line.

## 6️⃣ Acceptance checklist

Work through this list for every new deployment and after significant
changes. Record pass or fail, with the time and Call-ID (from the live
trace) for any failure.

**Platform**

| # | Check | How | Pass |
|---|---|---|---|
| P1 | Service running and enabled | `systemctl is-active pabx`, `systemctl is-enabled pabx` | ☐ |
| P2 | Listeners up | `ss -lntup \| grep pabx_server` shows 5060/udp, 5061/tcp, 443/tcp | ☐ |
| P3 | Certificate valid, RSA 2048, ISRG Root X1 | [Chapter 5, step 1](05-TEAMS-DIRECT-ROUTING.md) | ☐ |
| P4 | Renewal works | `certbot renew --dry-run` | ☐ |
| P5 | Survives a restart | `systemctl restart pabx`; phones re-register within their interval | ☐ |
| P6 | Survives a reboot | `reboot`; the service comes back on its own | ☐ |
| P7 | No crashes | `journalctl -u pabx --since today \| grep -c 'Unhandled exception'` is 0 | ☐ |

**Phones**

| # | Check | Pass |
|---|---|---|
| E1 | Register over UDP, TLS and WSS | ☐ |
| E2 | Wrong password is refused (401) | ☐ |
| E3 | Extension to extension: rings, answers, audio both ways, hangs up from either side | ☐ |
| E4 | Phone behind NAT (mobile hotspot): calls with audio both ways | ☐ |
| E5 | UDP phone to TLS phone with `srtp: required`: audio (relay converts) | ☐ |
| E6 | Hold and resume | ☐ |
| E7 | Blind and attended transfer | ☐ |
| E8 | Ring group: every member rings; first to answer wins | ☐ |
| E9 | Pickup `*8`, directed pickup `**101`, park and retrieve | ☐ |
| E10 | Forward on busy and no answer | ☐ |
| E11 | Unknown number gets 404 | ☐ |
| E12 | A CDR line for every call above | ☐ |

**Teams** (after [chapter 5](05-TEAMS-DIRECT-ROUTING.md))

| # | Check | Pass |
|---|---|---|
| T1 | Admin center: TLS connectivity and SIP OPTIONS *Active* | ☐ |
| T2 | Extension → Teams user: rings, correct caller ID, audio both ways | ☐ |
| T3 | Teams user → extension: rings, correct caller ID, audio both ways | ☐ |
| T4 | Ringback heard while Teams rings (early media) | ☐ |
| T5 | Hold and resume from both sides | ☐ |
| T6 | Hang up from both sides | ☐ |
| T7 | Transfer by the Teams user, and by the extension | ☐ |
| T8 | Failover: with `sip.pstnhub.microsoft.com` unreachable, calls go via `sip2` | ☐ |
| T9 | A 30-minute call stays up with audio | ☐ |

**Security and monitoring**

| # | Check | Pass |
|---|---|---|
| S1 | `fail2ban-client status` lists four jails; `pabx-scan` has bans | ☐ |
| S2 | Office addresses in `ignoreip` | ☐ |
| S3 | Live SIP trace: a wrong token gets 401; a valid one streams | ☐ |
| S4 | SIP trace shows `inline:<redacted>` instead of SRTP keys | ☐ |
| S5 | Config holds only HA1s; `credentials.txt` is mode 0600 | ☐ |

## 🧪 Exercise

Run the remote smoke test (level 5) with the live SIP trace open in a
second terminal, filtered on extension 101:

```bash
$ SIP_TRACE_TOKEN=... dart run pabx_admin:sip_trace wss://sbc.example.com:8089 --match 101
```

Find the INVITE that arrives from phone A, the INVITE the PBX sends to
phone B, and their different Call-IDs. That is the B2BUA from
[chapter 0](00-CONCEPTS.md) at work.

## ✅ Checkpoint

- `dart run tool/ci.dart --all` passes on your PC.
- The remote smoke test passes against your server.
- The acceptance checklist is complete, with every failure recorded and
  explained.

---

[< Security](06-SECURITY.md) | [Next: Monitoring and troubleshooting >](08-MONITORING-AND-TROUBLESHOOTING.md)
