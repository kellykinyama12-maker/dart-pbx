# Decision log

Newest last. Status is one of **accepted**, **superseded by D-NNN**, or
**proposed**.

---

## D-001 Pub workspace instead of melos-only monorepo

**Status:** accepted (P0)

`dart_pabx` uses Dart pub workspaces (`workspace:` in the root
`pubspec.yaml`, `resolution: workspace` in each package). One
`dart pub get` resolves every package against a single lockfile, and
`dart analyze packages` covers the whole tree. `dart_sip` still uses
melos 6. We depend on its packages by relative path, which works
regardless of how `dart_sip` is managed.

Consequence: sibling repos must sit next to `dart_pabx`
(`C:\projects\zteams\…`). All external dependency versions must be
compatible across the whole workspace.

## D-002 In-process media engine behind `RtpengineTransport`

**Status:** accepted (roadmap)

`sip_media.MediaAnchor` drives media through the `RtpengineTransport`
interface (`request` / `close`). `pabx_media_engine` will implement that
interface in-process instead of inventing a new seam. The B2BUA body
rewriting path stays identical whether media runs in Dart or in an
external rtpengine, and either can be chosen in config.

## D-003 Test kit uses `sip_testnet` and hand-built wire messages

**Status:** accepted (P0)

`pabx_testkit` runs every scenario on `sip_testnet.VirtualNetwork` with a
`FakeScheduler`, so tests are deterministic and need no sockets.
`Testbed.run(future)` advances virtual time until the future completes.

`VirtualPhone` v0 writes SIP messages as strings rather than through
`sip_uac` transaction runners. Requests and responses stay explicit in
the test output, and the phone can later misbehave on purpose (bad
digests, missing headers) to test the PBX. Retransmissions are not
needed on the ideal network. Lossy-network scenarios will move the phone
onto `TransactionalUacRunner` when P1 adds calls.

## D-004 P1 SIP topology: two sockets, registrar demultiplexed by method

**Status:** superseded by D-006

`sip_b2bua.B2bua` answered every non-dialog request except CANCEL with
405, and its A-leg and B-leg each needed their own `SipTransport`. The
plan was to put phones on 5060 and originate B-legs from 5062. That
breaks phones behind NAT, which only accept traffic from the address
they registered with.

## D-005 Upstream changes policy

**Status:** accepted (P0)

Small, behaviour-neutral fixes in sibling repos (for example the
`dart-webrtc` entry point in P0) are made directly and recorded in the
phase log. Behavioural changes to `dart_sip` or `dart-webrtc` are
listed as `U-NNN` items in the roadmap and done as separate, tested
changes in those repos before the dependent phase closes. Each upstream
commit is listed in [UPSTREAM.md](UPSTREAM.md).

## D-006 One SIP socket, split by `SipTransportDemux`

**Status:** accepted (P1, after U-010…U-013)

The PBX listens on a single SIP socket per transport (UDP/TCP/TLS 5060,
WSS 443/8443). `sip_transport.SipTransportDemux` gives each component
its own lane on that socket:

| Lane | Receives |
|---|---|
| `registrar` | REGISTER |
| `presence` (P5) | SUBSCRIBE, PUBLISH, out-of-dialog NOTIFY |
| `calls` | everything else, including all responses |

The `calls` lane is passed to `B2bua` as **both** `aTransport` and
`bTransport`. The B2BUA then splits it again internally, per dialog
(U-012). Phones and trunks always see a single PBX address, which keeps
NAT pinholes and firewall rules simple.

## D-007 Call policy lives in the route callback

**Status:** accepted (P1)

`pabx_call.CallRouter` is the `B2buaRouteFn`. It returns `B2buaReject`
for policy outcomes (407 challenge, 403, 404, 480, 486/DND), `B2buaRoute`
for single targets and trunks, and `B2buaFork` for multi-device
extensions and ring groups. The B2BUA stays generic, and every PBX
decision is unit-testable as "INVITE in, `B2buaRouteResult` out".
