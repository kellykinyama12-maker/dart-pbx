# 📘 dart_pabx SBC Training Manual

A hands-on course in configuring, deploying and testing **dart_pabx** as
a SIP PBX and Session Border Controller (SBC), up to a working Microsoft
Teams Direct Routing connection.

Each chapter explains what is going on, then has you do it. You build
the server, run it on your own machine, deploy it to a cloud server,
connect phones and Teams, and test every layer with the tools the
project ships. By the end you can stand up a new SBC from nothing and
work out why a call failed.

## 🎯 What you will build

```text
  Teams clients                                  phones and softphones
       │                                                  │
  Microsoft 365                                 SIP over UDP 5060,
       │ SIP over TLS 5061, SRTP media          TLS 5061 or WSS 443
       ▼                                                  ▼
  ┌─────────────────────── cloud server ───────────────────────┐
  │ dart_pabx (SBC)                                            │
  │   registrar, dial plan, B2BUA call control                 │
  │   media relay: RTP ⇄ SRTP, PCMU ⇄ PCMA ⇄ G.722             │
  │   call records · live SIP trace (wss 8089) · fail2ban      │
  └────────────────────────────────────────────────────────────┘
       ▲
       │ SIP over TLS, registered like a phone
  another PBX or IVR (optional)
```

## 🗺️ Chapters

| # | Chapter | You will |
|---|---|---|
| 0 | [Concepts](00-CONCEPTS.md) | Learn what a PBX, an SBC and a B2BUA are, and how SIP and media flow through dart_pabx |
| 1 | [Prerequisites](01-PREREQUISITES.md) | Get the tools, the repositories, a server and a domain |
| 2 | [Building and running locally](02-BUILD-AND-RUN-LOCALLY.md) | Build the PBX, run it on your PC and make a first call |
| 3 | [Configuration](03-CONFIGURATION.md) | Learn every section of `pabx.yaml`: listeners, media, extensions, dial plan, trunks |
| 4 | [Deploying to a cloud server](04-DEPLOYMENT.md) | Install the SBC with `setup.sh`, start it, upgrade it and roll back |
| 5 | [Microsoft Teams Direct Routing](05-TEAMS-DIRECT-ROUTING.md) | Pair the SBC with Teams and route calls both ways |
| 6 | [Security](06-SECURITY.md) | Harden the firewall, ban scanners, manage passwords and trace tokens |
| 7 | [Testing](07-TESTING.md) | Run the automated suites, test real audio, and sign off a deployment |
| 8 | [Monitoring and troubleshooting](08-MONITORING-AND-TROUBLESHOOTING.md) | Read logs and call records, use the live SIP trace, fix common faults |
| 9 | [Multitenancy](09-MULTITENANCY.md) | Serve several customers from one PBX: how tenants work, their configuration, onboarding a hosted Teams customer |

Work through them in order the first time. Chapters 3, 7, 8 and 9 also
serve as references afterwards.

## ✍️ Conventions

- **Placeholders.** `sbc.example.com` is the SBC's host name,
  `example.com` your Microsoft 365 domain, `203.0.113.10` the server's
  public IP, and `+15550100`-style numbers your own numbers. Replace
  them everywhere.
- **Where to run commands.** `PS>` is PowerShell on your Windows PC, `$`
  a shell on your PC (Git Bash, WSL, macOS or Linux), and `#` a root
  shell on the server (`ssh root@sbc.example.com`).
- Each chapter ends with a **✅ Checkpoint** (what must work before you
  continue) and some chapters have a **🧪 Exercise**.

## 📚 Reference documents

The manual teaches; these documents hold the full detail it points to:

| Document | Contents |
|---|---|
| [DEPLOY.md](../DEPLOY.md) | The reference deployment, operations, SIP trace, banning |
| [TEAMS-SETUP.md](../TEAMS-SETUP.md) | Teams Direct Routing in full, including an Asterisk IVR behind the SBC |
| [TEAMS-DIRECT-ROUTING.md](../TEAMS-DIRECT-ROUTING.md) | Which Direct Routing requirements are met, and the gaps |
| [STATUS.md](../STATUS.md) | What works, how it is verified, known gaps |
| [REPOSITORIES.md](../REPOSITORIES.md) | The repositories dart_pabx is built from |

---

[Start: Concepts >](00-CONCEPTS.md)
