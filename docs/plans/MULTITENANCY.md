# Multi-tenancy

**Question:** how does one dart_pabx process serve many customers
(tenants), each with its own SIP domain, extensions, dial plan, trunks,
numbers and Microsoft Teams tenant, without one seeing or reaching
another?

Status: proposal, on branch `feature/multitenant`. No code yet. Stages
become roadmap items (P7) once the open questions in section 6 are
settled.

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

## 3. Proposed design

### 3.1 A tenant is a SIP domain

- `TenantId` (typed, like `TrunkId`) and `Tenant` in `pabx_core`: id,
  name, **domains** (the SIP domain and realm, plus aliases such as its
  Teams subdomain), limits (3.6), and its own `DialplanConfig`.
- Every extension, ring group, park slot, pickup group, trunk (except
  shared ones, 3.4), DID and custom lamp belongs to exactly one tenant.
- Identity keys become pairs: `(TenantId, ExtensionNumber)`,
  `(TenantId, SipUser)`. Extension `100` can exist in every tenant.
- **Default tenant.** Today's YAML (top-level `pbx.domain`, `dialplan`,
  `extensions`, …) loads as one tenant, `default`, with that domain. A
  deployment that never mentions tenants behaves exactly as now; this is
  what keeps the change safe to land in stages.

### 3.2 Finding the tenant of a SIP message

In order, first match wins; the result is fixed for the whole dialog:

1. **Known peer:** a request from a trunk's address → that trunk's
   tenant (or, for a shared trunk, the tenant of the dialled DID, 3.4).
2. **Domain:** the Request-URI host for REGISTER, SUBSCRIBE and calls to
   the PBX; the From host for a phone's outgoing call; matched against
   every tenant's domains.
3. **TLS SNI** on TLS/WSS/QUIC, where the client sends it: it selects the
   certificate and must agree with (2).
4. Otherwise: rejected (`404 Not Found` for an unknown domain), never
   guessed. With only the default tenant, (2) falls back to it, as today.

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
  and park slots. No call leaves a tenant except through a trunk.
  Cross-tenant calling is off; if wanted later it is an explicit
  outbound rule to another tenant (an "inter-tenant trunk"), not a
  global namespace.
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

- **DIDs are globally unique** (one number, one tenant), enforced by the
  store. This is what lets one carrier trunk serve many tenants.
- **Shared trunks:** a carrier trunk owned by the platform, not a tenant;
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
  - presents the wildcard certificate (SNI selects it where several
    certificates are loaded).

### 3.5 Control plane

- **ARI:** an API key belongs to one tenant (or is a platform key). A
  tenant key sees and controls only its tenant's channels, endpoints,
  bridges, CDRs and events; a platform key sees all, with `tenant` in
  every resource and event. The OpenAPI contract gains `tenant`.
- **Configuration:** YAML gains `tenants:`, each with `domains`,
  `dialplan`, `extensions`, `trunks`, `inboundRoutes`, `limits`; the
  top-level form stays as the default tenant. Later, tenant CRUD through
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
| T0 | **Model and default tenant.** `TenantId`, `Tenant`, `tenant` on events and CDRs, `PabxStore.tenant(id)`, YAML `tenants:` parsing with the top-level form as `default`. No behaviour change. | Every existing test passes unchanged; config tests for both forms. |
| T1 | **SIP tenant resolution.** Tenant from domain (3.2), per-tenant realm and auth, registrar and BLF per domain, router and dial plan scoped, activity / park / pickup keyed by tenant, also on call workers. | Testkit: tenants A and B both with extensions 100 and 101 register and call within their tenant; 100@A cannot reach 101@B; BLF and park stay separate; with 0 and 2 call workers. |
| T2 | **Trunks, DIDs, Teams.** Global DID index, shared and tenant trunks, per-tenant caller ID; Teams carrier trunk with derived trunks: per-tenant Contact FQDN, tenant from the Request-URI host, one keepalive; wildcard certificate (SNI where several). | A shared carrier trunk delivers DIDs to two tenants; two derived Teams trunks (loopback, self-signed wildcard) each reach only their tenant; then one live customer Microsoft tenant on the SBC. |
| T3 | **Control plane.** Tenant-scoped ARI keys and events, OpenAPI `tenant`, per-tenant CDR sinks, state file and metrics labels. | ARI contract tests; a tenant key never sees another tenant's calls or CDRs. |
| T4 | **Limits and isolation.** Per-tenant quotas (3.6), per-tenant guard budget. | Quota tests; a flooding tenant does not raise the other tenant's call setup time beyond the perf gate's limits. |
| T5 | **Provisioning.** Tenant CRUD via the admin API with live reload; onboarding runbook for a hosted Teams customer (DNS subdomain, Teams PowerShell pairing, numbers). | A tenant is added, used and removed without a restart; docs in `docs/manual`. |

T0–T1 are the core; T2 is what the hosted Teams offer needs; T3–T5 can
follow the first hosted customers. The SQL store (P7) is not a
prerequisite: tenants work on the in-memory and YAML store first.

## 5. Risks

- **Leaks between tenants.** Any lookup that misses the scope is a
  security bug. Mitigation: scoped store views as the only way in (no
  global `byNumber`), a test helper that runs every scenario with a
  second tenant holding the same numbers, and a review pass per stage.
- **Teams hosting details.** The derived-trunk behaviour (Contact FQDN,
  shared health) is only partly testable on loopback; T2 needs a real
  second Microsoft tenant to confirm. Microsoft documents the hosting
  scenario for certified SBCs.
- **Wide change.** Tenancy touches most packages. The default tenant and
  stage-by-stage CI keep `dev` releasable; the branch merges per stage.
- **Upstream.** dart_sip's registrar takes a set of served domains and
  one challenger; per-domain realms may need a small upstream change
  (`sip_registrar`, `sip_auth`) under D-005.
- **Performance.** Tenant resolution adds a lookup per message; it must
  stay inside the perf gate (one hash lookup on the host).

## 6. Open questions (decide before T0)

1. **Tenant identity:** one SIP domain per tenant with aliases (proposed),
   or tenant id independent of domains?
2. **Cross-tenant calls:** never (proposed), or allowed through explicit
   inter-tenant rules?
3. **Shared carrier trunks:** needed from the start (proposed, for hosted
   numbers), or tenant trunks only at first?
4. **Configuration source first:** YAML `tenants:` (proposed), or go
   straight to the admin API and SQL store?
5. **Scale target:** how many tenants and extensions per process (sizes
   the indexes and the T4 limits), and is one process per tenant group
   (C5) needed early?
6. **First customer shape:** hosted Teams Direct Routing customers (T2
   first), or hosted PBX with phones (T1 is enough)?

## 7. Decision record

When accepted, this becomes D-017 "One process serves many tenants,
scoped by SIP domain" in [DECISIONS.md](../DECISIONS.md).
