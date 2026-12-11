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
#   - no second login (single sign-on), and once (sbox_syncthing_initial,
#     marker ~/docker/syncthing/adjusted.txt): new folders under ~/sync as a
#     full path ("~" is /config in the container), no "no password" warning.
#     Later changes are the user's; deleting the marker resets them.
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
sbox_syncthing_initial
sbox_app_login syncthing fresh
sbox_note "syncthing app done: https://$(sbox_web_host)/syncthing/"
