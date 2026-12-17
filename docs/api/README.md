# dart_pabx ARI

The REST and WebSocket interface of dart_pabx, modelled on Asterisk's ARI
([plan](../plans/ARI.md)). [openapi.yaml](openapi.yaml) is the
specification; CI checks the server against it.

Status: stages **A0** (health, system information, metrics, the event
stream), **A1** (read-only endpoints, device states, channels,
bridges, recent CDRs) and **A2** (click-to-dial, hang-up, redirect,
park, DND and forwarding, custom lamps). More call control, apps and media follow in A2–A7.

## Enable it

Make a key per program and put its SHA-256 in the config
([configuration](../manual/03-CONFIGURATION.md#-ari)):

```bash
key=$(openssl rand -hex 24)
echo -n "$key" | sha256sum
```

```yaml
ari:
  port: 8088
  keys:
    - {name: wallboard, tokenSha256: <sha256>, roles: [read, events]}
```

Roles: `read`, `events`, `calls`, `provision`, `admin` (all), and
`apps:<name>`.

**Tenants** ([plans/MULTITENANCY.md](../plans/MULTITENANCY.md)): a key
with `tenant: <id>` sees only that tenant's events, channels, bridges
and call records, and may hang up, redirect and park only its channels;
every other path answers it 403. Keys without `tenant` are the
platform's and see everything; events, channels, bridges and records of
a tenant other than the default one carry `tenant`.

## Use it

```bash
curl -s https://pbx.example.com:8088/ari/health          # {"status":"ok"}
curl -s -H "Authorization: Bearer $key" https://pbx.example.com:8088/ari/system
curl -s -H "Authorization: Bearer $key" https://pbx.example.com:8088/ari/metrics
ARI_KEY=$key dart run pabx_ari_client:ari_events \
    --url https://pbx.example.com:8088/ari --subscribe calls,registrations
```

Read the PBX (role `read`):

```bash
H="Authorization: Bearer $key"; B=https://pbx.example.com:8088/ari
curl -s -H "$H" $B/endpoints                 # extensions (devices) and trunks (hosts)
curl -s -H "$H" $B/endpoints/extension/100
curl -s -H "$H" $B/deviceStates              # extension:100 INUSE, park:701 NOT_INUSE, ...
curl -s -H "$H" $B/channels                  # calls in progress, one channel per side
curl -s -H "$H" "$B/channels?call_id=<Call-ID from an event>"
curl -s -H "$H" $B/bridges                   # answered (mixing) and parked (holding) calls
curl -s -H "$H" "$B/cdrs?number=100&limit=20"
```

A live wallboard, on the API alone:

```bash
ARI_KEY=$key dart run pabx_ari_client:ari_wallboard --url $B
```

From Dart (`pabx_ari_client`, pure Dart):

```dart
final ari = AriClient(Uri.parse('https://pbx.example.com:8088/ari'),
    apiKey: key);
print(await ari.system());
for (final c in await ari.channels()) {
  print('${c.callerNumber} -> ${c.connectedNumber} (${c.state})');
}
await for (final e in ari.events(subscribe: {'calls'})) {
  print('${e.type} ${e['call_id']}');
}
```

Control calls (role `calls`; each write is logged as
`ari: key "<name>" from <address>: ...`):

```bash
# Click-to-dial: ring 100's phones; when one answers, dial 0977123456
# as 100 (its caller ID and permissions, through the dial plan).
curl -s -H "$H" -H 'Content-Type: application/json' -X POST $B/channels \
    -d '{"endpoint": "extension/100", "extension": "0977123456"}'
curl -s -H "$H" -X DELETE $B/channels/ch12a   # hang up (or cancel) that call
ARI_KEY=$key dart run pabx_ari_client:ari_dial --url $B --from 100 --to 101
# Ring 100 for at most 15 s, showing "Sales" <5000>:
curl -s -H "$H" -H 'Content-Type: application/json' -X POST $B/channels \
    -d '{"endpoint": "extension/100", "extension": "101", "timeout": 15, "caller_id": "\"Sales\" <5000>"}'
```

```dart
final callId = await ari.originate(from: '100', dial: '0977123456');
final caller = (await ari.channels(callId: callId)).first;
await ari.hangup(caller.id);
```

The extension's phone rings showing the number it will call; the number
is dialled when it answers. The phone must accept an INVITE without SDP
(it offers in its 200 and gets the answer in the ACK, which RFC 3261
requires of every phone; flutter_sip_ua does it). Errors: `404` no such extension or
number, `409` the extension has no registered phone, `400` bad
parameters. Deleting either channel of a call ends the whole call (the
PBX is a B2BUA).

Move and park calls (role `calls`), by the channel of the party that
stays or waits:

```bash
# The party of ch12a stays and gets 102; its peer is released when 102
# answers (else nothing changes). Dialled as the replaced party.
curl -s -H "$H" -H 'Content-Type: application/json' -X POST \
    $B/channels/ch12a/redirect -d '{"extension": "102"}'
# The party of ch12b waits in a park slot (the first free one, or
# {"slot": "702"}); its peer is released and rung back after the timeout.
curl -s -H "$H" -X POST $B/channels/ch12b/park      # {"call_id": ..., "slot": "701"}
```

Set an extension's DND, call waiting and forwarding (role `calls`):

```bash
curl -s -H "$H" -H 'Content-Type: application/json' -X PATCH \
    $B/endpoints/extension/101 -d '{"dnd": true, "forward": {"busy": "102"}}'
curl -s -H "$H" -H 'Content-Type: application/json' -X PATCH \
    $B/endpoints/extension/101 -d '{"dnd": false, "forward": null}'
```

Fields left out stay as they are; inside `forward` a `null` clears that
forward. New calls follow the change at once; it survives restarts when
the PBX has `store.state` set. Subscribers to the `endpoints` category get
`EndpointChanged`.

Light phones' busy lamp keys from an app (role `calls`). A key
subscribed to `night` (`sip:night@<domain>`) follows `custom:night`:

```bash
curl -s -H "$H" -H 'Content-Type: application/json' -X PUT \
    $B/deviceStates/custom:night -d '{"state": "INUSE"}'   # lit
#   BUSY and ONHOLD are lit too, RINGING flashes, NOT_INUSE and UNAVAILABLE are dark
curl -s -H "$H" -X DELETE $B/deviceStates/custom:night      # dark, removed
```

Names start with a letter (letters, digits, `.`, `_`, `-`; at most 40).
Lamps survive restarts with `store.state`; subscribers to `endpoints`
get `DeviceStateChanged`.

## Calls as channels and bridges

Each call in progress has a **caller channel** (`ch<n>a`, state `Ring`
until answered) and, once answered, a **callee channel** (`ch<n>b`)
joined by a `mixing` **bridge** (`br<n>`). A parked call keeps only the
waiting party in a `holding` bridge named after the slot. IDs are opaque;
`call_id` is the A-leg SIP Call-ID that events carry, so
`/channels?call_id=` finds a call from an event. In this stage channels
are built from call events: they show who talks to whom, not SIP leg
details (those come with A3, when apps control legs).

`/cdrs` serves the most recent `replayBuffer` records since the PBX
started (older ones are in the CSV and webhook).

## Events

`wss://host:8088/ari/events`, role `events`. One JSON object per frame:

```json
{"type": "CallStarted", "timestamp": "2026-12-10T11:30:00.000Z",
 "sequence": 42, "server": "9f2c4a1b0d3e5f67", "category": "calls",
 "call_id": "a84b4c76e66710", "from": "sip:100@pbx.example.com", "to": "101",
 "caller_extension": "100"}
```

| Category | Events |
|---|---|
| `registrations` | `DeviceRegistered`, `DeviceUnregistered` |
| `calls` | `CallStarted`, `CallAnswered`, `CallTransferred`, `CallParked`, `CallEnded`, `ChannelDtmfReceived` (a key pressed in a call, with `source`: `rfc4733` or `inband` need `media: inprocess`, `info` doesn't) |
| `cdr` | `CallRecord` (the CDR, as the webhook sends it) |
| `trunks` | `TrunkHostChanged` |
| `security` | `GuardDetection` (scanners, failed logins) |
| `system` | `EventsLost` (always sent) |

`?subscribe=calls,cdr` picks categories. Each event has a `sequence`
and the PBX's boot ID (`server`). Reconnect with
`?since=<last sequence>&server=<boot ID>` to get what you missed from
the last `replayBuffer` events; what can't be replayed (too old, or lost
in a PBX restart) arrives as one `EventsLost`. `AriClient.events` does
this for you.

## Errors

RFC 9457 problem details (`application/problem+json`):

```json
{"type": "about:blank", "title": "Forbidden", "status": 403, "detail": "needs role read"}
```

401: missing or unknown key (5 from one address in 10 minutes lock it
out, and fail2ban bans it). 403: the key lacks the role. 429: rate limit
or lockout.
