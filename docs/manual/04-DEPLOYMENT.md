# 4. 🚀 Deploying to a cloud server

In this chapter you install dart_pabx on a fresh Ubuntu server as a
systemd service with a Let's Encrypt certificate, a firewall and
fail2ban. You start it with your config, connect a phone over the
internet, and learn how to upgrade, roll back and back up.

You need everything from [chapter 1](01-PREREQUISITES.md): the server,
root SSH, and `sbc.example.com` resolving to its IP.

## 🏗️ What gets installed

```text
/opt/pabx/pabx_server                 the program (one executable)
/etc/systemd/system/pabx.service      runs it as user "pabx", restarts it on failure
/etc/pabx/pabx.yaml                   your config             (root:pabx 0640)
/etc/pabx/credentials.txt             extension passwords     (root only, 0600)
/etc/pabx/tls/fullchain.pem, privkey.pem   certificate, copied by the certbot hook
/etc/pabx/tls/teams-roots.pem         roots of Microsoft Teams' certificates
/var/lib/pabx/pbx.json, cdr.csv       store snapshot and call records
```

The service runs unprivileged, with a read-only system apart from
`/var/lib/pabx`, and is allowed to bind port 443 only through
`CAP_NET_BIND_SERVICE`.

## 1️⃣ Build and upload

On your PC, from `dart_pabx`:

```bash
$ dart compile exe --target-os=linux --target-arch=x64 -DPABX_VERSION="$(git describe --always --dirty)" \
    packages/pabx_server/bin/pabx_server.dart -o build/linux/pabx_server
$ scp -r deploy build/linux/pabx_server root@sbc.example.com:/tmp/
```

## 2️⃣ Run the setup script

```bash
$ ssh root@sbc.example.com 'bash /tmp/deploy/setup.sh sbc.example.com'
```

[`deploy/setup.sh`](../../deploy/setup.sh) is safe to run again. It:

| Step | Details |
|---|---|
| Swap | Adds a 1 GB swap file (small servers) |
| User and folders | Creates the `pabx` system user and the folders above |
| Packages | Installs certbot, ufw and fail2ban |
| fail2ban | SSH jail, plus the SIP scanner, password and trace-token jails ([chapter 6](06-SECURITY.md)) |
| Certificate | Let's Encrypt, **RSA 2048** (what Teams expects), via certbot's standalone mode on port 80 |
| Renewal hook | `/etc/letsencrypt/renewal-hooks/deploy/pabx` copies each renewed certificate to `/etc/pabx/tls/` and restarts the PBX |
| Program and service | Installs `/opt/pabx/pabx_server` and the systemd unit, enabled at boot |
| Teams roots | `/etc/pabx/tls/teams-roots.pem` |
| Firewall | ufw: deny inbound by default; allow 22/tcp, 80/tcp, 5060/udp, 5061/tcp, 443/tcp, 10000–20000/udp |

It ends with `done; config: /etc/pabx/pabx.yaml, data: /var/lib/pabx,
logs: journalctl -u pabx`. The PBX doesn't start until there is a config.

## 3️⃣ Install the config

Make a password for each extension and keep them in the root-only
credentials file; the config gets only the HA1s:

```bash
# umask 077
# for n in 100 101 102; do
    pw=$(openssl rand -base64 12)
    echo "$n user=ext$n password=$pw" >> /etc/pabx/credentials.txt
    echo "$n ha1: $(echo -n "ext$n:sbc.example.com:$pw" | md5sum | cut -d' ' -f1)"
  done
```

Write `/etc/pabx/pabx.yaml` (start from the lab config at the end of
[chapter 3](03-CONFIGURATION.md), or from
[`deploy/pabx.cloud.example.yaml`](../../deploy/pabx.cloud.example.yaml)),
paste in the HA1s, then:

```bash
# chown root:pabx /etc/pabx/pabx.yaml && chmod 0640 /etc/pabx/pabx.yaml
# systemctl restart pabx
```

## 4️⃣ Verify

```bash
# systemctl is-active pabx
active
# journalctl -u pabx -n 5 -o cat --no-pager
... info  dart_pabx sbc.example.com listening on udp://0.0.0.0:5060, tls://0.0.0.0:5061, wss://0.0.0.0:443, media inprocess, 3 extensions, 1 trunks, CDRs to /var/lib/pabx/cdr.csv
# ss -lntup | grep pabx_server       # 5060/udp, 5061/tcp, 443/tcp
# echo | openssl s_client -connect 127.0.0.1:5061 -servername sbc.example.com 2>/dev/null | grep -E 's:|i:'
```

The certificate check should show `CN=sbc.example.com`, issued by Let's
Encrypt, chaining to ISRG Root X1.

## 5️⃣ Connect a phone over the internet

| Transport | Server / proxy | Notes |
|---|---|---|
| UDP | `sbc.example.com:5060` | Most desk phones and softphones |
| TLS | `sbc.example.com:5061`, transport TLS | Encrypted signalling; use with SRTP |
| WSS | `wss://sbc.example.com:443` | Browsers and WebSocket softphones |

Account: user `ext100`, domain `sbc.example.com`, password from
`/etc/pabx/credentials.txt`. Phones behind NAT need no special settings:
the PBX answers over the flow they registered on and relays their
audio. Register two phones and call between them, as in chapter 2.

```bash
# journalctl -u pabx -f -o cat | grep -E 'event|cdr|media'
```

## 🔄 Upgrading

Keep the running binary, so you can go back:

```bash
# cp -p /opt/pabx/pabx_server /opt/pabx/pabx_server.prev
```

Then, from your PC (Git Bash, WSL, macOS or Linux):

```bash
$ deploy/upgrade.sh root@sbc.example.com
```

It builds the Linux binary, copies it, installs it, restarts the
service, and prints its status and last log line. By hand, the same is:

```bash
$ scp build/linux/pabx_server root@sbc.example.com:/tmp/
# install -m 0755 /tmp/pabx_server /opt/pabx/pabx_server && systemctl restart pabx
```

Restarting drops calls in progress, so upgrade outside working hours.
Phones re-register on their own.

**Roll back** if the new version misbehaves:

```bash
# install -m 0755 /opt/pabx/pabx_server.prev /opt/pabx/pabx_server && systemctl restart pabx
```

## 🔐 Certificate renewal

certbot renews automatically (a systemd timer) and the hook restarts the
PBX with the new certificate. Port 80 must stay open. Check now and then:

```bash
# certbot renew --dry-run
# openssl x509 -in /etc/pabx/tls/fullchain.pem -noout -enddate
```

## 💼 Backups

Everything worth keeping is in two folders:

```bash
# tar czf /root/pabx-backup-$(date +%F).tgz /etc/pabx /var/lib/pabx
$ scp root@sbc.example.com:/root/pabx-backup-*.tgz .
```

Keep backups private: they contain the private key and the credentials.
To restore onto a new server, run `setup.sh` there first, then unpack
the archive over `/` and restart the PBX.

## ✅ Checkpoint

- `systemctl is-active pabx` prints `active`, and the start-up line
  lists your listeners and extensions.
- A phone on another network registered over TLS and called another
  extension, with audio both ways.
- You have `pabx_server.prev` and a backup archive.

---

[< Configuration](03-CONFIGURATION.md) | [Next: Microsoft Teams Direct Routing >](05-TEAMS-DIRECT-ROUTING.md)
