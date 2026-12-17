# Connecting dart_pabx to Microsoft Teams (Direct Routing)

A step-by-step guide to running dart_pabx as the Session Border Controller
(SBC) for Microsoft Teams Direct Routing: Teams users and the PBX's
extensions call each other, with dart_pabx carrying SIP over TLS and
converting media between the phones' RTP and Teams' SRTP.

Names used below are placeholders: replace `sbc.example.com` with your
SBC's host name, `example.com` with your Microsoft 365 domain,
`203.0.113.10` with the server's public IP, and `+15550100`-style numbers
with your own.

What dart_pabx implements, and what it doesn't yet, is tracked in
[TEAMS-DIRECT-ROUTING.md](TEAMS-DIRECT-ROUTING.md). Microsoft supports
Direct Routing only with certified SBCs; dart_pabx is not certified, so
Microsoft may decline support cases that involve it.

```text
 Teams clients ── Microsoft 365 ── SIP/TLS 5061 + SRTP ── dart_pabx (SBC) ── SIP + RTP/SRTP ── phones
                  sip / sip2 / sip3.pstnhub.microsoft.com   sbc.example.com      UDP/TCP/TLS/WSS
                  media processors 52.112.0.0/14, 52.120.0.0/14
```

## 1. Prerequisites

| What | Notes |
|---|---|
| A Linux server with a public IP | Ubuntu 24.04, 1 vCPU, 512 MB plus swap is enough for a few calls. Set up as in [DEPLOY.md](DEPLOY.md) (`deploy/setup.sh`): systemd service, firewall, certificate |
| An SBC host name in a verified Microsoft 365 domain | `sbc.example.com`, where `example.com` (or the subdomain itself) is a verified domain in the tenant. `*.onmicrosoft.com` can't be used. A new domain needs one user with a UPN in it and a Teams licence before the SBC can be paired; provisioning can take up to 24 hours |
| Public DNS | An A record `sbc.example.com → 203.0.113.10` |
| Teams Phone licences | For each Teams user who calls through the PBX, plus Microsoft Teams |
| Microsoft Teams PowerShell | `Install-Module MicrosoftTeams`, then `Connect-MicrosoftTeams` as a Teams administrator |

## 2. Certificate

Teams accepts any certificate that:
- names the SBC FQDN (CN or SAN; wildcards like `*.example.com` work),
- chains to a CA in the Microsoft Trusted Root Program,
- has the Server Authentication EKU,
- has a key of at least 2048 bits (RSA).

Let's Encrypt qualifies (its root ISRG Root X1 is in the program), except in
GCC High / DoD tenants, which accept DigiCert roots only. Ask for an **RSA
2048** certificate: certbot's default ECDSA certificates chain to ISRG
Root X2 instead. `deploy/setup.sh` does this:

```bash
certbot certonly --standalone --non-interactive --agree-tos \
  --register-unsafely-without-email -d sbc.example.com \
  --key-type rsa --rsa-key-size 2048
```

The certbot deploy hook (`deploy/pabx-cert-hook`, installed as
`/etc/letsencrypt/renewal-hooks/deploy/pabx`) copies each renewed
certificate to `/etc/pabx/tls/` and restarts the PBX. Port 80 must stay
open for renewals.

To switch an existing ECDSA certificate to RSA:

```bash
certbot certonly --standalone --non-interactive --cert-name sbc.example.com \
  -d sbc.example.com --key-type rsa --rsa-key-size 2048 --force-renewal
```

Check it:

```bash
openssl x509 -in /etc/pabx/tls/fullchain.pem -noout -subject -issuer -enddate \
  -ext subjectAltName,extendedKeyUsage
openssl x509 -in /etc/pabx/tls/fullchain.pem -noout -text | grep 'Public-Key'   # (2048 bit)
echo | openssl s_client -connect 127.0.0.1:5061 -servername sbc.example.com 2>/dev/null \
  | grep -E '^ *[0-9] s:|^ *i:'        # ends at ISRG Root X1
certbot renew --dry-run --cert-name sbc.example.com
```

A certificate from a commercial CA works the same way: put the
certificate followed by its CA bundle in `/etc/pabx/tls/fullchain.pem`,
the key in `privkey.pem` (group `pabx`, mode 0640), and remove the
certbot deploy hook so renewals don't overwrite it.

