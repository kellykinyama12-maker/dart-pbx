# Deployment

How dart_pabx runs on a cloud server, with a reference deployment as the
worked example (host name and address replaced by placeholders). Files: [`deploy/`](../deploy/).

## Reference deployment

| | |
|---|---|
| Server | Cloud VM, Ubuntu 24.04, 1 vCPU, 512 MB (+1 GB swap), public IP `203.0.113.10` |
| Domain | `sbc.example.com` (DNS A → 203.0.113.10) |
| Certificate | Let's Encrypt, RSA 2048 (chains to ISRG Root X1, for Teams), renewed by certbot; `/etc/letsencrypt/renewal-hooks/deploy/pabx` copies it to `/etc/pabx/tls/` and restarts the PBX |
| Service | systemd `pabx`, user `pabx`, binary `/opt/pabx/pabx_server` |
| Config | `/etc/pabx/pabx.yaml` (extension HA1s only, no passwords) |
| Credentials | `/etc/pabx/credentials.txt` (root only): the initial extension passwords |
| Data | `/var/lib/pabx/pbx.json` (store snapshot), `/var/lib/pabx/cdr.csv` (call records) |
| Media | `inprocess`: the PBX relays RTP on UDP 10000–20000, advertising 203.0.113.10 |
| Firewall (ufw) | 22/tcp, 80/tcp (certificate renewals), 5060/udp, 5061/tcp, 443/tcp, 10000–20000/udp |

Extensions 100, 101 and 102 (SIP users `ext100`–`ext102`, pickup
group `office`); park slots 701–705.

### Connecting a client

| Transport | Server / proxy | Notes |
|---|---|---|
| UDP | `sbc.example.com:5060` | most desk phones and softphones |
| TLS | `sbc.example.com:5061`, transport TLS | encrypted signalling; use with SRTP |
| WSS | `wss://sbc.example.com:443` | browsers and WebSocket clients |

Account: user `ext100` (etc.), domain `sbc.example.com`, password from
`/etc/pabx/credentials.txt`. Clients behind NAT need nothing special: the
PBX answers on the flow they registered from and relays their media.
SRTP (SDES) works on any transport but only protects keys on TLS/WSS.

### Verified

From a Windows PC behind NAT, two real flutter_sip_ua phones registered
to the cloud PBX and called each other with real audio (`remote_call_test`
below): UDP↔UDP, TLS↔WSS, TLS↔UDP with SRTP, UDP↔TLS with optional SRTP,
WSS↔WSS with SRTP. Each direction got 80–99 % of 20 ms frames over a
4 s call (the first ~0.5 s is microphone start-up). The relay counters
showed 0 dropped packets. CDRs were written for every call.

Two bugs only showed up over a real WAN round trip (~170 ms), and were
fixed and deployed:
- `sip_transaction` ran UDP retransmission timers on TLS/WSS, so a 407
  was sent twice (dart_sip `a334c06`).
- flutter_sip_ua answered the duplicate 407 with a second INVITE
  (`8de79ca`).

`OPTIONS` pings are now answered with 200 (dart_sip `9b932f0`), so SBCs
keep the trunk up.

## Operations

```bash
journalctl -u pabx -f                # live log: registrations, calls, CDRs, media stats
systemctl restart pabx               # after editing /etc/pabx/pabx.yaml
tail /var/lib/pabx/cdr.csv           # call records
certbot renew --dry-run              # check renewal (the hook restarts the PBX)
```

Check that the PBX is stable: when it last started, how often systemd
has restarted it, and whether anything crashed it today (`0` is good).
A crash logs `Unhandled exception` with a stack trace, and systemd
restarts the service.

```bash
systemctl show pabx -p NRestarts -p ActiveEnterTimestamp
journalctl -u pabx --since today | grep -c 'Unhandled exception'
journalctl -u pabx --since today | grep -A 12 'Unhandled exception' | head -40   # the stack trace
```

`NRestarts` counts automatic restarts since the service was last started
by hand (`systemctl restart pabx` resets it).

Upgrade from a development machine (builds the Linux binary, copies it,
restarts):

```bash
deploy/upgrade.sh root@203.0.113.10
```

Add an extension: compute `md5(user:sbc.example.com:password)`, add
`{number: '103', sipUser: ext103, ha1: <hex>}` to `pabx.yaml`, restart.
(A plaintext `password:` also works; the server logs its HA1 to paste
in.) Extensions in the config replace the stored ones on each start.

