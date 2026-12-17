# 3. ⚙️ Configuration

dart_pabx reads one YAML file, `pabx.yaml` (on a server:
`/etc/pabx/pabx.yaml`). This chapter goes through every section, then
builds a complete SBC config step by step. Apply any change with:

```bash
# systemctl restart pabx
# journalctl -u pabx -n 20 --no-pager      # check the start-up lines
```

A config error stops the server (exit code 2) with a message naming
the key, for example a trunk without a `host`:

```text
error /etc/pabx/pabx.yaml: "host": expected string, got Null
```

Fix it and restart. Keep a backup before editing:
`cp /etc/pabx/pabx.yaml /etc/pabx/pabx.yaml.bak-$(date +%F)`.

## 🗂️ The sections at a glance

```yaml
pbx:            # identity, listeners, media              (required)
store:          # where extensions and trunks are persisted
cdr:            # call detail records
sipTrace:       # live SIP trace over WebSocket
ari:            # REST + events for your own apps (ARI)
dialplan:       # outbound rules, ring groups, features, PBX routes
extensions:     # phones (and PBXs registering as trunks)
trunks:         # carriers, Microsoft Teams
inboundRoutes:  # DIDs from trunks -> extensions
tenants:        # other customers on the same PBX (chapter 9)
```

## 🆔 `pbx`

```yaml
pbx:
  domain: sbc.example.com          # SIP domain and realm; = certificate name for TLS/Teams
  bindAddress: 0.0.0.0             # listen on every interface
  advertiseAddress: 203.0.113.10   # address put in Contact and SDP (the public IP)
  listeners:
    - {transport: udp, port: 5060}
    - {transport: tls, port: 5061, certificate: /etc/pabx/tls/fullchain.pem, privateKey: /etc/pabx/tls/privkey.pem}
    - {transport: wss, port: 443,  certificate: /etc/pabx/tls/fullchain.pem, privateKey: /etc/pabx/tls/privkey.pem}
    - {transport: quic, port: 443, certificate: /etc/pabx/tls/fullchain.pem, privateKey: /etc/pabx/tls/privkey.pem}   # UDP: ufw allow 443/udp
  media: inprocess                 # direct | inprocess | rtpengine
  rtpPorts: 10000-20000            # relay ports (inprocess); open them in the firewall
  ringTimeoutSeconds: 30           # unanswered calls give up after this
  mediaTimeoutSeconds: 60          # answered calls with no audio are hung up
  tlsTrustedCertificates: [/etc/pabx/tls/teams-roots.pem]   # extra roots for outbound TLS
```

