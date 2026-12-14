# ARI for dart_pabx: REST, events and apps

A REST and WebSocket interface, modelled on the Asterisk REST Interface
(ARI), so that programs outside the PBX can watch and control it, and so
that **we write our own call applications** against it. On top of it, a
Dart library of applications that mimic Asterisk's dialplan apps
(`Answer`, `Playback`, `Read`, `Dial`, `Queue`, `VoiceMail`,
`ConfBridge`, ...), written only against the API.

Supersedes the earlier REST-INTERFACE plan (its R1–R4 are folded into
the stages below).

Status legend: ✅ done · 🟨 partly · ⬜ not yet

## 1. What we are building

```text
 your app (Dart, TS, Python...)      pabx_apps (Asterisk-style apps, Dart)
            │                                  │
            │          pabx_ari_client (Dart SDK: REST + events + AriApp)
            │                                  │
            └──────── HTTPS REST + WSS events ─┘
                                │
 ┌─ dart_pabx ──────────────────┴──────────────────────────────────────────┐
 │ pabx_ari: routes, auth, event stream, Stasis controller                  │
 │   channels ── B2BUA legs (dart_sip)      bridges ── media engine         │
 │   playbacks · recordings · DTMF ──────── media termination (pabx_media) │
 │   endpoints · device states ──────────── registrar · BLF · trunks      │
 └──────────────────────────────────────────────────────────────────────────┘
```

Three packages:

| Package | Runs in | What it is |
|---|---|---|
| `pabx_ari` (new) | the PBX | The server: HTTP routes, API keys and roles, the event stream, and the **Stasis controller** that turns API calls into B2BUA and media-engine operations |
| `pabx_ari_client` (new) | anywhere | Pure-Dart client SDK: typed REST calls, the event WebSocket with reconnect and replay, and `AriApp`, a runtime that hands each call to your code as a `Channel` object |
| `pabx_apps` (the existing skeleton, repurposed) | anywhere | Asterisk's applications rebuilt on `pabx_ari_client` only, plus a runner (`pabx_apps --url ... --app ivr`) |

The rule that keeps this honest: **`pabx_apps` uses nothing but the
public API.** Our own voicemail, IVR and queues are ARI applications like
anyone else's, so the API is complete enough for real products by
construction, and every app doubles as an end-to-end test of it.

### How a call reaches an app

As in Asterisk's Stasis model: a dial-plan rule hands a call to a named
application, which must be connected to `/events?app=<name>`:

```yaml
dialplan:
  apps:
    - {pattern: '800', app: main-ivr, args: [day]}
    - {pattern: '*97', app: voicemail-main}
```

The PBX answers nothing by itself. The app gets `StasisStart` with the
channel (caller, dialled number, args), then drives it: answer, play,
collect digits, dial others, bridge, hang up, or `continue` back to the
dial plan. When it leaves the app: `StasisEnd`. Calls can also start in
an app: `POST /channels` originates a channel straight into it.

A Dart app with the client, written like an Asterisk dialplan:

```dart
final app = AriApp(client, 'main-ivr');
app.onCall((call) async {
  await call.answer();
  final digit = await call.background('welcome', maxDigits: 1,
      timeout: const Duration(seconds: 5));
  switch (digit) {
    case '1': await call.dial(['101'], timeout: const Duration(seconds: 20));
    case '2': await call.queue('sales');
    default:  await call.voicemail('100');
  }
});
await app.run();
```

`background`, `dial`, `queue` and `voicemail` are `pabx_apps` functions
(extension methods on `Channel`); everything else is the client.

## 2. API shape

**ARI-shaped, not ARI wire-compatible.** We use ARI's resource names,
event names and the core JSON fields of channels, bridges, playbacks and
recordings, so ARI knowledge, examples and much client code carry over.
We don't copy what only makes sense inside Asterisk (dialplan contexts
and priorities, channel technology drivers, `/asterisk/modules`), and we
document every deviation in the OpenAPI spec. (Open decision, §6.)

