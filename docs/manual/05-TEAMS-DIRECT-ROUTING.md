# 5. 🟪 Microsoft Teams Direct Routing

In this chapter you connect the SBC to Microsoft Teams, so Teams users
and the PBX's extensions can call each other. You configure the PBX side,
pair the SBC in Teams, set up voice routing, and verify it in the Teams
admin center.

The full reference, including every field and an Asterisk IVR example,
is [TEAMS-SETUP.md](../TEAMS-SETUP.md). Requirements met and open gaps
are in [TEAMS-DIRECT-ROUTING.md](../TEAMS-DIRECT-ROUTING.md).

> Microsoft supports Direct Routing only with certified SBCs. dart_pabx
> is not certified, so Microsoft may decline support cases that involve
> it.

## 🧭 How it fits together

```text
 Teams client ─ Microsoft 365 ─ sip.pstnhub.microsoft.com (and sip2, sip3)
                                   │ SIP over TLS 5061, both directions
                                   │ media: SRTP from 52.112.0.0/14, 52.120.0.0/14
                                   ▼
                       sbc.example.com (dart_pabx) ─ RTP or SRTP ─ phones
```

- **Signalling** is SIP over TLS on 5061. Both sides open connections:
  Teams connects to the SBC, and the SBC to `sip`, `sip2` and `sip3`.
  Each side checks the other's certificate.
- **Pings.** The SBC sends OPTIONS to each Teams proxy every minute, and
  Teams pings back. That is how the admin center decides the SBC is
  *Active*.
- **Media** is SRTP. The PBX's relay (`media: inprocess`) converts it to
  plain RTP for phones that don't support SRTP.
- **Identity.** Teams only accepts the SBC's host name: in the
  certificate, in the Contact header, and in the From host. An IP
  address in the Contact gets `403`.

## 1️⃣ Certificate and trust (done by setup.sh)

Check what chapter 4 installed:

```bash
# openssl x509 -in /etc/pabx/tls/fullchain.pem -noout -subject -issuer -enddate
# openssl x509 -in /etc/pabx/tls/fullchain.pem -noout -text | grep 'Public-Key'      # (2048 bit)
# for h in sip sip2 sip3; do
    echo -n "$h: "; echo | openssl s_client -connect $h.pstnhub.microsoft.com:5061 \
      -servername $h.pstnhub.microsoft.com -CAfile /etc/pabx/tls/teams-roots.pem 2>&1 \
      | grep 'Verify return code'
  done                                     # each: 0 (ok)
```

The first two lines check **your** certificate, which Teams verifies:
it must name `sbc.example.com`, be RSA 2048, and chain to ISRG Root X1.
The loop checks that the server can verify **Teams'** certificates.
Their root, DigiCert Global Root CA, is missing from current Linux
bundles, hence `teams-roots.pem`.

## 2️⃣ PBX configuration

Add to `/etc/pabx/pabx.yaml` (the chapter 3 lab config already has it):

```yaml
pbx:
  domain: sbc.example.com          # must be the FQDN Teams pairs with
  media: inprocess                 # required: RTP <-> SRTP
  tlsTrustedCertificates: [/etc/pabx/tls/teams-roots.pem]
  # plus the tls listener on 5061 from chapter 3

dialplan:
  outboundRules:
    - {name: teams, pattern: '_+.', trunk: teams}     # +E164 numbers go to Teams

extensions:
  - {number: '100', sipUser: ext100, ha1: <hex>, callerId: '+15550100'}   # Teams shows and calls back this

trunks:
  - {id: teams, type: teams}

inboundRoutes:
  - {number: '+15550100', target: '100'}               # Teams calls +15550100 -> extension 100
```

`type: teams` fills in everything Teams needs: the three proxies with
failover, port 5061 over TLS, Microsoft's source subnets (trusted without
a password), SRTP required, the FQDN Contact, `user=phone`, no REFER
offered, and OPTIONS pings every 60 seconds.

```bash
# systemctl restart pabx
# journalctl -u pabx -n 20 -o cat --no-pager | grep -E 'trunk|error'
```

The start-up line now says `1 trunks`. The trunk monitor only logs
changes, so no `trunk teams host ... down` lines means all three proxies
answer.

## 3️⃣ Pair the SBC in Teams

In PowerShell on your PC, as a Teams administrator:

```powershell
PS> Install-Module MicrosoftTeams          # once
PS> Connect-MicrosoftTeams
PS> New-CsOnlinePSTNGateway -Fqdn sbc.example.com -SipSignalingPort 5061 `
      -MaxConcurrentSessions 20 -ForwardCallHistory $true -Enabled $true