| Key | Default | Notes |
|---|---|---|
| `domain` | required | Phones register as `user@domain`. Digest passwords (HA1) are computed with it, so **changing it invalidates every HA1** |
| `bindAddress` | `0.0.0.0` | |
| `advertiseAddress` | bind address | Required with `0.0.0.0`: it is what the other side sends to. Use the public IP on a cloud server |
| `listeners` | UDP on `sipPort` | One per transport: `udp`, `tcp`, `tls`, `ws`, `wss`, `quic`. `tls`, `wss` and `quic` need `certificate` (full chain) and `privateKey`; relative paths are relative to the config file. `quic` is SIP over QUIC on UDP (default port 443, ALPN `sip`, one QUIC stream per transaction; see dart_sip's `sip_quic`); it can share port 443 with `wss`, which is TCP |
| `sipPort` | 5060 | Only used without `listeners` |
| `media` | `direct` | See [Concepts](00-CONCEPTS.md#-media). `inprocess` for anything on the internet and for Teams |
| `rtpengineUrl` | | With `media: rtpengine`, e.g. `http://127.0.0.1:2223` |
| `rtpPorts` | `10000-20000` | Each call uses a few ports |
| `mediaWorkers` | `auto` | `inprocess` media runs on this many worker isolates, started with the server, each on its own slice of `rtpPorts`. `auto` = one per CPU core but one (for signalling), 1 to 8; `0` relays on the main isolate. The start-up log says how many |
| `sipWorkers` | `0` | Calls (routing and the B2BUA) run on this many worker isolates started with the server; the main isolate keeps the sockets, registrations, BLF and trunk pings. `auto` sizes it like `mediaWorkers`. Raises call capacity (one isolate: ~400 calls/s clean; 2–4 workers: 1 600 with no failures in the benchmark). Every feature works with workers. Extension, trunk and route changes need a restart while it is above 0 (workers copy them at start). The default stays `0` until it has been measured on a 4-core server and soaked |
| `tlsTrustedCertificates` | none | PEM files trusted on top of the system roots when the PBX connects out over TLS |

## 💾 `store` and 🧾 `cdr`

```yaml
store:
  snapshot: /var/lib/pabx/pbx.json     # saved on start and stop
  state: /var/lib/pabx/state.json      # DND, forwarding and lamps set through the ARI
cdr:
  csv: /var/lib/pabx/cdr.csv           # one line per call
  webhook: https://billing.example.com/cdr      # optional: JSON POST per call, retried
  webhookHeaders: {Authorization: Bearer <token>}
```

Extensions, trunks and inbound routes in the config **replace** stored
entries with the same key on every start; entries only in the store are
kept. `state` keeps what is changed while the PBX runs (an extension's
DND, call waiting and forwarding, and custom lamps, set through the
ARI) and applies it
after the config on the next start, so it wins over the config for those
fields; without it such changes last until the restart. Use absolute
paths on a server. The CSV columns are listed in
[chapter 8](08-MONITORING-AND-TROUBLESHOOTING.md#-call-detail-records).

## 🔭 `sipTrace`

Streams every SIP message to authenticated WebSocket clients. Off unless
present. Setup and use are in
[chapter 8](08-MONITORING-AND-TROUBLESHOOTING.md#-live-sip-trace).

```yaml
sipTrace:
  port: 8089
  tokenSha256: [<sha256 of token 1>, <sha256 of token 2>]   # one per person
  # tls: true        default: wss with the tls/wss listener's certificate
  # redact: true     default: hide SRTP keys and digest responses
  # maxClients: 4
```

## 🔌 `ari`

The REST and WebSocket interface for monitoring and for writing your own
applications, modelled on Asterisk's ARI. Off unless present. The API is
described in [docs/api](../api/README.md).

```yaml
ari:
  port: 8088                       # https://host:8088/ari/
  keys:
    - {name: wallboard, tokenSha256: <sha256 of the key>, roles: [read, events]}
    - {name: ops, tokenSha256: <sha256 of another key>, roles: [admin]}
  # tls: true          default: https with the tls/wss listener's certificate
  # replayBuffer: 10000  events kept for clients that reconnect
  # maxClients: 16       event stream connections
```

| Key | Default | Notes |
|---|---|---|
| `port` | 8088 | Open it in the firewall only if programs outside the server use it |
| `keys` | required | One per program or person. `name` shows in logs; `roles`: `read` (system, metrics, endpoints, channels, bridges, CDRs), `events` (the event stream), `calls` (click-to-dial, hang-up, redirect, park, DND and forwarding, custom lamps; each use is logged with the key's name), `provision`, `admin` (everything), `apps:<name>` (may run app `<name>`) |
| `tokenSha256` | | `echo -n "$key" \| sha256sum` of a key from `openssl rand -hex 24`. `token: <plaintext>` also works but warns |
| `tls` | `true` | Needs a `tls` or `wss` listener for the certificate |

## ☎️ `extensions`

```yaml
extensions:
  - number: '100'
    sipUser: ext100
    ha1: 0123456789abcdef0123456789abcdef   # md5(ext100:sbc.example.com:password)
    displayName: Reception
    callerId: '+15550100'      # number shown on trunk calls (Teams, carriers)
    srtp: optional             # off | optional | required | dtls | roq
    maxDevices: 3              # phones that may register at once
    pickupGroup: office        # *8 picks up calls ringing in the group
    codecs: [g722, pcmu]       # allowed codecs, preferred first (pcmu, pcma, g722, opus)
    forward:
      busy: '101'
      noAnswer: '101'
      noAnswerSeconds: 20
      unreachable: '+15550199'
      # always: '...'
    dnd: false
    callWaiting: true
    privacy: false             # always withhold the caller ID
    enabled: true
```

| Key | Default | Notes |
|---|---|---|
| `number` | required | What others dial. Quote it so YAML keeps it a string |
| `sipUser` | required | The user name the phone authenticates with; unique |
| `ha1` / `password` | one required | Prefer `ha1`. A `password` works and logs the HA1 to paste instead |
| `srtp` | `optional` | `required` refuses phones that don't offer SRTP (488). `dtls`: a WebRTC browser (DTLS-SRTP, ICE); with `media: inprocess` the PBX terminates its media and converts for the other party, checking the browser's certificate against its SDP fingerprint. `roq`: a phone using RTP over QUIC (`QUIC/RTP/AVP`, draft-ietf-avtcore-rtp-over-quic-14; flutter_sip_ua over `transport=quic`); with `media: inprocess` the PBX is its QUIC server on the call's media port (each side pins the other's certificate by its SDP fingerprint: mutual TLS), its media survives the phone changing network, and the PBX converts for the other party. RoQ phones calling in are recognised from their SDP whatever this says. RoQ needs `media: inprocess`: with direct media RoQ offers get 488 and flutter_sip_ua retries with RTP |
| `trunk` | `false` | The "phone" is another PBX or IVR: see [chapter 5](05-TEAMS-DIRECT-ROUTING.md#-another-pbx-or-ivr-behind-the-sbc) |

**Make an HA1** (on the server, or any shell):

```bash
$ pw=$(openssl rand -base64 12)                       # a strong password for the phone
$ echo -n "ext103:sbc.example.com:$pw" | md5sum      # the ha1 for the config
```

## 🔀 `dialplan`

```yaml
dialplan:
  emergencyNumbers: ['112', '999']
  emergencyTrunk: carrier
  outboundRules:                           # first match wins
    - {name: national, pattern: '_0Z.', strip: 1, prepend: '+260', trunk: carrier}
    - {name: teams,    pattern: '_+.', trunk: teams}
  ringGroups:
    - {name: sales, number: '300', members: ['100', '101'], strategy: ringAll, ringSeconds: 25}
    - {name: support, number: '301', members: ['102', '103'], strategy: sequential, memberRingSeconds: 15, overflow: '100'}
  pbxRoutes:                               # numbers served by a PBX registered as a trunk extension
    - {name: ivr, pattern: '_XXXX', target: '200'}
  features:
    withhold: '*67'
    pickup: '*8'
    directedPickup: '**'
    parkSlots: '701-705'
    parkTimeoutSeconds: 60
    inCallTransfer: '##'                   # off unless set
    inCallPark: '#72'                      # off unless set
    inCallDigitTimeoutSeconds: 3
```

**Patterns** use Asterisk syntax and start with `_`:

| Symbol | Matches | Example |
|---|---|---|
| `X` | any digit 0–9 | `_XXXX`: any 4 digits |
| `Z` | 1–9 | `_0Z.`: 0, then 1–9, then more |
| `N` | 2–9 | |
| `[15-7]` | one of the listed digits | |
| `.` | one or more of anything (at the end) | `_+.`: anything starting with + |
| `!` | zero or more of anything | |

A pattern without `_` matches literally. `strip` drops leading
characters and `prepend` adds some: `0211123456` with `strip: 1,
prepend: '+260'` becomes `+260211123456`.

**Ring group strategies:** `ringAll` rings every member for
`ringSeconds`; `sequential` and `roundRobin` ring members one at a time
for `memberRingSeconds` each. Nobody answering sends the call to
`overflow` if set.

**Feature codes:** `*67<number>` withholds your number for one call;
`*8` picks up a call ringing in your pickup group; `**101` picks up a
call ringing at 101. Transfer a call to a park slot to park it, and dial
the slot to retrieve it.

**In-call codes** are keys an extension presses during an answered call
(RFC 4733, SIP INFO or in-band tones): `##102#` hands the other party to
102 and hangs you up (a blind transfer; without the `#` it goes after
`inCallDigitTimeoutSeconds`); `#72` parks the other party in a free slot.
They must start with `*` or `#`, are off until set, and never work for a
trunk party. The keys still reach the other party. RFC 4733 and in-band
keys need `media: inprocess`.

## 🌍 `trunks` and `inboundRoutes`

```yaml
trunks:
  - id: carrier
    host: 198.51.100.5          # calls from this address are trusted
    port: 5060
    transport: udp              # udp | tcp | tls
    callerId: '+15550100'       # for callers without their own callerId
    countryCode: '1'            # national caller IDs become +E164
    trustPai: true              # take the caller from P-Asserted-Identity
    srtp: optional
    sourceSubnets: [198.51.100.0/28]   # more trusted source addresses
    failoverHosts: [198.51.100.6]
    optionsIntervalSeconds: 60  # OPTIONS pings; down hosts are tried last
  - {id: teams, type: teams}    # Microsoft Teams: everything filled in (chapter 5)

inboundRoutes:
  - {number: '+15550100', target: '100'}
  - {number: '+15550130', target: '300', description: Sales line}   # a ring group
```

Calls **from** a trunk are recognised by source address (`host`, its
resolved addresses, and `sourceSubnets`), and are trusted without a
password. TCP and TLS trunks are trusted only on their own transport,
because a UDP source address can be forged. **Only add trunks you
trust.** A trunk call can only reach `inboundRoutes` (and `pbxRoutes`
allowed for it), never an outbound rule.

Calls **to** a trunk go to `host`, then each of `failoverHosts` on
`5xx`, timeout or no connection.

`credentials`, `register` and `maxChannels` are accepted in the config
but not acted on yet: the PBX doesn't register to carriers, so use
carriers that authenticate by IP address.

## 🏢 `tenants`

Optional. Several customers on one PBX, each with its own extensions,
DIDs, dial plan, trunks and CDRs; everything above is then the
**default tenant** and the platform whose trunks all tenants share.
Leave it out for a single-tenant PBX. The keys, a full example and
onboarding are in [chapter 9](09-MULTITENANCY.md).

```yaml
pbx:
  tenantBaseDomain: sbc.example.com   # Teams hosting: <id>.sbc.example.com
tenants:
  - id: acme
    domains: [pbx.acme.example]       # its phones' domain and realm
    extensions: [...]
    dialplan: {...}
    inboundRoutes: [...]
```

## 🧪 Lab: a complete SBC config

Put the pieces together for a server at `sbc.example.com` with three
extensions, a ring group and Teams. Chapter 4 deploys it.

```yaml
pbx:
  domain: sbc.example.com
  bindAddress: 0.0.0.0
  advertiseAddress: 203.0.113.10
  listeners:
    - {transport: udp, port: 5060}
    - {transport: tls, port: 5061, certificate: /etc/pabx/tls/fullchain.pem, privateKey: /etc/pabx/tls/privkey.pem}
    - {transport: wss, port: 443, certificate: /etc/pabx/tls/fullchain.pem, privateKey: /etc/pabx/tls/privkey.pem}
  media: inprocess
  rtpPorts: 10000-20000
  tlsTrustedCertificates: [/etc/pabx/tls/teams-roots.pem]
store:
  snapshot: /var/lib/pabx/pbx.json
  state: /var/lib/pabx/state.json
cdr:
  csv: /var/lib/pabx/cdr.csv
dialplan:
  outboundRules:
    - {name: teams, pattern: '_+.', trunk: teams}
  ringGroups:
    - {name: office, number: '300', members: ['100', '101', '102'], strategy: ringAll}
  features: {parkSlots: '701-705'}
extensions:
  - {number: '100', sipUser: ext100, ha1: <hex>, callerId: '+15550100', pickupGroup: office}
  - {number: '101', sipUser: ext101, ha1: <hex>, callerId: '+15550101', pickupGroup: office}
  - {number: '102', sipUser: ext102, ha1: <hex>, callerId: '+15550102', pickupGroup: office}
trunks:
  - {id: teams, type: teams}
inboundRoutes:
  - {number: '+15550100', target: '100'}
  - {number: '+15550101', target: '101'}
  - {number: '+15550102', target: '102'}
  - {number: '+15550130', target: '300'}
```

Check a config on your PC before uploading it: run it locally (chapter
2) with the TLS listeners commented out. Errors appear at once.

## ✅ Checkpoint

You can:
- compute an HA1 and add an extension;
- write an outbound rule that turns a national number into `+E164`;
- explain why a call from Teams can't reach an outbound rule.

---

[< Building and running locally](02-BUILD-AND-RUN-LOCALLY.md) | [Next: Deploying to a cloud server >](04-DEPLOYMENT.md)
