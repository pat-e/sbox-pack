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
#   - Syncthing's settings (sbox_syncthing_setup): no second login; on the
#     first setup only (no config.xml yet, e.g. not --import'ed) also no
#     "no password" warning and new folders under ~/sync as a full path
#     ("~" is /config in the container). Later changes are the user's.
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
first=0
[[ -e "$(sbox_docker_dir)/syncthing/config.xml" ]] || first=1
sbox_docker_app_install syncthing \
  "${home}/sync"
if ((first)); then
  sbox_syncthing_setup first
  sbox_note "Syncthing: new folders start under ${home}/sync (Settings > Defaults)."
fi
sbox_app_login syncthing fresh
sbox_note "syncthing app done: https://$(sbox_web_host)/syncthing/"
