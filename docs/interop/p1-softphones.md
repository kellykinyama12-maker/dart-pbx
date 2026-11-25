# P1 interop checklist: two softphones and a trunk

Manual exit check for P1 (see [../phases/P1.md](../phases/P1.md), item
P1.9). Run it on one LAN. Record the date, versions and results at the
bottom.

## Automated part

Checks 1–11 run automatically for signalling with the real
[`flutter_sip_ua`](../../../flutter_sip_ua) client against the real
server:

```bash
dart run tool/ci.dart --interop      # needs the Flutter SDK
```

See [interop/flutter_sip_ua](../../interop/flutter_sip_ua/README.md).
That suite proves registration, every call outcome, multi-device ringing
and hold signalling. It cannot prove **audio** (there is no microphone
under `flutter test`), behaviour on real devices or other vendors'
phones, the trunk, or the rtpengine pass. Those still need the manual
run below. A good manual pair is the `flutter_sip_ua` app itself
(`flutter run -d windows`, account `sip:<PBX IP>:5060`) plus one other
softphone.

## Setup

1. Copy `packages/pabx_server/example/pabx.yaml` to `pabx.yaml`:
   - set `advertiseAddress` to the PBX machine's LAN IP;
   - keep `media: direct` for the first pass.
2. Start the server from the workspace root:
   ```bash
   dart run pabx_server:pabx_server --config pabx.yaml
   ```
   Expected: a `warn` line per plaintext password (copy the suggested
   `ha1:` values into the file) and `listening on udp://0.0.0.0:5060`.
3. Softphone A (e.g. **Linphone**): account `alice`, password from the
   config, domain `pbx.lan`, proxy `<PBX IP>:5060`, transport UDP, codec
   PCMU/PCMA enabled.
4. Softphone B (e.g. **MicroSIP** or **Zoiper**) on another machine:
   account `bob`, same settings.

## Checks

| # | Action | Expected | Result |
|---|---|---|---|
| 1 | Both phones register | Phones show "registered"; server logs `registered 100 …` and `registered 101 …` | |
| 2 | Wrong password on phone B | Registration fails (401); no `registered` log line | |
| 3 | A dials `101`, B answers | Two-way audio; logs `started`, `answered` | |
| 4 | A hangs up | B's call ends; log `ended: answered` | |
| 5 | B dials `100`, A answers, **B** hangs up | Audio both ways; A's call ends | |
| 6 | A dials `101`, B rejects/busy | A hears busy; log `ended: busy (486)` | |
| 7 | A dials `101`, nobody answers | After `ringTimeoutSeconds`, A gets "unavailable"; log `ended: noAnswer (480)` | |
| 8 | A dials `101`, A cancels while ringing | B stops ringing; log `ended: cancelled (487)` | |
| 9 | Second device registers as `bob`, A dials `101` | Both bob devices ring; answering one stops the other | |
| 10 | A dials `102` (not configured) | A gets "not found"; log `ended: rejected (404)` | |
| 11 | Hold / resume from A during a call | Audio pauses and resumes (re-INVITE relayed) | |
| 12 | Restart the server | Extensions persist (snapshot); phones re-register on their next refresh | |

### Trunk (real carrier or SIPp)

Point the `carrier` trunk at a carrier that authenticates by IP, or at
SIPp on another machine (`sipp -sn uas -p 5060`). Carriers that
challenge with digest need U-020 first.

| # | Action | Expected | Result |
|---|---|---|---|
| 13 | A dials a national number `0…` | INVITE to the trunk with `sip:+260…@<trunk>` and From `+260211000000` | |
| 14 | Inbound call to the DID | Extension 100 rings | |
| 15 | A dials `112` | INVITE goes to the trunk unchanged | |

### Second pass: `media: rtpengine`

Run an rtpengine-compatible engine, set `media: rtpengine` and
`rtpengineUrl`, restart, and repeat checks 3–8. Expected: SDP in the
phones' traces shows the engine's address, audio still flows both ways,
and the engine has no leftover sessions after each call (teardown on
`CallEnded`).

## Known P1 limits (not failures)

- Devices are reached over the flow they registered on (U-018), and
  every transport works (U-021). TLS/WSS phones need the PBX
  certificate to be trusted.
- SDES-SRTP works between phones that support it (the PBX passes
  `a=crypto` through); set `srtp: required` on extensions that must
  never fall back to plain RTP.

## Results log

| Date | Server commit | Phones / versions | Passed | Notes |
|---|---|---|---|---|
| 2026-11-25 | dart_pabx (this commit), dart_sip `fadaa23` | flutter_sip_ua `c9277a9` ×3 (automated, loopback UDP) | 1–11 (signalling) | Automated suite; 5 of 5 consecutive runs green. Found and fixed U-022…U-025 |
| 2026-11-25 | dart_pabx `22ab0e8`, dart_sip `552f20a` | flutter_sip_ua `b4f05ee` (automated: UDP/TCP/TLS/WS/WSS matrix; Windows real-audio probe) | 1–11 on all transports; audio | 15/15 tests, 2 runs green. Audio ~95 % of frames UDP, TLS↔WSS, TCP↔WS. Found U-026, U-027 |
| 2026-11-25 | dart_pabx `fa406a9`, dart_sip `552f20a` | flutter_sip_ua `7848dd2` (automated: SRTP policy matrix over TLS; Windows audio probe with `SRTP=required`) | SDES-SRTP | 24/24 harness tests. Encrypted audio TLS↔WSS ~3.7 s of 4 s each way |
| 2026-11-25 | dart_pabx `11216c0`, dart_sip `02ce1b0` | flutter_sip_ua `7848dd2`, `PBX_MEDIA=inprocess` | 1–11 on all transports, SRTP; audio via the PBX relay | 24/24 tests through the in-process engine. Audio probes (UDP; TLS↔WSS + SRTP; hold/resume): 0 packets dropped |
| 2026-11-25 | dart_pabx `af517fd` | flutter_sip_ua `7848dd2`, alice `[pcmu]` / bob `[pcma]`, `media: inprocess` | codec translation; forwarding suite | PT 0 ↔ PT 8 with seq/ts/SSRC kept, ~178 frames each way, 0 dropped; hold/resume OK; 29/29 harness tests in both media modes |
| | | | | |
