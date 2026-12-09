# dart_pabx

A pure-Dart PABX built on:

- [`dart_sip`](../dart_sip/) for SIP signalling: transport, transactions,
  registrar, B2BUA, routing, presence and media control.
- [`dart-webrtc`](../dart-webrtc/) for WebRTC media: ICE, DTLS-SRTP, RTP and
  RTCP.
- [`media-codecs`](../media-codecs/) for G.711, G.722, Opus and friends.
- [`dart-ffmpeg`](../dart-ffmpeg/) for prompt and recording file formats.

> Status: **calling and PBX call features work end to end with real
> phones.** P0 done; P1 code complete (real-carrier checks pending);
> P2, P4 and P5 mostly done. See [docs/STATUS.md](docs/STATUS.md) for
> what works, how it is tested and what is missing,
> [ROADMAP.md](ROADMAP.md) for phases, and [docs/](docs/README.md) for
> phase logs, decisions and upstream changes.

## Training manual

New to dart_pabx? The [training manual](docs/manual/README.md) takes you
from concepts to a tested Microsoft Teams SBC in nine chapters:
configuration, deployment, Teams Direct Routing, security, testing, and
monitoring and troubleshooting.

## Features

- SIP over UDP, TCP, TLS, WS and WSS on one PBX; digest registration;
  NAT-friendly (calls go back over the registration's flow).
- Extensions, ring groups (ring-all, sequential, round-robin), trunks
  with outbound rules, inbound DIDs, emergency routing.
- Forwarding (always, busy, no answer, unreachable), DND, call waiting.
- Blind and attended transfer, call pickup (`*8`, `**<ext>`), park and
  retrieve with ring-back.
- Caller ID policy: P-Asserted-Identity, `Privacy: id`, `*67`
  withholding, E.164 normalisation of carrier caller IDs.
- Busy lamp fields (RFC 4235) for extensions and park slots.
- Call detail records to CSV and a JSON webhook.
- SIP scanners and password guessers banned by fail2ban
  ([docs/DEPLOY.md](docs/DEPLOY.md#banning-sip-scanners)).
- Live SIP trace over an authenticated WebSocket
  ([docs/DEPLOY.md](docs/DEPLOY.md#live-sip-trace)).
- Media direct between phones, through an external rtpengine, or
  relayed by the PBX itself (`media: inprocess`), with end-to-end
  SDES-SRTP and G.711/G.722 translation.

## Quick start

Source repositories and how to clone them: [docs/REPOSITORIES.md](docs/REPOSITORIES.md).
Production deployment on a cloud server: [docs/DEPLOY.md](docs/DEPLOY.md).
Connecting it to Microsoft Teams (Direct Routing): [docs/TEAMS-SETUP.md](docs/TEAMS-SETUP.md).


```bash
dart pub get
cp packages/pabx_server/example/pabx.yaml pabx.yaml   # then edit addresses
dart run pabx_server:pabx_server --config pabx.yaml
```

Point two softphones at the PBX (accounts `alice` / `bob` from the
example) and dial `100` / `101`.

### Linux server binary

Dart cross-compiles, so a Linux x64 AOT binary can be built on any host
(Windows included) and copied to the server. It has no runtime
dependencies:

```bash
dart run tool/ci.dart --linux      # or just the server:
dart compile exe --target-os=linux --target-arch=x64 \
    packages/pabx_server/bin/pabx_server.dart -o build/linux/pabx_server
scp build/linux/pabx_server pabx.yaml server:/opt/pabx/
```

Linux is the production platform: `dart:io` UDP on Windows is several
times slower for media relaying ([P2 benchmark](docs/phases/P2.md#benchmark-relay_perf_testdart-tag-perf)).

## Layout

```
dart_pabx/
  pubspec.yaml            pub workspace root
  analysis_options.yaml   shared lints (same as dart_sip)
  ROADMAP.md
  dart_test.base.yaml     shared test tags
  tool/ci.dart            CI gate
  docs/                   phase plans and logs, decision log
  packages/
    pabx_core/            domain model, config, event bus
    pabx_store/           persistence
    pabx_dialplan/        routing decisions
    pabx_call/            call control on sip_b2bua
    pabx_rtp/             plain RTP / SDES-SRTP legs
    pabx_webrtc/          WebRTC legs (ICE-lite, DTLS-SRTP)
    pabx_media/           jitter buffer, transcoding, DTMF, mixer, player, recorder
    pabx_media_engine/    in-process RtpengineTransport for sip_media
    pabx_presence/        BLF, presence, MWI
    pabx_apps/            IVR, voicemail, MoH, conference, queues, park
    pabx_cdr/             call detail records
    pabx_admin/           SIP trace WebSocket; admin API to come
    pabx_server/          deployable process
    pabx_testkit/         virtual phones and media probes for tests
```

The sibling repositories must sit next to this folder (as they do in
`C:\projects\zteams`), because dependencies use relative paths.

## Commands

From the workspace root:

```bash
dart pub get              # resolves every package in one go
dart run tool/ci.dart     # format check, analyze, unit tests (CI gate)
dart run tool/ci.dart --all       # also loopback tests
dart run tool/ci.dart --interop   # also real flutter_sip_ua phones vs the
                                  # real server (needs the Flutter SDK)
dart run tool/ci.dart --linux     # also cross-compile Linux AOT binaries
```

The reference SIP client is [`flutter_sip_ua`](../flutter_sip_ua). See
[interop/flutter_sip_ua](interop/flutter_sip_ua/README.md).

## License

MIT. See [LICENSE](LICENSE). dart_pabx is and will remain open source.