New server: point DNS at it, then

```bash
dart compile exe --target-os=linux --target-arch=x64 -DPABX_VERSION="$(git describe --always --dirty)" \
  packages/pabx_server/bin/pabx_server.dart -o build/linux/pabx_server
scp -r deploy build/linux/pabx_server root@SERVER:/tmp/
ssh root@SERVER 'bash /tmp/deploy/setup.sh pbx.example.com'
# copy a pabx.yaml based on deploy/pabx.cloud.example.yaml to /etc/pabx/
ssh root@SERVER 'systemctl restart pabx'
```

### Live SIP trace

The PBX can stream every SIP message it sends and receives over an
authenticated WebSocket, for watching calls and Teams OPTIONS as they
happen. It is off unless `pabx.yaml` has a `sipTrace:` section.

```bash
token=$(openssl rand -hex 24)                 # keep this; it is the password
echo -n "$token" | sha256sum                  # goes in the config
```

```yaml
sipTrace:
  port: 8089
  tokenSha256: [<the sha256 above>]
  # tls: true        default: wss with the tls/wss listener's certificate
  # redact: true     default: hide SRTP keys and digest responses
  # maxClients: 4
```

Give each person their own token: list one hash per person in
`tokenSha256`, and revoke someone by deleting theirs and restarting the
PBX. The port can be open to any address (`ufw allow 8089/tcp`), since
only token holders get in and guessers are banned. To limit it to known
addresses instead, use `ufw allow from 192.0.2.7 to any port 8089 proto tcp`.

Then `systemctl restart pabx`. Watch it:

```bash
SIP_TRACE_TOKEN=$token dart run pabx_admin:sip_trace wss://sbc.example.com:8089
SIP_TRACE_TOKEN=$token dart run pabx_admin:sip_trace wss://sbc.example.com:8089 --match 0977123456
```

Any WebSocket client works: connect to `wss://host:8089/sip-trace` with
`Authorization: Bearer <token>`, or add `?token=<token>` where headers
can't be set (browsers). `?match=TEXT` keeps only messages containing
TEXT (a Call-ID, number or IP address); with `redact` on it searches the
redacted text, so a filter can't reveal a hidden key. Each message is one JSON frame:
`time`, `direction` (`in`/`out`), `transport`, `local`, `remote`,
`size`, `firstLine`, `callId`, `message`.

Security: tokens are stored only as SHA-256 hashes and compared in
constant time; an address with 5 wrong tokens in 10 minutes is refused
for 10 minutes and banned by fail2ban (`pabx-trace`) for an hour or more; only `maxClients` watchers at once. Messages reveal phone
numbers, IP addresses and call patterns even when redacted, so give the
token only to people who may see that, and prefer `?token=` only over
`wss` (it can end up in proxy logs). Turn `redact` off only briefly, as
SRTP keys let anyone holding a capture decrypt the call's audio.

### ARI: REST and events

With an `ari:` section the PBX serves `https://host:8088/ari/`: health,
system information, Prometheus metrics and a live event stream
(registrations, calls, CDRs, trunk hosts, scanner detections), the base
for your own applications ([plan](plans/ARI.md),
[API](api/README.md)).

```bash
key=$(openssl rand -hex 24)                   # give it to the program
echo -n "$key" | sha256sum                    # goes in the config
```

```yaml
ari:
  port: 8088
  keys:
    - {name: wallboard, tokenSha256: <the sha256 above>, roles: [read, events]}
```

`ufw allow 8088/tcp` if programs outside the server use it. Then:

```bash
curl -s https://sbc.example.com:8088/ari/health
curl -s -H "Authorization: Bearer $key" https://sbc.example.com:8088/ari/system
ARI_KEY=$key dart run pabx_ari_client:ari_events --url https://sbc.example.com:8088/ari
ARI_KEY=$key dart run pabx_ari_client:ari_wallboard --url https://sbc.example.com:8088/ari
```

The read-only resources (endpoints, device states, channels, bridges,
recent CDRs) are in [docs/api](api/README.md).

Security is as for the trace: keys are stored as SHA-256 hashes and
compared in constant time, each key has roles, an address with 5 bad
keys in 10 minutes is refused for 10 minutes and banned by fail2ban
(`pabx-ari`), and each key is rate limited.

### TURN for browsers

