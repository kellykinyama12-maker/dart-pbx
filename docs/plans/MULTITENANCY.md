# Multi-tenancy

**Question:** how does one dart_pabx process serve many customers
(tenants), each with its own SIP domain, extensions, dial plan, trunks,
numbers and Microsoft Teams tenant, without one seeing or reaching
another?

Status: decided (section 6, D-017), on branch `feature/multitenant`. No
code yet. The design follows Microsoft's own model for one SBC serving
many Teams customers, so the PBX and Teams agree on what a tenant is.

## 1. Why now

- **Hosted SBC offer.** We offer the SBC as a hosted service; each
  customer would otherwise need its own process, server, certificate and
  configuration. One process for many customers is what makes hosting
  cheap to run.
- **Microsoft Teams hosting model.** Microsoft's Direct Routing model for
  carriers has one SBC serve many customer Microsoft tenants: a carrier
  trunk on the hoster's base domain and a derived trunk per customer on a
  subdomain (`customer1.sbc1.example.com`), one wildcard certificate. The
  SBC must name the right customer in each call (3.4).
- **ROADMAP P7** already lists "multi-tenancy: per-tenant dialplans,
  numbering and limits", and CONCURRENCY.md C5 "sharding by tenant".

## 2. Where the code is today: one tenant everywhere

| Area | Single-tenant assumption | Where |
|---|---|---|
| Model | No `Tenant` type; `ExtensionNumber`, `SipUser`, `TrunkId` are global; `PabxConfig.domain` is the one domain and realm | `pabx_core` `values.dart`, `extension.dart`, `config.dart` |
| Events | `PabxEvent`s carry call, extension and trunk ids, no tenant | `pabx_core` `events.dart` |
| Store | Extensions by number / SIP user, trunks by id or host, DIDs by number: one namespace | `pabx_store` `repositories.dart`, `in_memory_store.dart` |
| Registrar, auth | One digest realm and one served domain (`config.domain`); password lookup by SIP user | `pabx_server` `sip_stack.dart`; `pabx_call` `registration.dart` |
| Routing | Caller found by From user; numbers, ring groups and DIDs resolved globally; one `DialplanConfig` (outbound rules, emergency trunk, feature codes, park slots, pickup) | `pabx_call` `call_router.dart`; `pabx_dialplan` `dialplan.dart` |
| Call state | `ExtensionActivity`, `MergedActivity`, park slots, BLF, custom lamps keyed by extension number or name | `pabx_call` `activity.dart`, `merged_activity.dart`; `pabx_presence` `blf_server.dart` |
| Trunks | Inbound trunk found by source address; Teams Contact FQDN = `contactHost ?? domain` (one) | `pabx_core` `trunk.dart`; `pabx_call` `trunk_monitor.dart` |
| Server | One YAML of `pbx`, `dialplan`, `extensions`, `trunks`, `inboundRoutes`; guard allows `{pbx.domain}`; one certificate per listener, no SNI; one TURN secret and realm; state file keyed by extension number | `pabx_server` `server_config.dart`, `bin/pabx_server.dart`, `transports.dart`, `turn.dart`, `state_file.dart` |
| Workers | Call workers hold unscoped SIP-user, pickup-group and extension maps | `pabx_server` `call_workers.dart` |
| ARI, CDR, metrics | ARI keys have roles but see every call and CDR; one CDR sink list; no tenant in CDRs or metrics | `pabx_ari` `server.dart`; `pabx_cdr` `recorder.dart`; `stats.dart` |
| Media | Port pool, timeouts, SRTP/codec policy are process-wide (fine: media is per call) | `pabx_server` `media.dart`; `pabx_rtp` |

Nothing is tenant-aware, but almost every lookup goes through a small
number of seams (store repositories, `DialplanConfig`, the router's
caller resolution, `ExtensionActivity`), which is where tenancy goes in.

## 3. Design

### 3.1 A tenant is an id with domains

- `TenantId` (typed, like `TrunkId`; a short label such as `zesco`) and
  `Tenant` in `pabx_core`: id, name, **domains**, limits (3.6), and its
  own `DialplanConfig`. As in Teams, the tenant is not its domain; its
  domains are how traffic is matched to it:
  - its derived-trunk FQDN `<id>.<base domain>` (for Teams, 3.4),
    created with the tenant;
  - optionally its own SIP domain for phones (the realm), and aliases.
- Every extension, ring group, park slot, pickup group, trunk (except
  shared ones, 3.4), DID and custom lamp belongs to exactly one tenant.
- Identity keys become pairs: `(TenantId, ExtensionNumber)`,
  `(TenantId, SipUser)`. Extension `100` can exist in every tenant.
- **Default tenant.** Today's YAML (top-level `pbx.domain`, `dialplan`,
  `extensions`, …) loads as one tenant, `default`, with that domain. A
  deployment that never mentions tenants behaves exactly as now; this is
  what keeps the change safe to land in stages.