| Resource | ARI | dart_pabx |
|---|---|---|
| `/channels` | One leg of a call | One leg: a B2BUA dialog, A or B side, or an originated leg |
| `/bridges` | Legs that hear each other | `mixing` (two legs relayed; more mixed), `holding` (waiting room with music) |
| `/playbacks` | Media being played | Prompts and tones played to a channel or bridge |
| `/recordings` | Live and stored recordings | Recordings of a channel or bridge, WAV |
| `/sounds` | Prompt library | Uploaded prompts, per language |
| `/endpoints` | SIP accounts | Extensions (with devices), trunks (with host states) |
| `/deviceStates` | Busy/idle | BLF states, plus custom states apps set |
| `/mailboxes` | MWI counts | Voicemail counts, pushed to phones (RFC 3842) |
| `/applications` | Stasis apps, subscriptions | Connected apps; subscriptions to endpoints and device states |
| `/events` (WSS) | Event stream | Same, plus PBX events: registrations, trunk changes, CDRs, guard bans |
| `/asterisk` | System | `/system`, `/health`, `/metrics` (Prometheus) |
| *(none)* | Provisioning is files/Realtime | `/config/...`: extensions, trunks, routes, groups, dial plan (§4, P) |

Events keep ARI's names: `StasisStart`, `StasisEnd`, `ChannelCreated`,
`ChannelStateChange`, `ChannelDtmfReceived`, `ChannelHangupRequest`,
`ChannelDestroyed`, `ChannelEnteredBridge`, `ChannelLeftBridge`,
`BridgeCreated`, `BridgeDestroyed`, `PlaybackStarted`,
`PlaybackFinished`, `RecordingStarted`, `RecordingFinished`, `Dial`,
`DeviceStateChanged`, `EndpointStateChange`. Ours added:
`DeviceRegistered`, `DeviceUnregistered`, `TrunkHostChanged`,
`CallRecord` (CDR), `GuardBan`.

Across the API:

- **Base URL** `https://<host>:8088/ari/` (`api:` config section; port
  configurable), JSON, errors as RFC 9457 `application/problem+json`.
- **Auth:** API keys stored as SHA-256 hashes (as the SIP trace tokens
  are), `Authorization: Bearer`, with roles: `read`, `events`, `calls`,
  `apps:<name>` (may register that app), `provision`, `admin`. Every
  write is audit-logged. Bad keys feed the existing fail2ban jail.
- **Events:** each has a sequence number; a client that reconnects with
  `?since=<seq>` replays from a bounded buffer, so a short network drop
  loses nothing. An app that is not connected when a call arrives:
  the call follows the rule's `fallback` target (or gets 480).
- **Spec first:** `docs/api/openapi.yaml` is written before each
  endpoint; CI checks the server against it, and the Dart client's
  models are checked against it too.
- **Call workers:** channels live on call workers (`pbx.sipWorkers`,
  [CONCURRENCY.md](CONCURRENCY.md) C4); the API runs on the main
  isolate and forwards each command to the owning worker, as
  `CallWorkerPool.hangup` does today.

## 3. The apps: Asterisk's applications, through ARI

`pabx_apps` reimplements the Asterisk applications people actually
build PBXs with. Each is an async Dart function on a `Channel` (or
bridge) using only `pabx_ari_client`; Asterisk's dialplan control flow
(`Goto`, `GotoIf`, `Gosub`, variables) is just Dart.

