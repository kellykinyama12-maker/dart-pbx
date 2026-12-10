# dart_pabx ARI

The REST and WebSocket interface of dart_pabx, modelled on Asterisk's ARI
([plan](../plans/ARI.md)). [openapi.yaml](openapi.yaml) is the
specification; CI checks the server against it.

Status: stage **A0**: health, system information, metrics and the event
stream. Calls, bridges, playbacks and apps follow in A1–A7.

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

## Use it

```bash
curl -s https://pbx.example.com:8088/ari/health          # {"status":"ok"}
curl -s -H "Authorization: Bearer $key" https://pbx.example.com:8088/ari/system
curl -s -H "Authorization: Bearer $key" https://pbx.example.com:8088/ari/metrics
ARI_KEY=$key dart run pabx_ari_client:ari_events \
    --url https://pbx.example.com:8088/ari --subscribe calls,registrations
```

From Dart (`pabx_ari_client`, pure Dart):

```dart
final ari = AriClient(Uri.parse('https://pbx.example.com:8088/ari'),
    apiKey: key);
print(await ari.system());
await for (final e in ari.events(subscribe: {'calls'})) {
  print('${e.type} ${e['call_id']}');
}
```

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
| `calls` | `CallStarted`, `CallAnswered`, `CallTransferred`, `CallParked`, `CallEnded` |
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
