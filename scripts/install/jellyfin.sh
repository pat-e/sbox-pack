#!/usr/bin/env bash
# install/jellyfin.sh — the jellyfin app (optional, off by default): Jellyfin
# (lscr.io/linuxserver/jellyfin). A Docker app: one service in the master
# user's ~/docker project (docker/compose.d/jellyfin.yml), started with
# profile "jellyfin".
#
# What it sets up:
#   - ~/docker/jellyfin, seeded with network.xml (BaseUrl /jellyfin) before
#     the first start; ~/tv (Sonarr's library), mounted read-only
#   - the container, on 127.0.0.1:8096
#   - nginx: /jellyfin (Jellyfin's own login), and /jellyfin/startup… behind
#     basic auth until and after the first-run wizard
#
# Usage: jellyfin.sh [--dry-run]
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

sbox_require_root "the jellyfin app"
home=$(sbox_master_home)
dir=$(sbox_docker_dir)
log "jellyfin app: Jellyfin in ~/docker."
# The app reads these at its first start; sbox_docker_app_install starts it.
sbox_master_dir "${dir}/jellyfin"
sbox_master_dir "${home}/tv"
sbox_master_seed "${SBOX_ROOT}/docker/seed/jellyfin/network.xml" "${dir}/jellyfin/network.xml"
sbox_docker_app_install jellyfin
sbox_note "jellyfin app done: https://$(sbox_web_host)/jellyfin/"
sbox_note "Open it now and finish the wizard: it asks for your web login first, then creates Jellyfin's admin account. Library: ${home}/tv (read-only)."