| Asterisk app | `pabx_apps` | Needs (stage) |
|---|---|---|
| `Answer`, `Hangup`, `Wait`, `Ringing`, `Progress` | `answer()`, `hangup(cause)`, `wait(d)`, `ring()`, `progress()` | A3 |
| `Dial` (with timeout, `r`, `m` options, multiple targets) | `dial(targets, timeout:, music:)` | A3 (`music:` A5) |
| `Transfer`, `Redirect` | `transfer(to)`, `continueInDialplan(to)` | A3 |
| `Playback`, `ControlPlayback` | `playback(sound)`, `controlPlayback(...)` | A4 |
| `Background`, `WaitExten` | `background(sounds, maxDigits:, timeout:)` | A4 |
| `Read` | `read(prompt, maxDigits:, timeout:, terminator:)` | A4 |
| `SayDigits`, `SayNumber`, `SayAlpha` | `sayDigits(d)`, `sayNumber(n)`, `sayAlpha(s)` | A4 |
| `SendDTMF` | `sendDtmf(digits)` | A4 |
| `Record` | `record(name, maxDuration:, silence:, beep:)` | A4 |
| `Echo`, `Milliwatt` | `echo()`, `milliwatt()` (line tests) | A4 |
| `MusicOnHold`, `StartMusicOnHold` | `musicOnHold(cls)` | A4 |
| `ConfBridge` | `confBridge(name, pin:, admin:)` with mute, kick, talker events | A5 |
| `Queue`, `AddQueueMember`, `RemoveQueueMember`, `PauseQueueMember` | `queue(name)`, agents API; strategies ring-all, round-robin, longest-idle; position announcements; wrap-up | A5 |
| `MixMonitor`, `StopMixMonitor` | `mixMonitor(file)` (records a bridge) | A5 |
| `ChanSpy` (listen, whisper, barge) | `spy(target, mode:)` | A5 (snoop) |
| `Page` | `page(extensions)` (one-way to many, auto-answer) | A5 |
| `VoiceMail`, `VoiceMailMain`, `MailboxExists` | `voicemail(box)`, `voicemailMain()`; greetings, PIN menu, MWI, email | A6 |
| `Directory` | `directory()` (dial by name) | A6 |
| IVR menus (`extensions.conf` contexts) | `Ivr.fromYaml(...)`: menu trees as data, time conditions, holidays | A6 |

Not planned: fax (`ReceiveFax`, T.38), `AGI` (ARI replaces it),
`DISA`, `Festival` (TTS can come from an external app via A7's media
streams).

## 4. Stages

Each stage: OpenAPI first, server, client, at least one app or example
using it, and tests at every level (§5). Sizes: S < 1 week, M 1–3, L > 3.

### A0. Foundations (M) ✅

- `pabx_ari`: HTTPS server (the guarded server from `pabx_admin`),
  `api:` config, API keys and roles, audit log, problem details, rate
  limits, fail2ban on bad keys.
- `/system`, `/health`, `/metrics`.
- `/events`: the EventBus (registrations, calls, trunks, CDRs, guard)
  with sequence numbers, replay (`since`) and subscriptions.
- `pabx_ari_client`: transport, auth, events with reconnect/replay.
- **Exit:** a CLI (`ari_events`) tails live events from the reference
  server; a reconnect after a dropped connection loses no event.
- **Done:** `pabx_ari` (server), `pabx_ari_client` (client, `ari_events`),
  `docs/api/openapi.yaml` with a contract test (every event the server
  can send is checked against its schema; the test fails on drift either
  way), the `pabx-ari` fail2ban jail, `-DPABX_VERSION` builds. Tests:
  keys, roles, lockout, rate limit, problem details, metrics, filtering,
  replay, `EventsLost` (buffer overrun and PBX restart), a client riding
  out a server restart with no event lost or repeated, and the real
  executable over loopback. Found on the way: a client disconnecting
  while an event was sent made the send throw back into the PBX's event
  path; guarded and covered by the restart test.