The PBX uses the same certificate as a TLS **client** when it connects to
Teams; Teams checks it against the FQDN in the PBX's Contact header.

## 3. Trusting Teams' certificate

Teams' SIP servers present certificates that chain to **DigiCert Global
Root CA**. Current Linux CA bundles (for example Ubuntu's
`ca-certificates` 20261130) no longer include that root, so outbound TLS
to Teams fails with:

```text
HandshakeException: ... CERTIFICATE_VERIFY_FAILED: unable to get local issuer certificate
```

[`deploy/teams-roots.pem`](../deploy/teams-roots.pem) holds the roots
Microsoft's services use: DigiCert Global Root CA, DigiCert Global Root
G2 and Microsoft RSA Root Certificate Authority 2017, each with its
SHA-256 fingerprint. `deploy/setup.sh` installs it as
`/etc/pabx/tls/teams-roots.pem`; the PBX trusts it through
`pbx.tlsTrustedCertificates` (step 5), on top of the system roots.

Check the fingerprints, and that all three Teams servers verify with it:

```bash
openssl crl2pkcs7 -nocrl -certfile /etc/pabx/tls/teams-roots.pem \
  | openssl pkcs7 -print_certs -noout | grep subject
for h in sip sip2 sip3; do
  echo -n "$h: "
  echo | openssl s_client -connect $h.pstnhub.microsoft.com:5061 \
    -servername $h.pstnhub.microsoft.com -CAfile /etc/pabx/tls/teams-roots.pem \
    -verify_hostname $h.pstnhub.microsoft.com 2>&1 | grep 'Verify return code'
done                                   # each: 0 (ok)
```

## 4. Firewall

| Direction | Port | From / to | Why |
|---|---|---|---|
| In | 5061/tcp | 52.112.0.0/14, 52.120.0.0/14 | Teams' SIP connections to the SBC (and TLS phones) |
| Out | 5061/tcp | `sip*.pstnhub.microsoft.com` | The SBC's SIP connections and OPTIONS pings to Teams |
| In | 10000–20000/udp (`rtpPorts`) | 52.112.0.0/14, 52.120.0.0/14, phones | Media from Teams' media processors and from phones |
| Out | 3478–3481, 49152–53247/udp | Teams media processors | Media to Teams |
| In | 80/tcp | Let's Encrypt | Certificate renewal (standalone) |

With ufw's default outbound policy (allow), `deploy/setup.sh`'s rules
(22, 80, 5060/udp, 5061/tcp, 443/tcp, the RTP range) cover all of it.
To admit only Teams on 5061, replace the 5061 rule with one per Microsoft
range, but then TLS phones need another port.

