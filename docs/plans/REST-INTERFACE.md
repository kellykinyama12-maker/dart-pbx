# REST interface plan (an "ARI" for dart_pabx)

A REST and WebSocket interface that lets other programs watch and
control the PBX: provision extensions, follow calls live, originate and
transfer calls, and eventually run whole call flows (IVRs, queues, bots)
outside the PBX, the way the Asterisk REST Interface (ARI) does.

## 1. What ARI does, and what we take from it

ARI exposes Asterisk's objects as REST resources plus a WebSocket of
events. Calls are handed to an external **Stasis application** by the
dialplan; the application then controls them over REST (answer, play,
record, bridge, hang up) and hears what happens over the WebSocket.

| ARI resource | What it is | dart_pabx equivalent |
|---|---|---|
| `/channels` | One leg of a call | A call leg (A or B leg of the B2BUA) |
| `/bridges` | Legs joined so they hear each other | A call (two legs) or a conference (P6) |
| `/endpoints` | SIP accounts and their state | Extensions, devices and trunks |
| `/deviceStates` | Busy/idle states | BLF state (pabx_presence) |
| `/playbacks`, `/recordings`, `/sounds` | Media operations | Needs media termination (P4) |
| `/mailboxes` | MWI counts | Voicemail (P6) |
| `/applications` | Stasis apps and subscriptions | REST applications (§4) |
| `/events` (WebSocket) | Everything that happens | The EventBus, already in pabx_core |
| `/asterisk` | System info, config, log levels | `/system`, `/health`, `/metrics` |

What we add that ARI leaves to files or Realtime: **provisioning** of
extensions, trunks, routes and dial plan through the API, with
validation, so a fresh install can be configured without editing YAML
(the P7 exit criterion).

We do **not** aim for wire compatibility with ARI. Its model is built
around Asterisk channels and dialplan contexts, and a faithful copy
would import those concepts. Instead: similar resource names and
semantics, so ARI users feel at home, and an OpenAPI description so
clients can be generated in any language.

## 2. Foundations already in place

- `pabx_admin` hosts an HTTPS/WSS server (the SIP trace) with token
  authentication (SHA-256 hashes, constant-time compare, lockout,
  fail2ban jail) and the crash-safe guarded HTTP server.
- `pabx_core`'s `EventBus` publishes registrations and call progress
  (`DeviceRegistered`, `CallStarted`, `CallAnswered`, `CallTransferred`,
  `CallEnded`, ...): the raw material for `/events`.
- `sip_b2bua` already has `hangup`, transfer, park, pickup and
  ring-back operations, and the store has typed repositories for
  extensions, trunks and inbound routes.

## 3. Design

- **Base URL** `https://sbc.example.com:8088/api/v1/` (port configurable,
  `api:` config section next to `sipTrace:`). JSON everywhere.
- **Auth:** API keys stored as SHA-256 hashes (as trace tokens), sent as
  `Authorization: Bearer`. Each key has **roles**: `read`, `calls`
  (control), `provision` (write config), `admin`. Later: JWT/OIDC for
  web consoles. Every write goes to an **audit log** (who, what, when).
- **Events:** `wss://.../api/v1/events?subscribe=calls,registrations`
  streams JSON events with a sequence number. A client reconnecting with
  `?since=<seq>` replays from a bounded in-memory buffer, so short
  network drops lose nothing.
- **Errors:** RFC 9457 problem details (`application/problem+json`).
- **Spec first:** `docs/api/openapi.yaml` is written before each
  endpoint and tested against the implementation in CI.
- **Safety:** rate limits per key, request size limits, and the same
  fail2ban jail as the trace for bad keys. Provisioning changes are
  validated exactly like the YAML config and persisted (JSON snapshot
  now, SQL store in P7).

## 4. Versions

### R1. Read-only and events (no new PBX capabilities needed)

| Endpoint | Returns |
|---|---|
| `GET /system`, `GET /health` | Version, uptime, listeners, trunk states; health for load balancers |
| `GET /metrics` | Prometheus text: calls, registrations, relay latency, event-loop lag ([CONCURRENCY.md](CONCURRENCY.md) C0) |
| `GET /extensions`, `/extensions/{n}` | Extensions with their registered devices |
| `GET /trunks`, `/trunks/{id}` | Trunks with per-host up/down state |
| `GET /calls`, `/calls/{id}` | Calls in progress: legs, parties, state, media counters |
| `GET /cdrs?from=&to=&number=` | Call records |
| `WS /events` | Registrations, call lifecycle, trunk changes, guard detections |

**Exit:** a wallboard showing live calls and registrations runs on the
API alone.

### R2. Call control (signalling only)

| Endpoint | Action |
|---|---|
| `POST /calls` | Originate: ring an extension, and when it answers, call a number (click-to-dial) |
| `DELETE /calls/{id}` | Hang up |
| `POST /calls/{id}/transfer` | Blind transfer to a number |
| `POST /calls/{id}/park`, `/pickup` | Park, or pick up from another extension |
| `POST /extensions/{n}/dnd`, `/forward` | Set DND or forwarding |

**Exit:** a CRM integration does click-to-dial and screen pops (via
`/events`) with no PBX changes.

### R3. Provisioning

Full CRUD for extensions (with password → HA1 on the server), trunks,
inbound routes, ring groups, outbound rules, PBX routes and feature
codes; `POST /config/validate`; export and import of the whole config
as YAML. Changes apply without a restart.

**Exit:** a fresh install is provisioned entirely through the API.

### R4. Applications with media (ARI's Stasis model)

Needs media termination (P4). A dial-plan rule
`{pattern: '_8XXX', app: ivr-bot}` hands matching calls to the
application named `ivr-bot`, connected on `/events?app=ivr-bot`. The
application then controls the call:

| Endpoint | Action |
|---|---|
| `POST /calls/{id}/answer` | Answer |
| `POST /calls/{id}/play` | Play a sound or tone; `/playbacks/{id}` to stop |
| `POST /calls/{id}/record` | Record; `/recordings/{name}` to fetch |
| DTMF events on `/events` | Digits pressed |
| `POST /bridges`, `/bridges/{id}/addLeg` | Join legs: conferences, queues, whisper |
| `POST /calls/{id}/continue` | Hand the call back to the dial plan |
| `POST /calls/{id}/media/stream` (later) | Raw audio over WebSocket, for speech recognition and AI agents |

**Exit:** an auto-attendant and a voicemail box written as external
applications, in Dart and in TypeScript, pass end-to-end tests.

## 5. Order and dependencies

| Version | Size | Depends on |
|---|---|---|
| R1 Read-only + events | Medium | — (the EventBus and store exist) |
| R2 Call control | Medium | R1 |
| R3 Provisioning | Medium | R1; SQL store (P7) for multi-node |
| R4 Applications with media | Large | P4 media termination |

R1 can start now and immediately helps the Teams test phase (live calls
and trunk state without SSH).