- **Verified on the reference server** (2026-12-10, `2bd4aa4`): `/health`,
  `/system`, `/metrics` and a wrong key (401) over the internet;
  `ari_events` showed real calls' registrations, `CallStarted`,
  `CallAnswered`, `CallEnded` and `CallRecord`, and rode out a PBX
  restart on its own (one `EventsLost` for the new boot, then the new
  boot's events from sequence 1).

### A1. Read model (M) ✅

- `GET /endpoints` (extensions with devices, trunks with host states),
  `/deviceStates`, `/channels` and `/bridges` for calls in progress
  (each call shown as its legs and the bridge joining them), `/cdrs`.
- **Exit:** a wallboard example (live calls, registrations, trunk
  states) built on the client alone.
- **Done:** `/endpoints` (extensions with registered devices, trunks
  with per-host OPTIONS state, `channel_ids`), `/deviceStates`
  (`extension:<n>`, `park:<slot>`), `/channels` and `/bridges` (each
  call as caller and callee channels in a `mixing` bridge; parked calls
  in a `holding` bridge; built from call events, so they cover call
  workers too), `/cdrs` (recent records, filters); typed client models;
  `ari_wallboard`. Every response is validated against the spec by a
  recursive schema checker (`$ref`, `oneOf`, enums, nested fields,
  undocumented fields). An interop test watches two real phones
  register, ring, talk and hang up through the read model, the event
  stream and the CDR, in every CI configuration including call workers.
- **Verified on the reference server** (`788f104`): `ari_wallboard`,
  run live from the dev PC, redrew on events during real calls and showed
  both extensions busy with their devices, the trunk's three Teams hosts
  up, and `100 -> 101 talking`.

### A2. Control of normal calls (M) ✅

- `POST /channels` originate click-to-dial (ring an extension, then
  dial the number when it answers), `DELETE /channels/{id}` hang up,
  `POST /channels/{id}/redirect` (blind transfer), park, ring/answer
  timeouts, `PUT /deviceStates/{name}` custom lamps, DND and forwarding
  toggles on endpoints.
- dart_sip: **U-043** B2BUA originate (an outbound leg not started by
  an inbound INVITE, then a second leg bridged to it when it answers).
- **Exit:** a CRM integration does click-to-dial and screen pops.
- **Done (part 1):** U-043 `B2bua.originate` (RFC 3725 flow I: the
  first party gets an INVITE without SDP, its offer in the 200 goes to
  the second party, whose answer returns in the first party's ACK;
  failures ACK with a port-0 answer and BYE). `CallRouter.originate`
  rings the extension's devices showing the number, then dials it
  through the dial plan as the extension (identity, privacy, trunks,
  ring groups, forwarding); call workers take originations on the
  extension's worker. `POST /channels` (201 with the caller channel, 202
  when its events are still in flight), `DELETE /channels/{id}` (BYE
  when answered or parked, CANCEL while ringing), role `calls`, an audit
  log line per write, `405` with `Allow`; client `originate`/`hangup`
  and `ari_dial`. flutter_sip_ua answers an INVITE without SDP with an
  offer (SDES keys too) and starts media from the answer in the ACK.
  Interop: click-to-dial with real phones, plain and SRTP over TLS,
  hang-up and cancel through the ARI, refusals; in every CI
  configuration including call workers.
- **Verified on the reference server** (`c6e049f`): click-to-dial over
  the internet with `integration_test/remote_click_to_dial_test.dart`
  (two real phones on the dev PC, real audio): UDP to UDP, and TLS to
  WSS with SRTP required; about 3.5 s of audio each way, the ARI hung
  up, audit lines and CDRs (caller 100, answered by 101) as expected.
