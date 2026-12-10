#!/bin/bash
# Build the Linux binary here and roll it out:  deploy/upgrade.sh root@SERVER
set -euo pipefail
TARGET=${1:?usage: upgrade.sh user@server}
cd "$(dirname "$0")/.."
mkdir -p build/linux
dart compile exe --target-os=linux --target-arch=x64 -DPABX_VERSION="$(git describe --always --dirty)" \
  packages/pabx_server/bin/pabx_server.dart -o build/linux/pabx_server
scp -q build/linux/pabx_server "$TARGET:/tmp/pabx_server.new"
ssh "$TARGET" 'install -m 0755 /tmp/pabx_server.new /opt/pabx/pabx_server &&
  rm /tmp/pabx_server.new && systemctl restart pabx && sleep 2 &&
  systemctl is-active pabx && journalctl -u pabx -n 1 -o cat --no-pager'