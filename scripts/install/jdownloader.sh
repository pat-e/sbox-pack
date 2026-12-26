#!/usr/bin/env bash
# install/jdownloader.sh — the jdownloader app: JDownloader 2 (jlesage/jdownloader-2).
# A Docker app: one service in the master user's ~/docker project
# (docker/compose.d/jdownloader.yml), started with profile "jdownloader".
#
# What it sets up:
#   - ~/docker/jdownloader (config) and ~/jdownloads (downloads, /output in the
#     container)
#   - the container, on 127.0.0.1:5801 (HTTPS inside the container)
#   - nginx: /jdown/ (basic auth; the GUI has no login of its own)
#
# Usage: jdownloader.sh [--dry-run]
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

sbox_require_root "the jdownloader app"
home=$(sbox_master_home)
log "jdownloader app: JDownloader 2 in ~/docker."
sbox_docker_app_install jdownloader \
  "${home}/jdownloads"
sbox_note "jdownloader app done: https://$(sbox_web_host)/jdown/"
sbox_note "Optional: link it to MyJDownloader in its settings."