Browsers reach the PBX's media ports directly when UDP gets through. For
those whose network blocks UDP (or only lets out TCP/443-style traffic),
a `turn:` section runs a TURN relay (RFC 8656) in the PBX, over UDP, TCP
and TLS. Its relays reach only the PBX's own RTP ports, never the rest of
the network (other peers get 403). Needs `media: inprocess`.

```bash
openssl rand -hex 32 > /etc/pabx/turn.secret && chmod 600 /etc/pabx/turn.secret
ufw allow 3478 && ufw allow 5349/tcp
```

```yaml
turn:
  udpPort: 3478
  tcpPort: 3478
  tlsPort: 5349          # the tls/wss listener's certificate
  secretFile: turn.secret
```

Credentials are TURN REST, as coturn's `use-auth-secret`: the web app that
gives a browser its SIP account also gives it

```js
{urls: ['turn:sbc.example.com:3478?transport=udp',
        'turn:sbc.example.com:3478?transport=tcp',
        'turns:sbc.example.com:5349'],
 username: `${expiry}:${user}`,             // expiry: unix seconds
 credential: base64(hmacSha1(secret, username))}
```

In flutter_sip_ua's web build that is `SipAccount(iceServers: [IceServer(
urls: [...], username: ..., credential: ...)])`. Its browser extensions
need `srtp: dtls`, so calls to them are offered as WebRTC.

The call's leg stats (`GET /calls/{id}` on the engine, the ARI channel
details) show `selected`: the address the browser's media comes from,
the relay's when it went through TURN.

### Smoke test against the deployment

```bash
cd interop/flutter_sip_ua
flutter test integration_test/remote_call_test.dart -d windows \
  --dart-define=DOMAIN=sbc.example.com \
  --dart-define=A_USER=ext100 --dart-define=A_PASS=... \
  --dart-define=B_USER=ext101 --dart-define=B_PASS=... --dart-define=B_NUMBER=101 \
  --dart-define=A_TRANSPORT=tls --dart-define=B_TRANSPORT=wss --dart-define=SRTP=required
