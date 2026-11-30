#!/usr/bin/env bash
# install/syncthing.sh — the syncthing app: Syncthing (lscr.io/linuxserver/syncthing).
# A Docker app: one service in the master user's ~/docker project
# (docker/compose.d/syncthing.yml), started with profile "syncthing".
#
# What it sets up:
#   - ~/docker/syncthing (config, device key) and ~/sync
#   - the container: GUI on 127.0.0.1:8384, sync on 22000 tcp/udp (public,
#     published by Docker; docs/apps/ports.md); the master's home at the same path
#   - nginx: /syncthing/ (basic auth)
#
# Usage: syncthing.sh [--dry-run]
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

sbox_require_root "the syncthing app"
home=$(sbox_master_home)
log "syncthing app: Syncthing in ~/docker."
sbox_docker_app_install syncthing \
  "${home}/sync"
sbox_note "syncthing app done: https://$(sbox_web_host)/syncthing/"
sbox_note "Set ~/sync as the default folder path (Settings > General). The GUI warns that it has no password: nginx's login protects it; a GUI user of its own is optional."