- **Next (part 2):** redirect (blind transfer), park, custom lamps,
  DND and forwarding toggles. Landing order:
  - **A2b. Extension features** ✅. `PATCH /endpoints/extension/{n}`
    (role `calls`) sets `dnd`, `call_waiting` and `forward`
    (`always`, `busy`, `no_answer` with `no_answer_after_seconds`,
    `unreachable`; `null` clears). The change applies at once to new
    calls (call workers get the new extension), survives restarts in
    the state file (`store.state`, when set; applied over the config's
    extensions), shows in
    `GET /endpoints`, and is announced as `EndpointChanged` (category
    `endpoints`). Exit: a CRM sets an agent to DND and calls to the
    agent get busy (or follow `forward.busy`) with real phones.
    Done: as planned (`PabxStateFile`); the interop test sets DND and
    forward-on-busy through the ARI and checks real calls, in every CI
    configuration including call workers (the new extension is sent to
    each worker).
  - **A2c. Custom lamps** ✅. `PUT /deviceStates/custom:{name}` with
    `NOT_INUSE`, `INUSE`, `BUSY`, `RINGING`, `ONHOLD` or
    `UNAVAILABLE`, `DELETE` to remove; persisted in the state file;
    phones' BLF keys subscribed to `{name}` light up (dialog event
    package: INUSE/BUSY as confirmed, RINGING as early);
    `DeviceStateChanged` events. Exit: a phone's BLF key follows an
    app-driven lamp ("night mode").
    Done: `CustomLamps` (pabx_call) shared by the BLF server and the
    ARI; a BLF subscription to any name starting with a letter that
    isn't an extension is a lamp (dark until set). Interop: a
    flutter_sip_ua key on `night` goes lit, flashing and dark as the
    ARI sets it, with and without call workers. Verified on the
    reference server (`eab13e0`): `custom:night` set over the internet
    survived a restart (`store.state`) and was removed.
  - **A2d. Redirect and park (dart_sip U-044)** ✅. `B2bua.redirect`
    (the same machinery as a blind transfer, with no REFER and no
    NOTIFYs: the channel's party is connected to a new route, its
    current peer released) and `B2bua.park` (the channel's party waits
    in a slot, its peer released). `POST /channels/{id}/redirect`
    (`endpoint` or `extension`, dialled through the dial plan as the
    party being replaced) and `POST /channels/{id}/park` (`slot`
    optional: the first free one). Exit: an operator console moves
    and parks calls between real phones.
    Done: as planned; a redirect returns 202 once the new party rings
    (`CallTransferred` when it answers), a park 200 with the slot. Fixed
    on the way: A1's channels kept the parker's channel instead of the
    waiting party's. Interop: alice talks to bob, the ARI redirects her
    to carol (bob released), parks carol (alice released), alice dials
    the slot and talks to carol; in every CI configuration.
  - A2b verified on the reference server (`aaa4b13`): DND and
    forward-on-busy set over the internet survived a restart
    (`store.state`) and were cleared.
  - A2d verified on the reference server (`9d93b3e`) with
    `integration_test/remote_park_test.dart`: the ARI parked a real
    call, its caller dialled the slot and they talked again (audio both
    ways), UDP and TLS/WSS with SRTP. That test found two dart_sip
    bugs, both fixed first: TLS peers resetting connections crashed the
    PBX (U-045; hundreds of crashes a day on the server since 7 Dec,
    hidden by systemd restarts), and INVITEs retransmitted while their
    2xx was in flight were taken for new calls (U-046, RFC 6026).
  - **A2e. Originate options** ✅. `timeout` (ring time of the first
    party) and `caller_id` shown to the first party; `variables` are
    left for A3. Done: `OriginateOptions` through the router, engine,
    call workers and the ARI (body or query); interop: alice's phone
    shows the caller ID and stops ringing after the timeout.

### A3. Stasis: calls in apps, signalling and bridges (L) ⬜

- Dial-plan `apps:` rules and `POST /channels?app=` origination;
  `StasisStart`/`StasisEnd`; channels the PBX answers itself
  (silence until A4), `continue`, hangup with cause.
