# 8. 🔍 Monitoring and troubleshooting

When a call fails you have three sources of evidence: the **log** (what
the PBX decided), the **call records** (what happened to each call), and
the **live SIP trace** (every message on the wire). This chapter shows
how to read each, then works through the common faults.

## 📜 The log

The PBX logs to the systemd journal:

```bash
# journalctl -u pabx -f -o cat                   # follow live
# journalctl -u pabx --since '-1h' -o cat         # the last hour
# journalctl -u pabx --since today -o cat | grep -E 'error|warn'
```

Each line is a UTC timestamp, a level and a message:

| Level | Examples | Meaning |
|---|---|---|
| `info` | `dart_pabx sbc.example.com listening on ...` | Start-up, shutdown, trunk host back up, trace clients |
| `warn` | `trunk teams host sip2.pstnhub.microsoft.com down (timeout)`, `call ...: no media for 60s, hanging up` | Something to look at |
| `error` | `cannot open SIP listeners: ...`, a config error | The PBX can't do its job |
| `event` | `registered 100 at sip:ext100@198.51.100.7:52344 for 3600s` | Registrations and call progress |
| | `call <id> started: 100 -> +15550199` | |
| | `call <id> answered by 101`, `... ended: busy (486)` | |
| `media` | `call <id>: 8a2e in 1500 out 1498 dropped 0; ...` | Packets relayed per leg when a call ends |
| `cdr` | `<id>: 100 -> 101 answered by 101, ring 3s, talk 42s` | The call record |
| `guard` | `sip scan from 192.0.2.7 port 5060 UDP: OPTIONS sip:1@1` | Abuse, acted on by fail2ban |

**Reading a `media` line:** each leg shows packets received from it
(`in`) and sent to it (`out`). `in 0` on one leg means that side's
audio never reached the server: its firewall or NAT is blocking it, or
it is sending somewhere else.

## 💥 Crashes and restarts

systemd restarts the PBX if it dies. Check that it isn't happening:

```bash
# systemctl show pabx -p NRestarts -p ActiveEnterTimestamp
# journalctl -u pabx --since today | grep -c 'Unhandled exception'      # 0 is good
# journalctl -u pabx --since today | grep -A 12 'Unhandled exception' | head -40
```

`NRestarts` counts automatic restarts since the last manual one. Any
crash is a bug: save the stack trace for the developers.

## 🧾 Call detail records

`/var/lib/pabx/cdr.csv` gets one line per call, when it ends:

| Column | Contents |
|---|---|
| `call_id` | The A leg's Call-ID (find it in the SIP trace) |
| `started_at`, `answered_at`, `ended_at` | UTC times |
| `from`, `dialled` | Caller and the number dialled |
| `caller_extension` | The calling extension, if any |
| `from_trunk`, `to_trunk` | e.g. `teams` |
| `answered_by`, `picked_up` | Who answered, and whether by pickup |
| `disposition` | `answered`, `busy`, `noAnswer`, `cancelled`, `rejected`, `failed` |
| `sip_status` | The final SIP code for unanswered calls (`486`, `404`, ...) |
| `ring_seconds`, `talk_seconds` | |
| `transfers`, `final_caller`, `final_callee`, `merged_into` | What transfers did to the call |

```bash
# tail -20 /var/lib/pabx/cdr.csv
# grep -c ',failed,' /var/lib/pabx/cdr.csv       # failed calls
```

## 📡 Live SIP trace

Streams every SIP message the SBC sends or receives, on every listener,
to authenticated WebSocket clients. It shows exactly what Teams, a
carrier or a phone sent, and what the SBC answered.

**Enable it** (once). Make a token, store its hash, open the port:

```bash
$ token=$(openssl rand -hex 24); echo "$token"              # keep this
$ echo -n "$token" | sha256sum
```

```yaml
sipTrace:
  port: 8089
  tokenSha256: [<the sha256>]
```

```bash
# ufw allow 8089/tcp && systemctl restart pabx
# journalctl -u pabx -n 5 -o cat | grep 'SIP trace on'       # SIP trace on wss://0.0.0.0:8089/sip-trace
```

**Watch** from your PC, in the `dart_pabx` folder:

```bash
$ export SIP_TRACE_TOKEN=<token>            # PowerShell: $env:SIP_TRACE_TOKEN='<token>'
$ dart run pabx_admin:sip_trace wss://sbc.example.com:8089                    # everything
$ dart run pabx_admin:sip_trace wss://sbc.example.com:8089 --match pstnhub    # Teams only
$ dart run pabx_admin:sip_trace wss://sbc.example.com:8089 --match 15550199   # one number
$ dart run pabx_admin:sip_trace wss://sbc.example.com:8089 --json > trace.jsonl
```

Any WebSocket client works too, with the header
`Authorization: Bearer <token>`, or `?token=<token>` where headers can't
be set. With websocat:

```bash
$ websocat -H "Authorization: Bearer $SIP_TRACE_TOKEN" "wss://sbc.example.com:8089/sip-trace?match=15550199"
```

