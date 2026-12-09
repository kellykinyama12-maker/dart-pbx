# 0. 🧭 Concepts

Before configuring anything, it helps to know what each part of the
system does and which way calls and audio travel. This chapter is the
map the rest of the manual refers to.

## 📞 PBX, SBC and B2BUA

- A **PBX** (private branch exchange) serves a set of **extensions**
  (`100`, `101`, ...). Phones register to it with a user name and
  password, and it decides where each dialled number goes: another
  extension, a ring group, a trunk.
- A **trunk** connects the PBX to another phone system: a carrier,
  Microsoft Teams, or another PBX.
- An **SBC** (session border controller) sits at the edge between
  networks. It terminates the signalling and media of each side, fixes
  up addresses for NAT, enforces security, and converts between what
  each side speaks (for example plain RTP on one side, encrypted SRTP on
  the other). Microsoft calls the device it connects to for Direct
  Routing an SBC.
- dart_pabx is both. Inside, it is a **B2BUA** (back-to-back user agent):
  every call is two separate SIP calls, the **A leg** from the caller to
  the PBX and the **B leg** from the PBX to the callee. Each leg has its
  own Call-ID, its own SDP, and can use a different transport, codec and
  encryption. This is what lets the PBX join a UDP desk phone to a Teams
  user on TLS and SRTP.

```text
 caller ──── A leg (Call-ID a1) ────► dart_pabx ──── B leg (Call-ID b7) ────► callee
         INVITE, SDP: RTP PCMU          decides         INVITE, SDP: SRTP PCMA
```

## 📨 SIP signalling

SIP (Session Initiation Protocol) sets calls up and tears them down. The
messages you will see most:

| Message | Meaning |
|---|---|
| `REGISTER` | A phone tells the PBX where it can be reached |
| `INVITE` | Start a call (carries an SDP offer) |
| `100 Trying`, `180 Ringing`, `183 Session Progress` | Progress; a 183 may carry early media (ringback) |
| `200 OK` | Accepted (for an INVITE: answered, with the SDP answer) |
| `ACK` | Confirms a 200 to an INVITE |
| `BYE` | Hang up |
| `CANCEL` | Give up on a call that hasn't been answered |
| `OPTIONS` | "Are you alive?" pings between SBCs and trunks |
| `REFER` | Transfer |
| `SUBSCRIBE` / `NOTIFY` | Busy lamp fields (who is on a call) |
| `401` / `407` | "Authenticate": the client retries with a digest of its password |

dart_pabx accepts SIP on five **transports**, at the same time:

| Transport | Typical port | Used by |
|---|---|---|
| UDP | 5060 | Most desk phones and softphones |
| TCP | 5060 | Phones that need larger messages |
| TLS | 5061 | Encrypted signalling: Teams, secure phones, another PBX |
| WS | 80 / 8080 | WebSocket (browsers), unencrypted; LAN only |
| WSS | 443 | Secure WebSocket: browsers and web softphones |

A phone is always called back over the connection it registered on, so
phones behind NAT work without port forwarding.

## 🎙️ Media

The audio travels separately from SIP, as **RTP** packets over UDP. The
**SDP** in each INVITE and 200 OK says which address, port and codecs to
use. dart_pabx has three media modes (`pbx.media`):

| Mode | Audio path | Use it when |
|---|---|---|
| `direct` | Phone ⇄ phone; the PBX never touches audio | All phones are on one LAN |
| `inprocess` | Phone ⇄ PBX relay ⇄ phone | Anything on the internet; **required for Teams** |
| `rtpengine` | Through an external rtpengine | You already run rtpengine |

With `inprocess` the PBX rewrites the SDP so both sides send audio to
the server (`advertiseAddress`, ports in `rtpPorts`), and relays between
them. Because it handles every packet, it can also:

- **Convert RTP ⇄ SRTP.** SRTP is encrypted RTP. dart_pabx uses SDES
  keys, which travel in the SDP as `a=crypto` lines. That's why SRTP is
  only private when the signalling is on TLS or WSS. Teams requires
  SRTP; most desk phones don't support it. The relay bridges the two.
- **Translate codecs**: PCMU (G.711 µ-law), PCMA (G.711 A-law) and
  G.722 (wideband), when the two sides share none.
- **Hang up dead calls** when no audio arrives for `mediaTimeoutSeconds`.

## 🧱 How dart_pabx is built

dart_pabx is written in pure Dart. It is a workspace of packages on top
of the [dart_sip](https://github.com/KellyKinyama/dart_sip) SIP stack:

| Package | Role |
|---|---|
| `pabx_core` | Config, extensions, trunks, events |
| `pabx_store` | Where extensions and trunks are kept (memory + JSON snapshot) |
| `pabx_dialplan` | Turns a dialled number into a decision |
| `pabx_call` | Call control on dart_sip's B2BUA: routing, features, trunk trust |
| `pabx_media_engine` | The in-process relay: RTP/SRTP, codec translation |
| `pabx_presence` | Busy lamp fields |
| `pabx_cdr` | Call detail records (CSV, webhook) |
| `pabx_admin` | Live SIP trace over WebSocket |
| `pabx_server` | The deployable program: YAML config, listeners, scanner guard |
| `pabx_testkit` | Virtual phones for tests |

Inside the server, one logical SIP transport merges all listeners and
splits traffic into lanes:

```text
 UDP/TLS/WSS listeners ─ (trace tap, scanner guard) ─ demux ─┬─ registrar     REGISTER
                                                             ├─ presence      SUBSCRIBE/NOTIFY
                                                             ├─ keepalive     OPTIONS to trunks
                                                             └─ calls (B2BUA) INVITE ... BYE
```

## 🔀 Where a dialled number goes

When an INVITE arrives, the PBX first asks **who is calling**: a
registered extension (proven by its digest password) or a configured
trunk (recognised by its address and trusted without a password).
Anyone else is challenged and refused.

**Calls from an extension** are matched in this order:

1. **Emergency numbers**, always to the emergency trunk, even from a
   disabled extension.
2. **Feature codes**: `*8` pickup, `**101` directed pickup, park slots
   (`*67` withholding is a prefix and applies before routing).
3. **Ring groups**, then **extensions**.
4. **PBX routes**: numbers served by another PBX registered as a trunk
   extension.
5. **Outbound rules**: patterns like `_+.` → a trunk.
6. Otherwise `404 Not Found`.

**Calls from a trunk** (a carrier, Teams) can only reach:

1. **Inbound routes**: a DID like `+15550100` → an extension or ring
   group (also tried with a `+` added, since carriers often omit it);
2. **PBX routes** allowed for that trunk;
3. otherwise `404`.

So a carrier or Teams can never use your PBX to dial out. Chapter 3
configures each of these.

## ✅ Checkpoint

You can explain:
- why a call through dart_pabx has two Call-IDs;
- why Teams needs `media: inprocess`;
- why SRTP keys are only safe over TLS or WSS;
- what happens to an INVITE from an unknown address.

---

[< Index](README.md) | [Next: Prerequisites >](01-PREREQUISITES.md)
