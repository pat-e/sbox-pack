#!/usr/bin/env bash
# install/filebrowser.sh — the filebrowser app: FileBrowser (filebrowser/filebrowser:v2).
# A Docker app: one service in the master user's ~/docker project
# (docker/compose.d/filebrowser.yml), started with profile "filebrowser".
#
# What it sets up:
#   - ~/docker/filebrowser/{config,database}; config/settings.json seeded with
#     baseURL /filebrowser before the first start (the image would copy one
#     with an empty baseURL, and FB_BASEURL loses against that file)
#   - the container, as the master user, on 127.0.0.1:19754, the home as its root
#   - nginx: /filebrowser (FileBrowser's own login; docs/apps/nginx.md)
#
# Usage: filebrowser.sh [--dry-run]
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

sbox_require_root "the filebrowser app"
home=$(sbox_master_home)
dir=$(sbox_docker_dir)
log "filebrowser app: FileBrowser in ~/docker."
# The app reads these at its first start; sbox_docker_app_install starts it.
sbox_master_dir "${dir}/filebrowser"
sbox_master_dir "${home}/docker/filebrowser/config"
sbox_master_dir "${home}/docker/filebrowser/database"
sbox_master_seed "${SBOX_ROOT}/docker/seed/filebrowser/settings.json" "${dir}/filebrowser/config/settings.json"
sbox_docker_app_install filebrowser
sbox_note "filebrowser app done: https://$(sbox_web_host)/filebrowser/"
sbox_note "The first start creates user admin with a random password: cd ~/docker && docker compose logs filebrowser | grep -i password. Change it at once."