fail2ban bans SIP scanners and password guessers on every port
([DEPLOY.md](DEPLOY.md#banning-sip-scanners)). Teams' addresses are
configured trunks, so the PBX never reports them.

## 5. PBX configuration

In `/etc/pabx/pabx.yaml` (full example:
[`deploy/pabx.cloud.example.yaml`](../deploy/pabx.cloud.example.yaml)):

```yaml
pbx:
  domain: sbc.example.com              # the SBC FQDN = certificate name = Contact host
  bindAddress: 0.0.0.0
  advertiseAddress: 203.0.113.10       # public IP, put in SDP
  listeners:
    - {transport: udp, port: 5060}     # phones
    - {transport: tls, port: 5061, certificate: /etc/pabx/tls/fullchain.pem, privateKey: /etc/pabx/tls/privkey.pem}
    - {transport: wss, port: 443, certificate: /etc/pabx/tls/fullchain.pem, privateKey: /etc/pabx/tls/privkey.pem}
  media: inprocess                     # required: converts phones' RTP <-> Teams' SRTP
  rtpPorts: 10000-20000
  tlsTrustedCertificates: [/etc/pabx/tls/teams-roots.pem]

dialplan:
  outboundRules:
    # Numbers dialled as +E164 go to Teams (Teams users' Direct Routing numbers).
    - {name: teams, pattern: '_+.', trunk: teams}

extensions:
  # callerId: what Teams users see, and can call back; use the
  # extension's +E164 number.
  - {number: '100', sipUser: ext100, ha1: <md5 hex>, callerId: '+15550100'}

trunks:
  - {id: teams, type: teams}

inboundRoutes:
  # Numbers Teams sends to the SBC -> extensions.
  - {number: '+15550100', target: '100'}
```

`type: teams` fills in:

| Field | Value | Meaning |
|---|---|---|
| `host`, `failoverHosts` | `sip.pstnhub.microsoft.com`, then `sip2`, `sip3` | Tried in order; the next on 5xx, timeout or no connection |
| `port`, `transport` | 5061, `tls` | |
| `sourceSubnets` | 52.112.0.0/14, 52.120.0.0/14 | INVITEs from these are the Teams trunk, trusted without a digest challenge |
| `srtp` | `required` | Teams' media is SDES-SRTP; with `media: inprocess` the PBX converts for RTP phones |
| `fqdnContact`, `contactHost` | `true`, `pbx.domain` | Contact `<sip:pbx@sbc.example.com:5061;transport=tls>` and From host toward Teams (an IP Contact gets 403) |
| `userPhone` | `true` | `sip:+15550199@…;user=phone` |
| `allowRefer` | `false` | REFER is not listed in `Allow`, so Teams carries out transfers itself |
| `optionsIntervalSeconds` | 60 | OPTIONS pings to each Teams host; hosts that don't answer are tried last |

Each can be overridden on the trunk, e.g. `contactHost` if the PBX's SIP
domain differs from the SBC FQDN, or `callerId` for calls from callers
without one.

Restart and watch the log:

```bash
systemctl restart pabx
journalctl -u pabx -f
```

The start-up line lists `1 trunks`. The trunk monitor logs only changes:
`trunk teams host sip2.pstnhub.microsoft.com down (timeout)` and later
`... up`. No such lines means every Teams host answers.

## 6. Teams configuration

In Teams PowerShell (`Connect-MicrosoftTeams` first). The cmdlets below
are Microsoft's; names like `pbx` are free to choose.

**Pair the SBC:**

```powershell
New-CsOnlinePSTNGateway -Fqdn sbc.example.com -SipSignalingPort 5061 `
  -MaxConcurrentSessions 20 -ForwardCallHistory $true -Enabled $true
Get-CsOnlinePSTNGateway -Identity sbc.example.com
```

Leave media bypass off (the default): dart_pabx relays media
(non-bypass).

**Route calls from Teams to the SBC.** A PSTN usage, a voice route with
the numbers the PBX serves, and a voice routing policy:

```powershell
Set-CsOnlinePstnUsage -Identity Global -Usage @{Add = "pbx"}
New-CsOnlineVoiceRoute -Identity "pbx-extensions" -NumberPattern '^\+155501\d\d$' `
  -OnlinePstnGatewayList sbc.example.com -Priority 1 -OnlinePstnUsages "pbx"
New-CsOnlineVoiceRoutingPolicy -Identity "pbx" -OnlinePstnUsages "pbx"
Grant-CsOnlineVoiceRoutingPolicy -Identity user@example.com -PolicyName "pbx"
```

Use a `-NumberPattern` that matches the numbers in `inboundRoutes` (or
`.*` to send every number to the PBX, e.g. when it also reaches a
carrier).

**Give Teams users numbers the PBX can call:**

```powershell
Set-CsPhoneNumberAssignment -Identity user@example.com `
  -PhoneNumber "+15550199" -PhoneNumberType DirectRouting
```

Policy and number changes can take a while to reach the clients.

## 7. Verify

**On the server:**

```bash
systemctl is-active pabx
journalctl -u pabx --since -5min -o cat | grep -E 'error|trunk'   # nothing bad
ss -tn state established '( dport = :5061 or sport = :5061 )'    # connections with 52.11x.x.x
```

Once paired you see TLS connections both ways with each Teams region:
the PBX's to port 5061 of `sip`, `sip2` and `sip3`, and Teams' to the
PBX's 5061.

**In the Teams admin center**, Voice → Direct Routing → SBCs →
`sbc.example.com`: **TLS connectivity status** and **SIP OPTIONS status**
should both be *Active* a few minutes after the first pings. Microsoft's
health dashboard shows the same.

**Test calls:**
1. Register a softphone as extension 100 (user `ext100`, domain
   `sbc.example.com`).
2. Call a Teams user: dial their number, e.g. `+15550199`. The Teams
   client rings and shows `+15550100` (extension 100's `callerId`).
3. From the Teams client, call `+15550100`: the softphone rings.
4. Check two-way audio, hold/resume, and hang-up from both sides. The
   CDR (`/var/lib/pabx/cdr.csv`) has `teams` in its `from_trunk` or
   `to_trunk` column.

## 8. How calls flow

**Teams user → extension**
1. Teams sends `INVITE sip:+15550100@sbc.example.com:5061;user=phone`
   over TLS from 52.112.0.0/14 or 52.120.0.0/14, with SRTP SDP.
2. The PBX identifies the Teams trunk by source address (no digest
   challenge), looks `+15550100` up in `inboundRoutes` and rings
   extension 100's devices, with the caller shown as their `+E164`.
3. The media engine answers Teams with SRTP and offers the phone plain
   RTP (or SRTP if the phone requires it), and relays between them.
4. Responses to Teams carry the FQDN Contact and no REFER in `Allow`.

**Extension → Teams user**
1. The phone dials `+15550199`; the `_+.` rule picks the Teams trunk.
2. The PBX sends `INVITE sip:+15550199@sip.pstnhub.microsoft.com:5061;transport=tls;user=phone`
   with `From: <sip:+15550100@sbc.example.com;user=phone>`, the FQDN
   Contact, and SRTP in the SDP. It tries `sip`, then `sip2`, then
   `sip3` on failure, preferring hosts that answer pings.
3. Teams answers 180s and a 183 with SDP (its media processor plays
   ringback); the PBX relays the 183's media to the phone, then the 200.

**Transfers:** a Teams user transfers inside Teams (the PBX never sees a
REFER). An extension transfers with its phone's transfer button; the PBX
carries it out and keeps the Teams leg's media where it was.

## 9. Another PBX or IVR behind the SBC

```text
Teams ⇄ sbc.example.com (dart_pabx) ⇄ TLS, registered ⇄ Asterisk IVR (private network)
```

A PBX or IVR that can't be reached from the internet (e.g. an Asterisk
on `10.x.x.x`) registers to dart_pabx over TLS, like a phone, as an
extension marked `trunk: true`. dart_pabx sends its calls back over that
connection, so no inbound port is needed on the IVR side.

What `trunk: true` changes for that extension:
- **Calls to it** carry the dialled number in the Request-URI and `To`
  (`sip:4321@…`), so the other PBX's dial plan sees `${EXTEN}` = `4321`.
- **Calls from it** may use any `From` user (the digest user must still
  be the extension's `sipUser`). The caller's number in
  `P-Asserted-Identity` (or else `From`) is passed on as the caller ID,
  also toward Teams.

Numbers served by the other PBX are listed in `dialplan.pbxRoutes`:

```yaml
extensions:
  - {number: '200', sipUser: ivr-trunk, ha1: <md5(ivr-trunk:sbc.example.com:password)>, trunk: true, displayName: IVR}
dialplan:
  pbxRoutes:
    # 4- and 5-digit numbers (dialled in Teams or on an extension) go to the IVR.
    - {name: ivr4, pattern: '_XXXX', target: '200'}
    - {name: ivr5, pattern: '_XXXXX', target: '200'}
    # Only from Teams: {pattern: ..., target: '200', from: teams}
  outboundRules:
    - {name: teams, pattern: '_+.', trunk: teams}   # the IVR reaches Teams users by +E164
```

Routes are tried after extensions and DIDs, in order, with optional
`strip` / `prepend` as for outbound rules; a PBX's own numbers never
route back to it. In Teams, the voice route's `-NumberPattern` must
include these numbers (e.g. `'^\d{4,5}$'`) so Teams sends them to the
SBC.

**Asterisk (PJSIP) side.** Use the SBC's FQDN everywhere (the bare
domain may be a different server), and the PBX domain in the
registration's `client_uri` (the registrar serves only that domain):

```ini
[transport-tls-out]
type = transport
protocol = tls
bind = 0.0.0.0
method = tlsv1_2
verify_server = yes                  ; the SBC has a public certificate

[sbc-trunk]
type = registration
transport = transport-tls-out
outbound_auth = sbc-trunk-auth
server_uri = sip:sbc.example.com:5061;transport=tls
client_uri = sip:ivr-trunk@sbc.example.com
contact_user = ivr-trunk
retry_interval = 60
forbidden_retry_interval = 600
expiration = 3600

[sbc-trunk-auth]
type = auth
auth_type = userpass
username = ivr-trunk
password = <password>

[sbc-trunk]
type = endpoint
transport = transport-tls-out
context = from-sbc
disallow = all
allow = ulaw,alaw,g722              ; dart_pabx relays/translates these
outbound_auth = sbc-trunk-auth
aors = sbc-trunk
from_domain = sbc.example.com        ; no from_user: From carries the caller's number
send_pai = yes
trust_id_outbound = yes
direct_media = no
rtp_symmetric = yes
force_rport = yes
rewrite_contact = yes
media_encryption = sdes

[sbc-trunk]
type = aor
contact = sip:sbc.example.com:5061;transport=tls
qualify_frequency = 60

[sbc-trunk]
type = identify
endpoint = sbc-trunk
match = sbc.example.com
```

```ini
[from-sbc]
exten => _X.,1,NoOp(From SBC: ${CALLERID(num)} -> ${EXTEN})
 same => n,Goto(internal,${EXTEN},1)

; Calls to Teams users, by their Direct Routing number:
exten => _+X.,1,Dial(PJSIP/${EXTEN}@sbc-trunk)
```

Check on the SBC: `journalctl -u pabx | grep 'registered 200'`; on
Asterisk: `pjsip show registrations` (Registered) and
`pjsip show contacts` (Avail).

## 10. Hosting several customers (carrier and derived trunks)

One SBC can serve many customers, each with its own Microsoft tenant,
the way Microsoft documents for carriers
([Configure an SBC for multiple tenants](https://learn.microsoft.com/en-us/microsoftteams/direct-routing-sbc-multiple-tenants);
design: [plans/MULTITENANCY.md](plans/MULTITENANCY.md), D-017). Each
customer is a **tenant** of the PBX: its DIDs from your carrier reach
its Teams users, and its Teams users call out through your carrier. A
tenant may also have its own phones; architecture and all tenant
settings: [manual chapter 9](manual/09-MULTITENANCY.md).

**DNS and certificate.** A base domain for the SBC, say
`sbc1.example.com` (your carrier trunk), and one name per customer under
it, `<tenant id>.sbc1.example.com`, all resolving to the SBC. One
certificate covering both `sbc1.example.com` and `*.sbc1.example.com`
(Let's Encrypt can issue it with a DNS-01 challenge).

**PBX configuration:**

```yaml
pbx:
  domain: sbc1.example.com
  tenantBaseDomain: sbc1.example.com   # derived trunks: <id>.sbc1.example.com
  # listeners, media: inprocess, ... as in section 5

trunks:                                # the platform's, shared by every tenant
  - {id: teams, type: teams}           # one keepalive per SBC, as Microsoft wants
  - {id: carrier, host: 203.0.113.5, countryCode: '260'}

tenants:
  - id: nexus                          # its derived trunk: nexus.sbc1.example.com
    name: Nexus
    dialplan:
      outboundRules:                   # its Teams users' calls out
        - {pattern: '_+.', trunk: carrier}
    inboundRoutes:                     # its numbers: carrier -> its Teams
      - {number: '+260211000500', trunk: teams}
    cdr: {webhook: 'https://billing.nexus.example/cdr'}   # its own records

ari:
  keys:                                # a key for the customer's own apps:
    - {name: nexus-crm, tokenSha256: <64 hex>, roles: [read, events, calls], tenant: nexus}
```

What the PBX does for a tenant:

- **Calls to Teams** carry the tenant's FQDN in Contact (and From):
  `<sip:pbx@nexus.sbc1.example.com:5061;transport=tls>`. Microsoft finds
  the customer by that name, not by the number.
- **Calls from Teams** are the tenant's whose FQDN they are addressed to
  (`sip:+260977…@nexus.sbc1.example.com`); the PBX answers with that
  FQDN. An FQDN under the base domain with no such tenant gets 404.
- **Calls from the carrier** belong to the tenant that owns the dialled
  DID (a DID belongs to one tenant only). An inbound route with `trunk:`
  sends the DID on to that trunk.
- Each tenant has its own dial plan; the platform's trunks are available
  to every tenant's rules. A trunk call only dials out on other numbers
  when the trunk has `dialOut` (`type: teams` has it; carriers don't, so
  nobody can relay calls through the SBC).
- CDRs carry the tenant (`tenant` in the JSON); a tenant's `cdr:` gets
  only its own records. An ARI key with `tenant:` sees and controls only
  that tenant's calls, events and records. Metrics count calls per
  tenant (`pabx_tenant_calls`, `pabx_tenant_calls_started_total`).

**Per customer, in the customer's Microsoft tenant** (a Global
Administrator does this):

1. Add the domain `nexus.sbc1.example.com` (Microsoft 365 admin center,
   Setup → Domains) and activate it with one licensed user or resource
   account whose UPN uses it.
2. In the carrier tenant (yours), the carrier trunk exists once:
   `New-CsOnlinePSTNGateway -Fqdn sbc1.example.com ...` (section 6).
3. In the customer's tenant, add the **derived trunk** to a voice route
   without creating it:

   ```powershell
   New-CsOnlineVoiceRoute -Identity "to-sbc" -NumberPattern '.*' `
     -OnlinePstnGatewayList nexus.sbc1.example.com -Priority 1 `
     -OnlinePstnUsages "sbc"
   ```

   and give its users a voice routing policy with that usage and their
   phone numbers (`Set-CsPhoneNumberAssignment ... -PhoneNumberType
   DirectRouting`).

Microsoft sends OPTIONS only for the carrier trunk and applies its
health to every derived trunk. Number translation rules on the carrier
trunk don't apply to derived trunks: normalise numbers in each tenant's
dial plan.

## 11. Troubleshooting

To see the SIP exchanged with Teams as it happens, enable the live SIP
trace ([DEPLOY.md](DEPLOY.md#live-sip-trace)) and watch with
`--match sip.pstnhub.microsoft.com`.

| Symptom | Cause and fix |
|---|---|
| `CERTIFICATE_VERIFY_FAILED: unable to get local issuer certificate` in the PBX log | The server doesn't trust Teams' root: install `teams-roots.pem` and set `tlsTrustedCertificates` (step 3) |
| `trunk teams host … down (timeout)` | 5061 outbound blocked, or DNS. Test with `openssl s_client` (step 3) |
| Admin center: TLS connectivity inactive | Teams can't connect in or doesn't accept the certificate: 5061/tcp open from Microsoft's ranges, certificate names the FQDN, RSA 2048, chain to a trusted root (step 2), complete chain in `fullchain.pem` |
| Admin center: SIP OPTIONS inactive | The PBX isn't pinging (no `type: teams` trunk, or `optionsIntervalSeconds: 0`), or `pbx.domain` / `contactHost` isn't the paired FQDN |
| Teams answers the PBX with 403 | Contact or From host is not the paired FQDN: check `pbx.domain` / `contactHost` |
| A Teams call to an extension gets 404 | No `inboundRoutes` entry for the dialled number |
| An extension's call to Teams gets 404 | The Teams user has no Direct Routing number, or the number isn't `+E164` |
| An extension's call to Teams gets 488 | `media` isn't `inprocess`, so the PBX can't convert the phone's RTP to SRTP |
| Calls connect but there is no audio | RTP ports (`rtpPorts`) blocked inbound, or `advertiseAddress` isn't the public IP |
| Calls from Teams are challenged (407) | The source address isn't in the trunk's `sourceSubnets`, or the INVITE didn't come over TLS (a TLS trunk is trusted only on TLS, since UDP sources can be forged) |
| The IVR's registration gets 403 | `client_uri` host isn't the PBX domain, or the digest user isn't the extension's `sipUser` |
| The IVR's registration never arrives | `server_uri` points at the bare domain (a different server) instead of the SBC FQDN |
| The IVR sees every call as `ivr-trunk` | The extension lacks `trunk: true` |
| A Teams call to an IVR number gets 404 | No `pbxRoutes` entry matches it |
| The certificate was renewed but the PBX still serves the old one | The certbot deploy hook is missing: it copies to `/etc/pabx/tls/` and restarts the PBX |