- `POST /bridges` (`mixing` of two legs = today's relay), add and
  remove channels, `Dial` (originate a channel and bridge it on answer,
  events `Dial` with progress).
- dart_sip: **U-047** B2BUA legs as first-class objects: answer a UAS
  leg locally, hold legs unbridged, bridge and unbridge any two legs
  (re-INVITE to re-point media, generalising today's park, retrieve
  and transfer code); **U-048** hand an inbound call to a controller
  instead of routing it (`B2buaRouteResult` for Stasis).
- Media engine: a leg that terminates at the PBX (answered, silence),
  relay between any two legs on demand.
- `pabx_apps`: `answer`, `hangup`, `wait`, `ring`, `dial`, `transfer`;
  `AriApp` runtime; the `pabx_apps` runner.
- **Exit:** an app answers a call, dials two extensions in turn, and
  bridges the caller to the one that answers, in Dart, end to end with
  real flutter_sip_ua phones.

### A4. Media termination and media apps (L) ⬜

The P4 media work this needs, in `pabx_media` and the engine:

- Player (WAV PCM/µ-law/A-law; other formats converted on upload with
  `dart-ffmpeg`), prompt library per language, tone generator (dial,
  ring, busy, congestion; locale plans).
- RFC 4733 DTMF receive and send, SIP INFO DTMF, in-band Goertzel
  fallback; jitter buffer on terminated legs.
- Recorder (WAV), silence detection (for `Record`'s end on silence).
- ARI: `/channels/{id}/play`, `/playbacks`, `/record`, `/recordings`,
  `/sounds` (upload), `ChannelDtmfReceived` (✅ landed early with P4.5:
  RFC 4733, SIP INFO and in-band digits, with `source`),
  `/channels/{id}/dtmf`.
- `pabx_apps`: `playback`, `background`, `read`, `sayDigits`,
  `sayNumber`, `sayAlpha`, `sendDtmf`, `record`, `echo`, `milliwatt`,
  `musicOnHold`; music on hold for held calls (closes P5.8).
- **Exit:** an auto-attendant (menu by digit, timeouts, invalid entry)
  and a call recorder pass with real phones and **checked audio**
  (tone/DTMF detectors in the tests hear the prompts).

### A5. Mixing, queues and conferences (L) ⬜

- N-way mixer bridge (per-participant codec, jitter buffer, PLC,
  RFC 6464 talker detection), `holding` bridges with music, snoop
  channels (spy, whisper), bridge recording.
- `pabx_apps`: `confBridge`, `queue` (+ agents, strategies,
  announcements, wrap-up), `mixMonitor`, `spy`, `page`.
- **Exit:** a 20-party conference on one core; a caller waits in a
  queue with music and position announcements and reaches an agent.

### A6. Voicemail, directory, IVR as data (M) ⬜

- `/mailboxes`, MWI (`message-summary`, RFC 3842: dart_sip U-008's
  second half), voicemail storage, optional email.
- `pabx_apps`: `voicemail`, `voicemailMain`, `directory`, `Ivr` from
  YAML (menus, time conditions, holidays).
- **Exit:** the P6 flow, auto-attendant → queue → agent → voicemail,
  runs end to end as ARI apps; a phone's MWI lamp follows the mailbox.

### A7. External media and other languages (M) ⬜

- `POST /channels/externalMedia`: a call's audio as a WebSocket
  stream both ways (speech recognition, TTS, AI voice agents).
- A TypeScript client generated from the OpenAPI spec; one example app
  in TypeScript to prove the API is language-neutral.
- **Exit:** an echo bot and a speech-to-text demo run outside the PBX.

### P. Provisioning (M, alongside A2–A6) ⬜

`/config/...` CRUD for extensions (password → HA1 on the server),
trunks, inbound routes, ring groups, outbound rules, PBX routes, apps
rules and feature codes; `POST /config/validate`; YAML export and import;
applied without restart (call workers reload their store copy). **Exit:**
a fresh install is provisioned through the API alone (P7's exit).

### Order

```text
 A0 ─ A1 ─ A2 ─ A3 ─┬─ A4 ─┬─ A5
                    │      └─ A6
                    └─ P (from A2)          A7 after A4
```

A0–A2 need almost nothing new in the PBX and help at once (live calls
and trunk states without SSH, click-to-dial). A3 is where the call model
grows (legs and bridges); A4 is the media work every app needs.

## 5. Testing (testing and regression testing stay king)

- **Contract:** every endpoint and event checked against
  `docs/api/openapi.yaml` in CI, server and client.
- **Unit:** routes, auth, roles, event replay, the Stasis controller
  with fake B2BUA and engine.
- **Loopback:** the client against a real server with virtual phones
  (pabx_testkit) that generate RTP and DTMF and **detect tones and
  DTMF** in what they hear, so a `playback` or `read` test proves the
  audio, not just the signalling.
- **Interop:** every `pabx_apps` app with real flutter_sip_ua phones, in
  the CI matrix (with and without call workers).
- **Security:** bad keys, wrong roles, oversized bodies, replay limits,
  fail2ban; the ARI port in the deployment manual and firewall rules.
- **Perf:** an events-under-load scenario in the perf gate (events/s
  delivered to slow and fast clients; a slow client must not slow
  calls).
- The training manual gains an ARI chapter (writing your first app).

## 6. Open decisions

1. **How close to ARI's wire format?** Proposal above: ARI-shaped
   names, events and core fields; deviations documented. Full
   compatibility (so existing ARI client libraries work unchanged)
   would cost us Asterisk-only concepts in the API.
2. **Where bundled apps run:** as separate processes (simplest
   isolation, the PBX doesn't crash with an app) or in an isolate of
   the server through the same API (one thing to deploy). Proposal:
   both; the runner can be started by the server's systemd unit.
3. **Channel IDs:** reuse the SIP Call-ID of each leg (easy to match
   against the SIP trace) or opaque IDs (ARI style). Proposal: opaque
   IDs, with the Call-ID as a field.
