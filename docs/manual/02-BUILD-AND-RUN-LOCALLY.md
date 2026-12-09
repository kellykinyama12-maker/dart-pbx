# 2. 🛠️ Building and running locally

In this chapter you build dart_pabx, check it with the CI gate, run it on
your own PC, and make a call between two softphones. Everything here
runs on your machine. No server is needed yet.

## 📥 Fetch dependencies and run the CI gate

From the `dart_pabx` folder:

```bash
$ cd dart_pabx
$ dart pub get
$ dart run tool/ci.dart
```

`tool/ci.dart` is the same gate every change must pass. It checks the
formatting, runs the analyzer with all lints, and runs every package's
unit tests. It ends with:

```text
CI passed.
```

If it fails, the cause is almost always a sibling repository missing or
in the wrong place (see [chapter 1](01-PREREQUISITES.md#-the-repositories)).

Options you will use later:

| Command | Adds |
|---|---|
| `dart run tool/ci.dart --all` | Loopback tests: a real PBX and virtual phones over sockets |
| `dart run tool/ci.dart --interop` | The flutter_sip_ua interop suite (needs Flutter) |
| `dart run tool/ci.dart --linux` | Cross-compiles the Linux server binary into `build/linux/` |

## 🧪 Lab: a PBX on your PC

**1. Write a lab config.** Create a folder outside the repository, for
example `C:\lab` or `~/lab`, with this `pabx.yaml`. Replace
`192.168.1.10` with your PC's LAN address (`ipconfig` on Windows, `ip
addr` on Linux):

```yaml
pbx:
  domain: pbx.lab
  bindAddress: 0.0.0.0
  advertiseAddress: 192.168.1.10   # your PC's LAN IP
  listeners:
    - {transport: udp, port: 5060}
  media: inprocess                 # the PBX relays the audio
  rtpPorts: 20000-20100
cdr:
  csv: cdr.csv                     # next to this file
extensions:
  - {number: '100', sipUser: alice, password: alice-secret-100, displayName: Alice}
  - {number: '101', sipUser: bob, password: bob-secret-101, displayName: Bob}
```

**2. Start it** from the `dart_pabx` folder:

```bash
$ dart run pabx_server:pabx_server --config C:/lab/pabx.yaml
```

```text
2026-12-09T23:47:13.610973Z warn  extensions[0] (100): plaintext password in config; replace it with "ha1: 27fc9c61302ae8def170ebf105a07357"
2026-12-09T23:47:13.615829Z warn  extensions[1] (101): plaintext password in config; replace it with "ha1: 31d4570177bd8c92652e92069b74c254"
2026-12-09T23:47:13.661692Z info  dart_pabx pbx.lab listening on udp://0.0.0.0:5060, media inprocess, 2 extensions, 0 trunks, CDRs to cdr.csv
```

Each log line is a UTC time, a level, then the message. The warnings
are expected: plaintext passwords work, but the server tells you the
**HA1** to store instead. HA1 is `md5(sipUser:domain:password)`, which
is what digest authentication needs. A deployed config holds only HA1s
([chapter 3](03-CONFIGURATION.md#-extensions)).

If Windows Firewall asks, allow Dart on private networks. If port 5060
is taken (another softphone or PBX), change the listener port.

**3. Register two softphones.** On your PC and a second device (or two
softphone instances), create accounts:

| Field | Phone 1 | Phone 2 |
|---|---|---|
| User / user name | `alice` | `bob` |
| Domain / server | `192.168.1.10` | `192.168.1.10` |
| Password | `alice-secret-100` | `bob-secret-101` |
| Transport | UDP, port 5060 | UDP, port 5060 |

The PBX logs each registration:

```text
... event registered 100 at sip:alice@192.168.1.23:52344 for 3600s
```

**4. Call.** From Alice dial `101`. Bob rings; answer and talk, then
hang up. The log tells the story of the call:

```text
... event call 6f1c... started: 100 -> 101
... event call 6f1c... answered by 101
... event call 6f1c... ended: answered
... media call 6f1c...: 8a2e in 212 out 210 dropped 0; c41f in 210 out 212 dropped 0
... cdr   6f1c...: 100 -> 101 answered by 101, ring 3s, talk 10s
```

The `media` line shows the packets relayed for each leg (named by its
tag). Similar in/out counts and `dropped 0` mean audio flowed both ways. The call record is
also in `C:\lab\cdr.csv`.

**5. Stop the PBX** with Ctrl+C. It logs `received SIGINT, shutting
down` and `stopped`.

## 🧪 Exercise

1. Replace both `password:` entries with the `ha1:` values from the
   warnings and restart. The warnings disappear and the phones still
   register.
2. Change Bob's password in his softphone to something wrong. The PBX
   refuses the registration with `401`, and logs a `guard sip
   auth-failure` line after the phone sends the wrong credentials.
3. Dial `102`, which doesn't exist. Alice's phone shows `404 Not Found`.

## 📦 Build the Linux server binary

The server runs as one self-contained executable with no Dart SDK on the
server. Build it from any OS:

```bash
$ dart compile exe --target-os=linux --target-arch=x64 \
    packages/pabx_server/bin/pabx_server.dart -o build/linux/pabx_server
```

or `dart run tool/ci.dart --linux`, which runs the CI gate first.
`build/linux/pabx_server` is what chapter 4 copies to the server.

## ✅ Checkpoint

- `dart run tool/ci.dart` prints `CI passed.`
- Two softphones registered to your local PBX and talked to each other.
- `build/linux/pabx_server` exists.

---

[< Prerequisites](01-PREREQUISITES.md) | [Next: Configuration >](03-CONFIGURATION.md)
