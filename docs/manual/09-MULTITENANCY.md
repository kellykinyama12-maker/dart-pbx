# 9. 🏢 Multitenancy: one PBX, many customers

One dart_pabx server can serve several customers, each a **tenant**
with its own numbers, phones, dial plan, call records and API keys,
kept apart from the others. This chapter explains how that works inside
the PBX and how to configure it.

Use it when:
- you host Microsoft Teams Direct Routing for several customers on one
  SBC (each customer has its own Microsoft tenant);
- you give several companies their own extensions on one server, where
  extension `100` can exist in each of them.

A server with no `tenants:` section is a single-tenant PBX exactly as in
the earlier chapters. Nothing in this chapter changes it.

Design and rationale: [plans/MULTITENANCY.md](../plans/MULTITENANCY.md)
and decision D-017 in [DECISIONS.md](../DECISIONS.md). The Microsoft
side of hosting: [TEAMS-SETUP.md §10](../TEAMS-SETUP.md#10-hosting-several-customers-carrier-and-derived-trunks).

## 🧭 Concepts

| Term | Meaning |
|---|---|
| **Tenant** | A customer. An **id** (a lower-case DNS label such as `nexus`) and a display **name**. It owns extensions, DIDs, trunks, a dial plan and CDR destinations. |
| **Default tenant** | The top-level configuration (`pbx.domain`, `extensions`, `dialplan`, …), with id `default`. It always exists and is also the **platform**: its trunks are shared by every tenant. |
| **Domains** | Host names a tenant's SIP traffic is matched by. The first is its phones' SIP domain and digest **realm**. A tenant without domains has no phones (Teams-only). |
| **Base domain** | `pbx.tenantBaseDomain`: the SBC's own name for Teams hosting, for example `sbc1.example.com`. |
| **Derived FQDN** | `<tenant id>.<base domain>`, for example `nexus.sbc1.example.com`. Microsoft calls it the customer's **derived trunk**. It is not configured; it follows from the id. |
| **Platform trunk** | A trunk in the top-level `trunks:` list, usable by every tenant's outbound rules (a carrier, the Teams trunk). |
| **Tenant trunk** | A trunk in a tenant's own `trunks:` list, usable only by that tenant. |

Three rules hold everywhere:

1. **A tenant is found by name, never by number alone.** The PBX looks
   at host names (a derived FQDN, a phone's domain) and only then at the
   owner of a dialled public number. Private numbers such as extensions
   repeat across tenants.
2. **A public number (DID) and a domain belong to one tenant only.** The
   config is refused otherwise.
3. **Tenants never reach each other by extension.** Two tenants call
   each other the way two companies do: through a public number.

## 🏗️ Architecture

```text
                     ┌──────────────────────── dart_pabx ─────────────────────────┐
 Teams (all customers│                                                            │
 share MS addresses) │  SIP guard ── knows every served host: pbx.domain,         │
        │            │      │        tenant domains, derived FQDNs                │
        │ INVITE     │      ▼                                                     │
        │ sip:+260…@ │  front router (default tenant)                             │
        │ nexus.sbc1 │      │  finds the tenant (below), then hands the call to   │
        ▼            │      ├──────────────┬───────────────┬────────────────┐     │
 carrier (shared) ──▶│      ▼              ▼               ▼                │     │
                     │  router default  router nexus   router acme  …      │     │
 phones ────────────▶│  own dial plan, extensions, DIDs, realm, call state │     │
  (REGISTER to       │  trunks: own, then the platform's                   │     │
   their domain)     │      │                                              │     │
                     │      ▼                                                    │
                     │  registrar: one realm per domain · BLF per domain         │
                     │  events/CDRs carry the tenant → per-tenant CDR sinks      │
                     │  ARI: tenant keys see only their tenant · metrics/tenant  │
                     └────────────────────────────────────────────────────────────┘
```

### 🔎 How a request finds its tenant

The tenant is decided once, on the first request of a call or
registration, and stays fixed for the dialog.

**A call from a platform trunk** (Teams, a shared carrier), first match
wins:

1. The Request-URI host is a **derived FQDN** (`nexus.sbc1.example.com`)
   → that tenant. A derived FQDN with no such tenant gets
   `404 Not Found`. This is how calls from Teams are told apart: every
   customer's Teams uses the same Microsoft addresses.
2. The Request-URI host is one of a tenant's **domains** → that tenant.
3. The **dialled number** is a DID in some tenant's `inboundRoutes` →
   its owner. This is how a shared carrier delivers each customer's
   numbers.
4. Otherwise → the default tenant.

**A call from a tenant trunk** (by source address, as for any trunk) →
that tenant.

**A call from a phone** → the tenant whose domain is in the From URI;
any other From domain → the default tenant (whose router then checks
the caller as usual).

**REGISTER and SUBSCRIBE** → the tenant whose domain is in the To URI
(the AOR). A domain the PBX does not serve gets `404 Not Found` before
any challenge.

### 🔐 Authentication

Each tenant's phones authenticate in their tenant's realm (its first
domain). The stored HA1 is `MD5(user:realm:password)` for that realm, so
user `alice` with password `secret` in two tenants is two different
credentials, and a phone of one tenant can never log in to another.

### 🧱 What is scoped, what is shared

| Per tenant | Shared (platform) |
|---|---|
| Extensions, ring groups, pickup groups, park slots | Listeners, TLS certificate, media engine and ports |
| DIDs (`inboundRoutes`) and dial plan (`dialplan`) | Platform trunks (top-level `trunks:`), OPTIONS keepalives |
| Busy/idle state, pickup, park, transfers, BLF lamps | SIP guard, fail2ban, TURN |
| Call router and its digest realm | Call workers (calls hash by Call-ID; tenants travel with them) |
| CDR destinations (`cdr:`), besides the PBX's own | The PBX's own CDR sinks, which get every tenant's records |
| ARI keys with `tenant:` | Platform ARI keys, metrics, SIP trace |

Each tenant has its own **call router** with a view of the store that
contains only its own extensions and DIDs, its own trunks followed by
the platform's. The default tenant's router is the **front**: it finds
the tenant of each new call and hands the call to that tenant's router;
later requests in the dialog (re-INVITE, BYE, REFER, park, redirect)
follow the call by its Call-ID. A tenant router is created on its
tenant's first call.

### 📞 Calls toward Teams

A call from a tenant to Teams carries the tenant's derived FQDN in
**Contact** and **From**:

```text
Contact: <sip:pbx@nexus.sbc1.example.com:5061;transport=tls>
```

Microsoft finds the customer's Microsoft tenant by that name, not by the
number. Answers to calls from Teams carry the same FQDN. Microsoft sends
OPTIONS only to the base domain (the carrier trunk) and applies its
health to every derived trunk, so keepalives stay one per SBC.

### 🔁 Trunk to trunk

An inbound route can send a DID to a **trunk** instead of an extension
(`trunk: teams`): a carrier call to a Teams customer's number goes
straight on to Teams. The other way, a call **from** a trunk may use
the outbound rules only if the trunk has `dialOut: true`. `type: teams`
sets it; carriers don't have it, so nobody can relay calls through the
SBC by calling in from a carrier.

### 📊 Events, records, API, metrics

- Every event and CDR carries the tenant. In CDR JSON (webhooks, ARI) a
  `tenant` field appears for tenants other than `default`; the CSV
  columns are unchanged.
- A tenant's `cdr:` (CSV and/or webhook) gets only its own records. The
  top-level `cdr:` gets everyone's.
- An ARI key with `tenant:` sees only that tenant's events, channels,
  bridges and CDRs, and may hang up, redirect and park only its own
  channels. Everything else (endpoints, lamps, originate, metrics,
  system) answers `403`. Platform keys see everything, with `tenant` on
  what belongs to a tenant.
- ARI `GET /ari/metrics` adds `pabx_tenant_calls{tenant="…"}` (calls up
  now) and `pabx_tenant_calls_started_total{tenant="…"}` when tenants
  are configured.

## ⚙️ Configuration

### `pbx.tenantBaseDomain`

```yaml
pbx:
  domain: sbc1.example.com
  tenantBaseDomain: sbc1.example.com   # derived FQDNs: <id>.sbc1.example.com
```

Needed only for Teams hosting. Usually the same as `pbx.domain`. Without
it, tenants have no derived FQDN and are found by domain and DID only.

### `tenants:`

A list; each entry is one tenant. Every key except `id` is optional.

| Key | Meaning |
|---|---|
| `id` | Tenant id: lower-case letters, digits and `-`, up to 63 characters, not starting or ending with `-`. It becomes the first label of its derived FQDN, so it must be a valid DNS label. `default` is reserved. |
| `name` | Display name (ARI, logs). Defaults to the id. |
| `domains` | Host names of its phones. The **first** is the SIP domain and digest realm. Required if the tenant has `extensions`. No domain may be another tenant's or `pbx.domain`. |
| `extensions` | As top-level `extensions` (chapter 3). `ha1` is for the tenant's realm; `password` is accepted with a warning, and its HA1 is computed for that realm. Numbers may repeat across tenants. |
| `dialplan` | As top-level `dialplan`, but the tenant's own: it does **not** inherit the default tenant's rules. Outbound rules may name platform trunks and its own trunks. |
| `trunks` | Its own trunks, as top-level `trunks`. Only its dial plan can use them; calls from them are its calls. |
| `inboundRoutes` | Its DIDs, as top-level `inboundRoutes`: `target:` an extension or ring group of its own, or `trunk:` a trunk (`teams`). Each DID belongs to one tenant only. |
| `cdr` | Its own CDR destinations: `csv:` (relative to the config file), `webhook:`, `webhookHeaders:`. |

The config is refused at start, with the reason in the log, when:
- a tenant id is invalid, listed twice, or `default`;
- a domain is invalid, or used by two tenants (or equals `pbx.domain`);
- a DID belongs to two tenants (or to a tenant and the top level);
- a tenant has extensions but no domain;
- an ARI key names a tenant that doesn't exist.

### ARI keys for a tenant

```yaml
ari:
  keys:
    - {name: ops, tokenSha256: <64 hex>, roles: [read, events, calls, admin]}       # platform
    - {name: nexus-crm, tokenSha256: <64 hex>, roles: [read, events, calls], tenant: nexus}
```

Create the token and its SHA-256 as in chapter 3 (`ari`). Give a
customer only its tenant key.

### 🧪 Lab: a hosted Teams customer and a customer with phones

The platform has a shared carrier and Teams. `nexus` is a hosted Teams
customer (no phones); `acme` has its own phones in `pbx.acme.example`
and also reaches the PSTN through the shared carrier.

```yaml
pbx:
  domain: sbc1.example.com
  tenantBaseDomain: sbc1.example.com
  media: inprocess
  # listeners, certificates … as in chapter 5

# The default tenant: your own office, and the platform's trunks.
extensions:
  - {number: '100', sipUser: ext100, ha1: <32 hex>}
trunks:
  - {id: teams, type: teams}                       # one keepalive for all customers
  - {id: carrier, host: 203.0.113.5, countryCode: '260'}
inboundRoutes:
  - {number: '+260211000100', target: '100'}
cdr: {csv: data/cdr.csv}                            # every tenant's records

tenants:
  - id: nexus                                       # nexus.sbc1.example.com
    name: Nexus
    dialplan:
      outboundRules:                                # its Teams users out to the PSTN
        - {pattern: '_+.', trunk: carrier}
    inboundRoutes:                                  # its DIDs: carrier → its Teams
      - {number: '+260211000500', trunk: teams}
      - {number: '+260211000501', trunk: teams}
    cdr: {webhook: 'https://billing.nexus.example/cdr'}

  - id: acme
    name: Acme Ltd
    domains: [pbx.acme.example]                     # phones register here; realm
    extensions:                                     # same numbers as the default tenant: fine
      - {number: '100', sipUser: alice, ha1: <MD5(alice:pbx.acme.example:password)>}
      - {number: '101', sipUser: bob,   ha1: <MD5(bob:pbx.acme.example:password)>}
    dialplan:
      outboundRules:
        - {pattern: '_0Z.', strip: 1, prepend: '+260', trunk: carrier}
    inboundRoutes:
      - {number: '+260211000700', target: '100'}
    cdr: {csv: data/acme-cdr.csv}

ari:
  keys:
    - {name: nexus-crm, tokenSha256: <64 hex>, roles: [read, events, calls], tenant: nexus}
```

Compute a tenant phone's HA1 with **the tenant's domain** as the realm:

```powershell
PS> $s = 'alice:pbx.acme.example:password'
PS> -join ([Security.Cryptography.MD5]::Create().ComputeHash([Text.Encoding]::UTF8.GetBytes($s)) | % { $_.ToString('x2') })
```

What happens:
- A carrier call to `+260211000500` belongs to `nexus` (its DID) and goes
  to Teams with Contact `…@nexus.sbc1.example.com`.
- A Nexus Teams user calls out: Teams sends
  `INVITE sip:+260977…@nexus.sbc1.example.com`. The PBX finds `nexus`
  by that host, applies nexus's outbound rules, and the call leaves
  through the carrier.
- Alice registers as `alice@pbx.acme.example` in realm
  `pbx.acme.example`, dials `101` and reaches Acme's bob, never the
  default tenant's `101`.
- A carrier call to `+260211000700` rings Acme's `100` (Alice).
- Acme's CDRs go to `data/cdr.csv` **and** `data/acme-cdr.csv`.

## 🌐 DNS and certificate

| Name | Points to | Why |
|---|---|---|
| `sbc1.example.com` | the SBC | base domain, Teams carrier trunk |
| `*.sbc1.example.com` (or one record per tenant) | the SBC | each derived FQDN |
| `pbx.acme.example` | the SBC | a tenant's phone domain (the customer may own it) |

The TLS certificate must cover `sbc1.example.com` **and**
`*.sbc1.example.com` (Teams checks the name it connects to). Let's
Encrypt issues a wildcard only with a DNS-01 challenge. Phones of a
tenant domain that connect over TLS or WSS need that domain in the
certificate too; over UDP they don't.

## 🚀 Onboarding a customer

1. **Pick the id.** It is permanent: it is in the derived FQDN the
   customer adds to Microsoft 365, and in its CDRs.
2. **DNS:** `<id>.sbc1.example.com` resolves to the SBC (nothing to do
   with a wildcard record). For phones, the customer's SIP domain too.
3. **Config:** add its `tenants:` entry: DIDs, dial plan, optionally
   extensions and `cdr:`; an ARI key if it has its own apps.
4. **Restart** the PBX (`systemctl restart pabx`; chapter 4). Tenants
   are read at start.
5. **Microsoft side** (Teams customers): the customer adds and activates
   `<id>.sbc1.example.com` in its Microsoft 365 tenant and uses it in a
   voice route as a derived trunk, without creating the gateway:
   [TEAMS-SETUP.md §10](../TEAMS-SETUP.md#10-hosting-several-customers-carrier-and-derived-trunks).
6. **Verify** (next section).

To remove a customer, delete its entry and restart. Its CDR files stay.

## 🔬 Verifying

```bash
# journalctl -u pabx -n 30 --no-pager | grep -E 'listening|tenants'
… listening on udp://0.0.0.0:5060, … 4 extensions, 2 trunks, …
… tenants nexus, acme, Teams derived trunks <id>.sbc1.example.com
```

- **Phones:** `event registered 100 at sip:alice@…` appears when Acme's
  Alice registers. A `404` to a REGISTER means the To domain is not one
  of the tenant's `domains`; a `401` loop means the HA1 was computed for
  the wrong realm.
- **Calls:** each CDR shows the tenant in JSON (ARI `GET /ari/cdrs`,
  webhooks). Check that a test call lands in the tenant's own CSV.
- **Teams:** a call from Teams to an unknown derived FQDN gets `404`
  (watch the SIP trace, chapter 8). If Teams calls arrive for the wrong
  customer, compare the Request-URI host with the tenant id.
- **Isolation:** with a tenant ARI key, `GET /ari/channels` shows only
  that tenant's calls, and `GET /ari/endpoints` answers `403`.
- **Metrics:** `pabx_tenant_calls_started_total{tenant="acme"}` grows with
  Acme's calls.

## ⚠️ Current limits

What is not there yet (stages T4 and T5 in the plan):
- **No per-tenant limits.** No caps on a tenant's concurrent calls,
  devices or call rate; one busy tenant shares the server with the
  others.
- **Tenants are static.** Adding or changing a tenant needs a restart;
  there is no provisioning API yet.
- **Run-time state is the default tenant's.** DND and forwarding set
  through the ARI, and custom ARI lamps, exist for default-tenant
  extensions only (tenant ARI keys cannot change endpoints).
- **In-call DTMF feature codes** use the default tenant's codes.
- **Teams hosting** is tested on loopback, not yet with a second live
  Microsoft tenant.

## ✅ Checkpoint

You can:
- explain how a call from Teams is matched to the right customer, and
  why the number alone is not used;
- add a tenant with phones, compute its users' HA1 for its realm, and
  register a phone to it;
- add a hosted Teams customer: its DIDs, its outbound rule, its derived
  FQDN in DNS and the certificate;
- give a customer an ARI key that sees only its own calls.

---

[< Monitoring and troubleshooting](08-MONITORING-AND-TROUBLESHOOTING.md) | [Back to the index](README.md)