Each message is one JSON object: `time`, `direction` (`in`/`out`),
`transport`, `local`, `remote`, `size`, `firstLine`, `callId`, `message`.

**Following a whole call.** The SBC is a B2BUA, so the caller's leg and
the callee's leg have different Call-IDs. A Call-ID filter shows one
leg. To see both, filter on the number, using digits both legs share
(Teams sends `+260...`, a carrier may use `0...`).

**Privacy.** SRTP keys appear as `inline:<redacted>` and digest
responses as `response="<redacted>"`. Filters search the redacted text.
Numbers and addresses are visible, so tokens go only to people allowed
to see call details ([chapter 6](06-SECURITY.md)).

### Reading a trace: an extension calls a Teams user

```text
<-- UDP 198.51.100.7    INVITE sip:+15550199@sbc.example.com        A leg: the phone (Call-ID a1)
--> UDP 198.51.100.7    SIP/2.0 407 Proxy Authentication Required   "prove who you are"
<-- UDP 198.51.100.7    ACK
<-- UDP 198.51.100.7    INVITE ... (with Proxy-Authorization)       the phone retries with its digest
--> UDP 198.51.100.7    SIP/2.0 100 Trying
--> TLS 52.114.132.46   INVITE sip:+15550199@sip.pstnhub.microsoft.com   B leg to Teams (Call-ID b7)
<-- TLS 52.114.132.46   SIP/2.0 100 Trying
<-- TLS 52.114.132.46   SIP/2.0 183 Session Progress (SDP)          Teams' ringback as early media
--> UDP 198.51.100.7    SIP/2.0 183 Session Progress (SDP)          relayed to the phone
<-- TLS 52.114.132.46   SIP/2.0 200 OK (SDP)                        answered
--> TLS 52.114.132.46   ACK
--> UDP 198.51.100.7    SIP/2.0 200 OK (SDP)
<-- UDP 198.51.100.7    ACK
      ... talking: audio flows through the relay, not in the trace ...
<-- UDP 198.51.100.7    BYE                                         the phone hangs up
--> UDP 198.51.100.7    SIP/2.0 200 OK
--> TLS 52.114.132.46   BYE                                         the SBC ends the Teams leg
<-- TLS 52.114.132.46   SIP/2.0 200 OK
```

Where the sequence stops tells you which side failed: a final error
(`4xx`, `5xx`) from Teams on the B leg, or no `ACK` from the phone after
the 200, and so on.

## 🧯 Common faults

| Symptom | Look at | Likely cause and fix |
|---|---|---|
| Phone won't register: 401 every time | Log: `guard sip auth-failure ... user "ext100"` | Wrong password, or the phone uses a different user or domain than the HA1 was made with |
| Phone won't register: no response at all | Trace: no `<--` from the phone | Wrong server or port, firewall, or the address is banned (`fail2ban-client status pabx-auth`) |
| Registers, but calls to it fail with 480 | Log: no `registered` line recently | The registration expired, or the phone is behind NAT and dropped the flow: shorten its registration interval |
| Call gets 403 | Trace | A disabled extension, or a trunk host name instead of the paired FQDN (Teams) |
| Call gets 404 | Log `started`, then `ended: rejected (404)` | No extension, inbound route or outbound rule matches the number |
| Call gets 488 | Trace: the SDP | No common codec without the relay, or SRTP required on one side and not offered |
| Call gets 503 | Log | Outbound rules matched but their trunk is disabled or missing; no emergency trunk |
| Connected, no audio either way | `media` line: `in 0` on both legs | RTP ports blocked in ufw or the provider firewall; `advertiseAddress` not the public IP |
| One-way audio | `media` line: `in 0` on one leg | That side's NAT or firewall blocks inbound UDP, or it advertises a private address |
| Call drops after about 60 s | Log: `no media for 60s, hanging up` | Audio stopped flowing (see above), or a phone puts the call on hold without sending audio: raise `mediaTimeoutSeconds` |
| Call drops after about 30 s | Trace: 200 OK resent, no ACK | The ACK isn't reaching the SBC (NAT or SIP ALG on the phone's router): use TLS, or turn off SIP ALG |
| Teams problems | | [Chapter 5](05-TEAMS-DIRECT-ROUTING.md) |
| Everyone's calls stopped | `systemctl status pabx`, crash checks above | The service is down or restarting; a recent config change failed (`journalctl -u pabx -n 20`) |

## 📞 Reporting a problem

Collect these before asking for help:

1. The time of the failure (with time zone) and the numbers involved.
2. The SIP trace of the call (`--match <number> --json > trace.jsonl`).
3. The log around that time:
   `journalctl -u pabx --since '2026-12-10 09:00' --until '2026-12-10 09:10' -o cat`.
4. The CDR line.
5. Any recent change: config, upgrade, Teams policy.

The trace is redacted, but it still contains numbers and addresses:
share it only with people allowed to see them.

## ✅ Checkpoint

- You can follow a live call in the log and the SIP trace, and find its
  CDR.
- Given a failed call, you can say which leg failed and why.

---

[< Testing](07-TESTING.md) | [Next: Multitenancy >](09-MULTITENANCY.md)