### 3.2 Finding the tenant of a SIP message

In order, first match wins; the result is fixed for the whole dialog.
Like Microsoft, the PBX finds the tenant by **name, never by number**
(numbers that are not public DIDs may repeat across tenants):

1. **Teams:** a request from Microsoft's addresses → the tenant whose
   derived-trunk FQDN it addresses (Request-URI host). Unknown FQDN:
   rejected.
2. **Carrier:** a request from a shared carrier trunk → the tenant owning
   the dialled DID (3.4); from a tenant's own trunk → that tenant.
3. **Phones:** the Request-URI host for REGISTER, SUBSCRIBE and calls to
   the PBX; the From host for a phone's outgoing call; matched against
   every tenant's domains.
4. **TLS SNI** on TLS/WSS/QUIC, where the client sends it: it selects the
   certificate and must agree with (1) or (3).
5. Otherwise: rejected (`404 Not Found` for an unknown domain), never
   guessed. With only the default tenant, (3) falls back to it, as today.

Digest auth uses the tenant's realm (its domain), so the same user name
and password in two tenants are two different credentials.

### 3.3 Scoping inside the PBX

- **Store:** `PabxStore.tenant(TenantId)` returns the same repository
  interfaces scoped to one tenant (`byNumber`, `bySipUser` unchanged
  for callers); a global `tenants` repository and a global DID index
  (3.4). In-memory first; the SQL store (P7) adds a `tenant_id` column
  and keys on it.
- **Routing:** the router resolves the caller's tenant (3.2) and then
  only that tenant's dial plan, extensions, ring groups, feature codes
  and park slots. No call leaves a tenant except through a trunk; two
  tenants call each other as two Teams customers do, through the
  public number of the other (the PBX may short-cut such a call inside
  itself, but it is routed as a DID call, never by extension).
- **Call state:** `ExtensionActivity` / `MergedActivity`, BLF, pickup and
  park key on `(TenantId, …)`. BLF publishes each tenant's lamps under
  its own domain.
