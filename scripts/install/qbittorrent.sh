#!/usr/bin/env bash
# install/qbittorrent.sh — the qbittorrent app: qBittorrent (lscr.io/linuxserver/qbittorrent:libtorrentv1).
# A Docker app: one service in the master user's ~/docker project
# (docker/compose.d/qbittorrent.yml), started with profile "qbittorrent".
#
# What it sets up:
#   - ~/docker/qbittorrent (config) and ~/torrents/qbittorrent (downloads, at the
#     same path in the container)
#   - the container: web UI on 127.0.0.1:10767, peers on 42181 tcp/udp (public,
#     published by Docker; docs/apps/ports.md)
#   - nginx: /qbittorrent/ (basic auth; SSO via AuthSubnetWhitelist for nginx)
#   - on a new config only: seeding settings sized for the server's RAM, disk
#     type and link speed (Torrent Queueing off, disk cache, connection and
#     upload slot limits, ...; applogin.py qbittorrent_seeding_profile)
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
# A new qBittorrent (no config yet, e.g. after `sbox remove qbittorrent
# --purge`) gets sbox-pack's seeding settings once, right after its first
# start (sbox_app_login). A reinstall over an existing config keeps the
# user's settings.
new=0
[[ -e "$(sbox_docker_dir)/qbittorrent/qBittorrent/qBittorrent.conf" ]] || new=1
sbox_docker_app_install qbittorrent \
  "${home}/torrents" \
  "${home}/torrents/qbittorrent"
SBOX_QBT_NEW=${new} sbox_app_login qbittorrent fresh
sbox_note "qbittorrent app done: https://$(sbox_web_host)/qbittorrent/"
sbox_note "Downloads go to ${home}/torrents/qbittorrent (the default save path; in qBittorrent always give full paths, it does not understand ~)."
