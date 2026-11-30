#!/usr/bin/env bash
# install/qbittorrent.sh — the qbittorrent app: qBittorrent (lscr.io/linuxserver/qbittorrent, pinned).
# A Docker app: one service in the master user's ~/docker project
# (docker/compose.d/qbittorrent.yml), started with profile "qbittorrent".
#
# What it sets up:
#   - ~/docker/qbittorrent (config) and ~/torrents/qbittorrent (downloads, at the
#     same path in the container)
#   - the container: web UI on 127.0.0.1:10767, peers on 42181 tcp/udp (public,
#     published by Docker; docs/apps/ports.md)
#   - nginx: /qbittorrent/ (basic auth, plus qBittorrent's own login)
#
# Usage: qbittorrent.sh [--dry-run]
# Exit codes: 0 ok, 1 error, 2 usage.

set -Eeuo pipefail

SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"

case "${1:-}" in
  "") ;;
  --dry-run) export SBOX_DRY_RUN=1 ;;
  -h | --help)
    sed -n '2,/^# Exit codes/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
    exit 0
    ;;
  *) usage_error "unknown argument: $1" ;;
esac

sbox_require_root "the qbittorrent app"
home=$(sbox_master_home)
log "qbittorrent app: qBittorrent in ~/docker."
sbox_docker_app_install qbittorrent \
  "${home}/torrents" \
  "${home}/torrents/qbittorrent"
sbox_note "qbittorrent app done: https://$(sbox_web_host)/qbittorrent/"
sbox_note "The first login is admin with a temporary password from the log: cd ~/docker && docker compose logs qbittorrent | grep -i password. Set your own under Options > WebUI, and the default save path to ~/torrents/qbittorrent."