- **Events and CDRs:** every `PabxEvent` gets `tenant`; `CdrRecord` gets
  it too; CDR sinks may be per tenant (a tenant's CSV or webhook) in
  addition to the global ones.
- **Workers:** call workers keep hashing by Call-ID; tenant data travels
  with the store copy they already receive. Pinning tenants to workers
  is left for C5.

### 3.4 Trunks, numbers and Teams

- **Public DIDs are globally unique** (one number, one tenant), enforced
  by the store: that is what lets one carrier trunk serve many tenants.
  Extension and other private numbers are per tenant and may repeat.
- **Shared trunks (the default, as for a Teams carrier):** a carrier
  trunk owned by the platform, not a tenant;
  inbound calls go to the tenant owning the dialled DID; outbound calls
  are allowed only from a tenant granted that trunk, with the tenant's
  own caller ID rules.
- **Tenant trunks:** a tenant's own carrier or PBX trunk, as today, but
  only that tenant's rules can use it.
- **Teams (hosting model, "carrier and derived trunks"):** Microsoft's
  documented model ([Configure an SBC for multiple tenants](https://learn.microsoft.com/en-us/microsoftteams/direct-routing-sbc-multiple-tenants)):
  one carrier trunk (`sbc1.example.com`, in our Microsoft tenant), and a
  derived trunk per customer (`customer.sbc1.example.com`, a subdomain
  added and activated in the customer's Microsoft tenant, DNS pointing at
  the SBC). One wildcard certificate `*.sbc1.example.com`. The PBX:
  - puts the **customer's subdomain in the Contact header** of every
    INVITE to Teams: that is how Microsoft finds the customer tenant (it
    does not look the number up), so today's single `fqdnContact`
    becomes per tenant;
  - identifies calls from Teams by the derived-trunk FQDN they address
    (Request-URI host), since every customer's Teams shares Microsoft's
    source addresses;
  - sends OPTIONS only for the carrier trunk: Microsoft applies its health
    to every derived trunk, so keepalives stay one per SBC, not per
    customer;
  - keeps number translation per tenant: Microsoft doesn't apply the
    carrier trunk's translation rules to derived trunks, so each
    tenant's dial plan normalises its own numbers;
  - for resilience later, a second SBC gives each tenant a second
    derived FQDN (`<id>.sbc2.<domain>`) listed in its voice routes;
  - presents the wildcard certificate (SNI selects it where several
    certificates are loaded).

### 3.5 Control plane

- **ARI:** an API key belongs to one tenant (or is a platform key). A
  tenant key sees and controls only its tenant's channels, endpoints,
  bridges, CDRs and events; a platform key sees all, with `tenant` in
  every resource and event. The OpenAPI contract gains `tenant`.
- **Configuration:** a platform section (base domain, wildcard
  certificate, Teams carrier trunk, shared carrier trunks, codec and
  SRTP defaults) and YAML `tenants:`, each small because it inherits the
  platform's settings, as derived trunks inherit the carrier trunk's:
  `id`, `name`, DIDs, `limits`, and only what it overrides (`domains`,
  `dialplan`, `extensions`, own `trunks`). The top-level form stays as
  the default tenant. Later, tenant CRUD through
  `pabx_admin` / ARI (A7) with live reload, so onboarding a customer does
  not restart the PBX.
- **State file:** run-time features and lamps keyed by tenant.
- **Metrics and logs:** a `tenant` label on call, registration and
  rejection counters; log lines carry the tenant.

### 3.6 Limits and isolation

Per tenant: maximum extensions and devices, concurrent calls, call
attempts per second, channels per trunk, and (optionally) transcoded
calls, since transcoding is the expensive part on a small server.
Enforced at routing (`503` / `486` with a reason), counted in metrics.
`sip_guard` keeps per-source limits; a per-tenant budget stops one
tenant's flood from starving the others. Toll-fraud rules (no trunk
party driving features, outbound only through permitted trunks) stay
per tenant.

## 4. Stages

Each stage lands on `feature/multitenant`, keeps the full CI green with
the default tenant, and adds tests with at least two tenants sharing
extension numbers.

| # | Stage | Exit |
|---|---|---|
| T0 ✅ | **Model and default tenant.** `TenantId`, `Tenant`, `tenant` on events and CDRs, `PabxStore.tenant(id)`, platform section and YAML `tenants:` with the top-level form as `default`. No behaviour change. | Every existing test passes unchanged; config tests for both forms. |
| T1 🟨 | **Teams hosting.** Teams carrier trunk and derived trunks: tenant from the derived-trunk FQDN, per-tenant Contact FQDN toward Teams, one keepalive, wildcard certificate; shared carrier trunk with the global DID index; per-tenant number translation and caller ID. | Loopback: two tenants on two derived FQDNs (self-signed wildcard), a shared carrier trunk delivering each tenant's DIDs to its Teams and Teams calls going out with the right Contact; a call to the other tenant's DID goes as a DID call. Then one live customer Microsoft tenant on the SBC. |
| T2 ✅ | **Phones per tenant.** Tenant from the SIP domain, per-tenant realm and auth, registrar and BLF per domain, router and dial plan scoped, activity / park / pickup keyed by tenant, also on call workers. | Testkit: tenants A and B both with extensions 100 and 101 register and call within their tenant; 100@A cannot reach 101@B by extension; BLF and park stay separate; with 0 and 2 call workers. |
| T3 ✅ | **Control plane.** Tenant-scoped ARI keys and events, OpenAPI `tenant`, per-tenant CDR sinks, state file and metrics labels. | ARI contract tests; a tenant key never sees another tenant's calls or CDRs. |
| T4 | **Limits and isolation.** Per-tenant quotas (3.6), per-tenant guard budget. | Quota tests; a flooding tenant does not raise the other tenant's call setup time beyond the perf gate's limits. |
| T5 | **Provisioning.** Tenant CRUD via the admin API with live reload; onboarding runbook for a hosted Teams customer (DNS for `<id>.<base domain>`, the customer adds and activates the subdomain, adds it to its voice routes as a derived trunk, numbers assigned). | A tenant is added, used and removed without a restart; docs in `docs/manual`. |

Progress: **T0 done**: `TenantId`, `Tenant`, `tenant` on events and
CDRs, tenant-scoped store (DIDs and domains owned once) with snapshots,
`tenants:` in the YAML. Tenants are loaded and kept but not yet served
(the server says so at start); single-tenant behaviour is unchanged.

**T1 in loopback**:
- trunk-to-trunk calls: an inbound route can send a DID to a trunk,
  and `Trunk.dialOut` (Teams) lets a trunk's calls use the outbound
  rules;
- a trunk call's tenant from the derived-trunk FQDN it addresses, else
  the owner of the dialled DID;
- per-tenant dial plans (platform trunks shared);
- the tenant's FQDN in Contact and From toward Teams, and in answers to
  Teams (dart_sip `B2buaRoute.contact`, `contactForRequest`);
- tenants on call workers too;
- setup in [TEAMS-SETUP.md §10](../TEAMS-SETUP.md#10-hosting-several-customers-carrier-and-derived-trunks).

**T2 so far**:
- Tenants' phones register in their tenant's domain and realm: the
  registrar picks the challenger by the AOR's domain (dart_sip
  `Registrar.serves`, `authenticatorFor`), and devices are looked up in
  that tenant only.
- Calls: **one call router per tenant**. The default tenant's router is
  the front: it finds each INVITE's tenant (a platform trunk's call by
  T1's rules, a tenant's own trunk, a phone's From domain) and hands the
  call over. A tenant's router sees only a `TenantStoreView` (its
  extensions and DIDs, its trunks then the platform's), with its own
  realm, dial plan and call state (busy, park, pickup, transfers). The
  call engine dispatches B2BUA events, REFER, redirect and park by
  Call-ID; every event carries the tenant.
- Tested on the simulated network: two tenants with the same users and
  numbers register with their own passwords, call only their own
  extensions, and one tenant's busy bob doesn't make the other's busy.

- Busy lamps per tenant: a SUBSCRIBE to a tenant's domain is
  challenged in its realm and watches its extensions and park slots in
  its call state (`BlfTenant`); custom lamps stay the default tenant's.

- On call workers: tenant routers there report their calls by tenant;
  the pool merges them per tenant, tells workers who is busy on another
  worker (per tenant), sends a tenant phone's pickup or park retrieval
  to the worker with that call, and feeds tenant busy lamps. Tested with
  2 workers for a tenant whose users and numbers repeat the default
  tenant's.

**T3 done**:
- ARI keys may belong to a tenant (`tenant:` on the key). A tenant's
  key gets only its tenant's events, channels, bridges and call
  records, and may hang up, redirect and park only its own channels.
  Everything else (endpoints, lamps, originate, metrics, system) is the
  platform's: 403. Platform keys see everything, with `tenant` on what
  belongs to a tenant other than the default one (in the OpenAPI
  contract).
- Each tenant can have its own CDR CSV and webhook (`cdr:` in its
  entry), besides the PBX's, which get every record.
- Metrics `pabx_tenant_calls` and `pabx_tenant_calls_started_total`,
  labelled by tenant, when there are tenants.
- Not per tenant yet: the run-time state file (DND and forwarding set
  through the ARI), since tenant keys can't change endpoints.

Left for T1: one live customer Microsoft tenant (it confirms the
Request-URI host Teams uses toward a derived trunk).

Operator documentation (architecture and configuration):
[manual chapter 9](../manual/09-MULTITENANCY.md).

T0–T1 make the hosted Teams offer; T2 adds phones for customers that
want them; T3–T5 can follow the first hosted customers. The SQL store
(P7) is not a prerequisite: tenants work on the in-memory and YAML store
first.

## 5. Risks

- **Leaks between tenants.** Any lookup that misses the scope is a
  security bug. Mitigation: scoped store views as the only way in (no
  global `byNumber`), a test helper that runs every scenario with a
  second tenant holding the same numbers, and a review pass per stage.
- **Teams hosting details.** The derived-trunk behaviour (Contact FQDN,
  shared health) is only partly testable on loopback; T1 needs a real
  second Microsoft tenant to confirm. Microsoft documents the hosting
  scenario for certified SBCs.
- **Wide change.** Tenancy touches most packages. The default tenant and
  stage-by-stage CI keep `dev` releasable; the branch merges per stage.
- **Upstream.** dart_sip's registrar takes a set of served domains and
  one challenger; per-domain realms may need a small upstream change
  (`sip_registrar`, `sip_auth`) under D-005.
- **Performance.** Tenant resolution adds a lookup per message; it must
  stay inside the perf gate (one hash lookup on the host).

## 6. Decisions

Taken from how Microsoft Teams serves many customers from one SBC
([carrier and derived trunks](https://learn.microsoft.com/en-us/microsoftteams/direct-routing-sbc-multiple-tenants)):

| # | Question | Decision | Because, in Teams |
|---|---|---|---|
| 1 | Tenant identity | A tenant is an id with domains; its derived-trunk FQDN `<id>.<base domain>` is created with it; a phone SIP domain is optional | A customer tenant is found by the subdomain in Contact, not by its own domain or a number |
| 2 | Cross-tenant calls | Never by extension; only as a call to the other tenant's public DID | Teams customers are isolated; they reach each other over the PSTN |
| 3 | Shared carrier trunks | Yes, from the start, as the default; tenant trunks optional | The carrier provides PSTN to all its customers through one SBC |
| 4 | Configuration | YAML first: a platform section plus small `tenants:` entries that inherit from it; admin API with live reload in T5 | Derived trunks inherit all settings from the carrier trunk; a customer is onboarded by adding a subdomain |
| 5 | Scale | First target: 100 tenants and 2 000 Teams users in one process, within P8's 300 concurrent calls on 4 cores; tenant lookup a single hash lookup; sharding by tenant (C5) only beyond that | One SBC (pair) serves many customers; health and keepalives are per SBC, not per customer |
| 6 | First customer type | Hosted Teams Direct Routing: Teams hosting is stage T1, phones per tenant T2 | The hosted SBC offer is for Teams customers |

## 7. Decision record

Recorded as D-017 in [DECISIONS.md](../DECISIONS.md).
