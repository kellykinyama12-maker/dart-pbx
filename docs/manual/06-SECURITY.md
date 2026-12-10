# 6. 🛡️ Security

A SIP server on the internet is attacked within minutes: scanners probe
port 5060 every few seconds, and bots guess SSH and SIP passwords around
the clock. This chapter covers each layer of defence, how to check it,
and what to do when it locks out someone legitimate.

## 🧱 Firewall

`setup.sh` configures ufw to deny everything inbound except:

| Port | Why | Can be narrowed? |
|---|---|---|
| 22/tcp | SSH | To your admin addresses: `ufw allow from <IP> to any port 22 proto tcp` |
| 80/tcp | Let's Encrypt renewals | No (renewals come from changing addresses) |
| 5060/udp | Phones over UDP | Remove it if every phone uses TLS or WSS |
| 5061/tcp | Teams, TLS phones, another PBX | Only to Microsoft's 52.112.0.0/14 and 52.120.0.0/14, if no TLS phones use it |
| 443/tcp | WSS phones and browsers | |
| 10000–20000/udp | Media relay (`rtpPorts`) | No |
| 8089/tcp | Live SIP trace, only when enabled | To known addresses, or leave open (token required) |
| 8088/tcp | ARI (REST and events), only when enabled and used from outside | To the addresses of the programs using it, or leave open (key required) |

```bash
# ufw status numbered
```

If your cloud provider has its own firewall in front of the server, it
must allow the same ports.

## 🔑 Passwords

- Give every extension a long random password:
  `openssl rand -base64 12`. A short password is guessed within days.
- The config holds only **HA1** hashes. Passwords live in
  `/etc/pabx/credentials.txt` (root only), to hand out to users.
- An HA1 is tied to the domain: an attacker who reads it can register
  as that extension on this PBX. Protect `/etc/pabx` (root:pabx, 0750).
- To change a password: compute the new HA1, replace it in the config,
  update `credentials.txt`, restart, then update the phone.

## 🤝 Trusted trunks

Calls from a trunk's address are accepted **without a password**, so:

- Only add trunks you control or have a contract with.
- TCP and TLS trunks (Teams) are trusted only on their own transport.
  A forged UDP packet can't claim to be Teams.
- A trunk call can only reach `inboundRoutes` (and `pbxRoutes` allowed
  for it). It can never be routed back out through an outbound rule, so
  a trunk can't use your PBX for toll fraud.
- Outbound rules are the only way out. Add only the destinations you
  mean to allow. For example, `_+260.` instead of `_+.` limits calls to
  one country.

## 🚫 fail2ban: banning scanners and guessers

The PBX recognises abuse and writes a log line; fail2ban reads the
journal and blocks the address on **every port and protocol** (UDP
included). Trunks are never reported.

| Jail | Triggered by (log line) | Ban |
|---|---|---|
| `pabx-scan` | `guard sip scan from IP ...`: a request for a host that isn't this PBX (e.g. `OPTIONS sip:1@1`), or from a known scanner tool | First probe; 1 day, growing to 4 weeks |
| `pabx-auth` | `guard sip auth-failure from IP ...`: credentials sent and rejected | 5 in 10 min; 1 hour, growing to 1 week |
| `pabx-trace` | `sip-trace: rejected IP (bad or missing token)` | 5 in 10 min; 1 hour, growing to 1 week |
| `pabx-ari` | `ari: rejected IP (bad or missing key)` | 5 in 10 min; 1 hour, growing to 1 week |
| `sshd` | Failed SSH logins | 5 in 10 min; 1 hour, growing to 1 week |

A phone's first unauthenticated request and an expired-nonce retry
don't count as failures, so normal phones never trip `pabx-auth`.

**Protect your own addresses.** A ban covers SSH too, so a phone in the
office with a mistyped password could lock you out of the server. Add
your offices' public addresses to `ignoreip` in
`/etc/fail2ban/jail.d/pabx.local`:

```ini
[DEFAULT]
ignoreip = 127.0.0.1/8 ::1 198.51.100.20 198.51.100.21
```

```bash
# systemctl restart fail2ban
```

**Check it:**

```bash
# fail2ban-client status                       # jails: pabx-ari, pabx-auth, pabx-scan, pabx-trace, sshd
# fail2ban-client status pabx-scan             # banned addresses
# iptables -L f2b-pabx-scan -n -v | head       # packets dropped per address
# journalctl -u pabx -f | grep guard           # detections as they happen
```

**Unban** someone:

```bash
# fail2ban-client set pabx-auth unbanip 198.51.100.7    # or pabx-scan, pabx-trace, pabx-ari, sshd
```

## 🔭 Trace tokens

The live SIP trace shows phone numbers, addresses and call patterns, so
treat a trace token like a password.

**Issue a token** to one person:

```bash
$ token=$(openssl rand -hex 24)
$ echo -n "$token" | sha256sum        # add this hash to sipTrace.tokenSha256
```

Add the hash to the list in `/etc/pabx/pabx.yaml`, restart the PBX, and
send the token over a different channel from the connection
instructions (for example, token by SMS and instructions by email).

**Revoke** it by deleting that hash from the list and restarting.

Keep tokens and copies of server files out of Git. dart_pabx ignores a
`secrets/` folder at its root for exactly this.

## 🔐 Encryption

| Traffic | Protected by |
|---|---|
| Signalling to Teams, TLS phones, WSS phones | TLS (the SBC's Let's Encrypt certificate) |
| Signalling on UDP 5060 | Nothing: anyone on the path can read it |
| Audio with SRTP | SDES-SRTP. Keys travel in the SDP, so they are only private over TLS or WSS |
| Audio without SRTP | Nothing |

For calls that must be private, use TLS or WSS phones with
`srtp: required` on their extensions.

## 🔑 SSH

- fail2ban already bans SSH guessers.
- Prefer key-only login: put your public key in
  `/root/.ssh/authorized_keys`, then set `PasswordAuthentication no` in
  `/etc/ssh/sshd_config` and `systemctl restart ssh`. Keep a second
  session open while testing.
- Change the root password if it was ever shared.

## 🧪 Exercise

1. Watch `journalctl -u pabx -f | grep guard` for two minutes and count
   the scanners. Check that each one ends up in
   `fail2ban-client status pabx-scan`.
2. From a phone **not** in `ignoreip`, register with a wrong password
   five times. Check that its address appears in `pabx-auth`, then unban
   it.

## ✅ Checkpoint

- `fail2ban-client status` lists four jails, and `pabx-scan` has bans.
- Your office addresses are in `ignoreip`.
- Every extension password is random and at least 12 characters, and
  the config holds only HA1s.

---

[< Microsoft Teams Direct Routing](05-TEAMS-DIRECT-ROUTING.md) | [Next: Testing >](07-TESTING.md)
