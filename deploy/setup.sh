#!/bin/bash
# First-time setup of a Ubuntu 22.04/24.04 server for dart_pabx.
#
#   scp -r deploy build/linux/pabx_server root@SERVER:/tmp/
#   ssh root@SERVER 'bash /tmp/deploy/setup.sh pbx.example.com'
#
# The domain's DNS A record must point at the server. Installs: a 1 GB
# swap file (small droplets), the `pabx` user, a Let's Encrypt
# certificate (renewed by certbot, copied for the PBX by a deploy hook),
# the systemd unit, a ufw firewall, and fail2ban jails for SSH and SIP. Then copy your pabx.yaml to
# /etc/pabx/pabx.yaml and `systemctl restart pabx`.
set -euo pipefail
DOMAIN=${1:?usage: setup.sh <domain>}
HERE=$(cd "$(dirname "$0")" && pwd)

if [ ! -f /swapfile ]; then
  fallocate -l 1G /swapfile && chmod 600 /swapfile && mkswap /swapfile >/dev/null
  swapon /swapfile && echo '/swapfile none swap sw 0 0' >> /etc/fstab
fi
id pabx >/dev/null 2>&1 || useradd --system --home /var/lib/pabx --shell /usr/sbin/nologin pabx
mkdir -p /opt/pabx /etc/pabx/tls /var/lib/pabx
chown pabx:pabx /var/lib/pabx
chown root:pabx /etc/pabx /etc/pabx/tls && chmod 0750 /etc/pabx /etc/pabx/tls

export DEBIAN_FRONTEND=noninteractive
apt-get update -qq && apt-get install -y -qq certbot ufw fail2ban >/dev/null
# SSH: ban an address for 1 h after 5 failed logins in 10 min, longer for
# repeat offenders. Ubuntu's unit is ssh.service (fail2ban's default
# journal match, sshd.service, sees nothing).
cat > /etc/fail2ban/jail.d/sshd.local <<'EOF'
[sshd]
enabled = true
backend = systemd
journalmatch = _SYSTEMD_UNIT=ssh.service + _COMM=sshd
maxretry = 5
findtime = 10m
bantime = 1h
bantime.increment = true
bantime.maxtime = 1w
EOF
# SIP: the PBX logs scanners and rejected passwords ("guard" lines); ban
# scanners on the first probe and guessers after 5 failures, all ports.
install -m 0644 "$HERE/fail2ban/pabx-scan.conf" "$HERE/fail2ban/pabx-auth.conf" \
  "$HERE/fail2ban/pabx-trace.conf" "$HERE/fail2ban/pabx-ari.conf" /etc/fail2ban/filter.d/
install -m 0644 "$HERE/fail2ban/pabx.local" /etc/fail2ban/jail.d/pabx.local
systemctl enable fail2ban >/dev/null 2>&1 && systemctl restart fail2ban
# RSA 2048: Microsoft's Direct Routing guidance assumes an RSA key of at
# least 2048 bits, and Let's Encrypt's RSA certificates chain to ISRG Root
# X1 (in the Microsoft Trusted Root Program). The default ECDSA ones chain
# to ISRG Root X2 instead.
[ -d "/etc/letsencrypt/live/$DOMAIN" ] || certbot certonly --standalone \
  --non-interactive --agree-tos --register-unsafely-without-email -d "$DOMAIN" \
  --key-type rsa --rsa-key-size 2048
sed "s/__DOMAIN__/$DOMAIN/g" "$HERE/pabx-cert-hook" > /etc/letsencrypt/renewal-hooks/deploy/pabx
chmod 0755 /etc/letsencrypt/renewal-hooks/deploy/pabx
/etc/letsencrypt/renewal-hooks/deploy/pabx

[ -f /tmp/pabx_server ] && install -m 0755 /tmp/pabx_server /opt/pabx/pabx_server
install -m 0644 "$HERE/pabx.service" /etc/systemd/system/pabx.service
# Roots of Microsoft Teams' SIP certificates (see pbx.tlsTrustedCertificates).
install -o root -g pabx -m 0640 "$HERE/teams-roots.pem" /etc/pabx/tls/teams-roots.pem

# SSH, ACME renewals, SIP UDP, SIP TLS, WSS, RTP relay ports.
ufw default deny incoming >/dev/null
ufw default allow outgoing >/dev/null
for rule in 22/tcp 80/tcp 5060/udp 5061/tcp 443/tcp 10000:20000/udp; do ufw allow "$rule" >/dev/null; done
ufw --force enable >/dev/null

systemctl daemon-reload
systemctl enable pabx >/dev/null
[ -f /etc/pabx/pabx.yaml ] && systemctl restart pabx
echo "done; config: /etc/pabx/pabx.yaml, data: /var/lib/pabx, logs: journalctl -u pabx"