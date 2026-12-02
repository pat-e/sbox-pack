#!/usr/bin/env bash
# install/sonarr.sh — the sonarr app: Sonarr (lscr.io/linuxserver/sonarr, pinned).
# A Docker app: one service in the master user's ~/docker project
# (docker/compose.d/sonarr.yml), started with profile "sonarr".
#
# What it sets up:
#   - ~/docker/sonarr (config) and ~/tv, set as Sonarr's root folder (where
#     imported series go; Settings > Media Management)
#   - the container, on 127.0.0.1:8989, with the master's home at the same path
#   - nginx: /sonarr (basic auth), /sonarr/api/ and /sonarr/feed/v3/calendar/
#     (API key instead of basic auth; docs/apps/nginx.md)
#
# Usage: sonarr.sh [--dry-run]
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

sbox_require_root "the sonarr app"
home=$(sbox_master_home)
log "sonarr app: Sonarr in ~/docker."
sbox_docker_app_install sonarr \
  "${home}/tv"
sbox_app_login sonarr fresh
sbox_sonarr_rootfolder
sbox_note "sonarr app done: https://$(sbox_web_host)/sonarr/"
sbox_note "Download clients: SABnzbd at sabnzbd:8080, qBittorrent at qbittorrent:10767 (login: the master user and password); indexers come from Prowlarr (prowlarr:9696)."