```

## Security notes

- Port 5060 on the internet is scanned constantly (on the reference
  server, a probe every couple of seconds). Every call and registration
  needs digest authentication, and fail2ban bans scanners and password
  guessers (see [Banning SIP scanners](#banning-sip-scanners)). Use long random
  extension passwords (`openssl rand -base64 18`; the reference
  deployment's are 16 random characters). The config holds only HA1 hashes;
  `/etc/pabx/credentials.txt` is root-only.
- Calls from a configured trunk's address (or `sourceSubnets`) are
  trusted without a password. TCP and TLS trunks (Teams) are trusted only
  on their own transport, since a UDP source address can be forged; a
  UDP trunk is trusted by address alone. Only add real carriers. Calls
  from a trunk can reach only `inboundRoutes` numbers.
- There is no toll-fraud protection beyond the dial plan: only add
  outbound rules you mean to allow.
- SSH is attacked constantly (hundreds of password guesses a day).
  `setup.sh` installs fail2ban: 5 failures in 10 minutes ban the address
  for an hour, longer for repeat offenders (`fail2ban-client status
  sshd`). Use a strong root password, change it if it was ever shared,
  and prefer key-only login (`PasswordAuthentication no`) when you can.

## Banning SIP scanners

The PBX recognises two kinds of abuse and logs a `guard` line for each.
fail2ban reads those lines from the journal and blocks the address
with iptables, on every port and protocol (UDP included).

| Log line | Meaning | Jail | Ban |
|---|---|---|---|
| `guard sip scan from IP port N UDP: OPTIONS sip:1@1` | An out-of-dialog request for a host that isn't the PBX (not its domain or addresses), or from a scanner tool (`friendly-scanner`, `sipvicious`, `pplsip`, ...) | `pabx-scan` | First probe; 1 day, doubling for repeat visits up to 4 weeks |
| `guard sip auth-failure from IP port N UDP: REGISTER user "100" -> 401` | Credentials were sent and rejected (wrong password, unknown user). A first challenge or an expired nonce doesn't count. | `pabx-auth` | 5 in 10 minutes; 1 hour, increasing up to 1 week |
| `sip-trace: rejected IP (bad or missing token)` | A wrong or missing token at the [SIP trace](#live-sip-trace) | `pabx-trace` | 5 in 10 minutes; 1 hour, increasing up to 1 week |
| `ari: rejected IP (bad or missing key)` | A wrong or missing key at the [ARI](#ari-rest-and-events) | `pabx-ari` | 5 in 10 minutes; 1 hour, increasing up to 1 week |

Configured trunks (Microsoft Teams) are never reported. The PBX only
observes and logs; fail2ban does the blocking.

`deploy/setup.sh` installs this on a new server. On an existing one:

1. Copy the filters and jails:
   ```bash
   scp deploy/fail2ban/* root@SERVER:/tmp/
   ssh root@SERVER
   install -m 0644 /tmp/pabx-scan.conf /tmp/pabx-auth.conf /tmp/pabx-trace.conf /tmp/pabx-ari.conf /etc/fail2ban/filter.d/
   install -m 0644 /tmp/pabx.local /etc/fail2ban/jail.d/
   ```
2. Add your offices' public addresses to `ignoreip` in
   `/etc/fail2ban/jail.d/pabx.local`, so a phone with a mistyped password
   can't lock the office out (bans cover SSH too).
3. Check that the filters match the PBX's log, then load the jails:
   ```bash
   fail2ban-regex --journalmatch=_SYSTEMD_UNIT=pabx.service systemd-journal \
     /etc/fail2ban/filter.d/pabx-scan.conf        # "Failregex: N total"
   systemctl restart fail2ban
   ```
4. Verify:
   ```bash
   fail2ban-client status pabx-scan               # banned addresses
   fail2ban-client status pabx-auth
   iptables -L INPUT -n --line-numbers | head -4  # f2b-pabx-scan first, protocol all
   iptables -L f2b-pabx-scan -n -v | head         # packets dropped per address
   journalctl -u pabx -f | grep guard             # detections as they happen
   ```

Unban an address: `fail2ban-client set pabx-auth unbanip 192.0.2.7` (or
`pabx-scan`). `fail2ban-client unban --all` clears every jail.

The jails set `protocol = all`. A `banaction` parameter such as
`iptables-allports[protocol=all]` is overridden by the jail's default
`protocol = tcp`, which would leave UDP 5060 open to banned scanners.

A UDP source address can be forged, so someone could get an address
banned by sending a probe "from" it. Trunks are exempt, and `ignoreip`
protects your offices; a banned phone recovers when its ban expires or
when you unban it.

## Microsoft Teams Direct Routing

The intended setup is Teams ⇄ SBC (Direct Routing) ⇄ this PBX ⇄ clients.
What that needs:

1. **A Direct Routing SBC.** Teams only talks to an SBC that meets its
   requirements:
   - SIP over TLS on a public FQDN, and a certificate from a CA in the
     Microsoft Trusted Root Program. The Let's Encrypt certificate this
     guide sets up qualifies (not in GCC High / DoD, which want
     DigiCert).
   - Answering Teams' OPTIONS, and Teams-specific headers.
   - SRTP media.
   - Usually media bypass with ICE-lite.

   dart_pabx can act as one with a `type: teams` trunk: follow
   [TEAMS-SETUP.md](TEAMS-SETUP.md) (requirements in
   [TEAMS-DIRECT-ROUTING.md](TEAMS-DIRECT-ROUTING.md)): FQDN Contact,
   TLS client certificate, OPTIONS pings with failover, SRTP ⇄ RTP. It
   is not yet proven against a real tenant, and Microsoft supports only
   certified SBCs (e.g. AudioCodes Mediant VE/SE, Ribbon, Oracle); a
   Kamailio + rtpengine SBC is another option.
2. **The SBC as a trunk on this PBX**, over TLS to port 5061:
   ```yaml
   trunks:
     - {id: sbc, host: <sbc host or IP>, port: 5061, transport: tls}
   inboundRoutes:
     - {number: '+260211000100', target: '100'}   # Teams users' DIDs -> extensions
   dialplan:
     outboundRules:
       - {name: teams, pattern: '_+.', trunk: sbc} # numbers to send to Teams/PSTN
   ```
   The PBX trusts calls whose source IP matches the trunk host, so the
   SBC must send from that address. It answers the SBC's OPTIONS pings.
3. **Host names.** If the PBX and a separate Teams SBC are both
   deployed, give each its own name (e.g. `pbx.example.com` and
   `sbc.example.com`) and certificate; the SBC's is the FQDN configured
   in Teams. Teams sending Direct Routing traffic straight to the PBX
   will not work.

The numbering plan (which DIDs map to which extensions, and which dialled
numbers go to Teams) is still to be decided.
