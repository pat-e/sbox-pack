#!/usr/bin/env bash
# install/filebrowser.sh — the filebrowser app: FileBrowser Quantum
# (gtstef/filebrowser:stable; it replaced the original FileBrowser, archived
# on 2026-09-01). A Docker app: one service in the master user's ~/docker
# project (docker/compose.d/filebrowser.yml), started with profile "filebrowser".
#
# What it sets up:
#   - ~/docker/filebrowser/data; data/config.yaml seeded before the first
#     start (baseURL /filebrowser, the home as its source, the master as
#     its admin; docker/seed/filebrowser/config.yaml)
#   - the container, as the master user, on 127.0.0.1:19754, the home as its root
#   - its login: the master user and password (sbox_app_login)
#   - nginx: /filebrowser behind the web login (then FileBrowser's own);
#     only share links are public, under /filebrowser/public/
#     (docs/apps/filebrowser.md)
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
log "filebrowser app: FileBrowser Quantum in ~/docker."
# The app reads its config at the first start; sbox_docker_app_install starts it.
sbox_filebrowser_seed
sbox_docker_app_install filebrowser
sbox_app_login filebrowser fresh
sbox_note "filebrowser app done: https://$(sbox_web_host)/filebrowser/ (the master user and password: the web login, then FileBrowser's own)"