PS> Get-CsOnlinePSTNGateway -Identity sbc.example.com
```

Leave media bypass off (the default): the SBC relays the media.

## 4️⃣ Voice routing

Tell Teams which numbers go to the SBC, and allow users to use that route:

```powershell
PS> Set-CsOnlinePstnUsage -Identity Global -Usage @{Add = "pbx"}
PS> New-CsOnlineVoiceRoute -Identity "pbx-extensions" -NumberPattern '^\+155501\d\d$' `
      -OnlinePstnGatewayList sbc.example.com -Priority 1 -OnlinePstnUsages "pbx"
PS> New-CsOnlineVoiceRoutingPolicy -Identity "pbx" -OnlinePstnUsages "pbx"
PS> Grant-CsOnlineVoiceRoutingPolicy -Identity user@example.com -PolicyName "pbx"
```

`-NumberPattern` must cover the numbers in your `inboundRoutes`.

Give each Teams user a Direct Routing number, which extensions dial to
reach them:

```powershell
PS> Set-CsPhoneNumberAssignment -Identity user@example.com `
      -PhoneNumber "+15550199" -PhoneNumberType DirectRouting
```

Policy and number changes can take a while (sometimes hours) to reach
the Teams clients.

## 5️⃣ Verify

**On the server:**

```bash
# ss -tn state established '( dport = :5061 or sport = :5061 )'   # connections with 52.11x.x.x
```

**In the Teams admin center** → Voice → Direct Routing → SBCs →
`sbc.example.com`: **TLS connectivity status** and **SIP OPTIONS
status** should both turn *Active* within minutes of the first pings.

**With the live SIP trace** ([chapter 8](08-MONITORING-AND-TROUBLESHOOTING.md)),
watch the pings go out and the `200 OK`s come back:

```bash
$ SIP_TRACE_TOKEN=... dart run pabx_admin:sip_trace wss://sbc.example.com:8089 --match pstnhub
```

## 6️⃣ Test calls

| # | Test | Expected |
|---|---|---|
| 1 | Extension 100 dials the Teams user's `+15550199` | The Teams client rings, showing `+15550100` |
| 2 | Answer; talk both ways for a minute | Audio both ways; nothing cuts out |
| 3 | The Teams user calls `+15550100` | Extension 100 rings, showing the Teams user's number |
| 4 | Hold and resume from each side | Audio resumes |
| 5 | Hang up from each side | Both sides clear; one CDR per call with `teams` in `to_trunk` or `from_trunk` |
| 6 | The Teams user transfers the call to another Teams user | Teams carries out the transfer itself; audio continues |
| 7 | Extension 100 transfers a Teams call to extension 101 | 101 talks to the Teams user |

Record the results in the acceptance checklist in
[chapter 7](07-TESTING.md).

## 🏢 Another PBX or IVR behind the SBC

A PBX that can't be reached from the internet (an Asterisk IVR on a
private network, say) registers to the SBC over TLS like a phone, as an
extension with `trunk: true`. The SBC sends its calls back over that
connection, so no inbound port is needed on its side. Its numbers are
routed with `pbxRoutes`:

```yaml
extensions:
  - {number: '200', sipUser: ivr-trunk, ha1: <hex>, trunk: true, displayName: IVR}
dialplan:
  pbxRoutes:
    - {name: ivr, pattern: '_XXXX', target: '200'}    # 4-digit numbers go to the IVR
```

The Teams voice route must then include those numbers (e.g.
`'^\d{4}$'`). The Asterisk PJSIP configuration is in
[TEAMS-SETUP.md §9](../TEAMS-SETUP.md).

## 🧯 When it doesn't work

| Symptom | Likely cause |
|---|---|
| `CERTIFICATE_VERIFY_FAILED` in the log | `teams-roots.pem` missing, or `tlsTrustedCertificates` not set |
| TLS connectivity *Inactive* | 5061 blocked from Microsoft, or your certificate is wrong (name, RSA 2048, full chain) |
| SIP OPTIONS *Inactive* | No `type: teams` trunk, or `pbx.domain` isn't the paired FQDN |
| Teams answers `403` | Contact or From host isn't the paired FQDN |
| Extension → Teams gets `404` | The Teams user has no Direct Routing number |
| Extension → Teams gets `488` | `media` isn't `inprocess` |
| Teams → extension gets `404` | No `inboundRoutes` entry for that number |
| Connected, no audio | RTP ports blocked, or `advertiseAddress` isn't the public IP |

The full table is in [TEAMS-SETUP.md §11](../TEAMS-SETUP.md#11-troubleshooting).
To serve several customers' Microsoft tenants from one SBC, see
[TEAMS-SETUP.md §10](../TEAMS-SETUP.md#10-hosting-several-customers-carrier-and-derived-trunks).

## ✅ Checkpoint

- The admin center shows the SBC *Active* for TLS and SIP OPTIONS.
- Calls work both ways between an extension and a Teams user, with
  audio, hold and hang-up from either side.

---

[< Deploying to a cloud server](04-DEPLOYMENT.md) | [Next: Security >](06-SECURITY.md)
