# 1. 🧰 Prerequisites

What you need on your own machine, on the server, and in DNS before you
start. Chapter 2 needs only the first part; chapters 4 and 5 need all of it.

## 💻 On your PC

| Tool | Why | Check |
|---|---|---|
| [Dart SDK](https://dart.dev/get-dart) 3.6 or newer | Builds and runs the PBX | `dart --version` |
| [Flutter SDK](https://docs.flutter.dev/get-started/install) (optional) | Interop tests with real softphones, and the ZTeams Phone softphone | `flutter --version` |
| Git | Clone the repositories | `git --version` |
| An SSH client | Reach the server (built into Windows 10+, macOS and Linux) | `ssh -V` |
| A SIP softphone | Test calls by hand: [ZTeams Phone](https://github.com/kellykinyama12-maker/zteams_phone), or any SIP softphone (MicroSIP, Linphone, Zoiper) | |

dart_pabx cross-compiles its Linux server binary from Windows or macOS,
so you don't need Linux on your PC.

## 📦 The repositories

dart_pabx refers to its sibling repositories by relative path, so clone
them side by side into one folder:

```bash
$ mkdir dart-pbx-src && cd dart-pbx-src
$ git clone https://github.com/kellykinyama12-maker/dart-pbx.git dart_pabx
$ git clone https://github.com/KellyKinyama/dart_sip.git
$ git clone https://github.com/KellyKinyama/dart-webrtc.git
$ git clone https://github.com/kellykinyama12-maker/media-codecs.git
$ git clone https://github.com/kellykinyama12-maker/dart-ffmpeg.git
$ git clone https://github.com/KellyKinyama/flutter_sip_ua.git
```

The folder must be named `dart_pabx` (not `dart-pbx`). What each
repository provides is in [REPOSITORIES.md](../REPOSITORIES.md).

## ☁️ A server

| Requirement | Notes |
|---|---|
| Ubuntu 22.04 or 24.04, x86-64 | Any cloud provider. 1 vCPU and 512 MB handles a few concurrent calls; `setup.sh` adds 1 GB of swap |
| A public IPv4 address | Not behind NAT: Teams and phones connect to it directly |
| Root SSH access | `ssh root@203.0.113.10` |
| Provider firewall | If your provider has one in front of the server, open the same ports as in [chapter 6](06-SECURITY.md#-firewall) |

## 🌐 A domain name

The SBC needs a host name, for example `sbc.example.com`, with a DNS
**A record** pointing at the server's public IP. Let's Encrypt checks it
when issuing the certificate, phones use it to connect, and Teams pairs
with it.

```bash
$ nslookup sbc.example.com          # must return 203.0.113.10
```

**For Microsoft Teams**, the host name must be in a domain verified in
your Microsoft 365 tenant (`example.com` or the subdomain itself).
`*.onmicrosoft.com` can't be used. A domain that is new to the tenant
needs at least one user with a UPN in it and a Teams licence before the
SBC can be paired. Allow up to 24 hours for that to take effect.

## 🏢 For Teams Direct Routing (chapter 5)

| Requirement | Notes |
|---|---|
| Teams administrator rights | To pair the SBC and set voice routing |
| Microsoft Teams PowerShell | `Install-Module MicrosoftTeams`, then `Connect-MicrosoftTeams` |
| Teams Phone licences | For each Teams user who calls through the SBC |
| Numbers | A Direct Routing number (`+E164`) for each Teams user, and one per extension Teams should be able to call |

## ✅ Checkpoint

- `dart --version` prints 3.6 or newer.
- The six repositories sit side by side, with dart_pabx in `dart_pabx/`.
- You can `ssh root@sbc.example.com`, and the name resolves to the
  server's IP.

---

[< Concepts](00-CONCEPTS.md) | [Next: Building and running locally >](02-BUILD-AND-RUN-LOCALLY.md)
