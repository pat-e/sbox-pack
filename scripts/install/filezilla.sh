#!/usr/bin/env bash
# install/filezilla.sh — the filezilla app: FileZilla (jlesage/filezilla).
# A Docker app: one service in the master user's ~/docker project
# (docker/compose.d/filezilla.yml), started with profile "filezilla".
#
# What it sets up:
#   - ~/docker/filezilla (config); the master's home is /storage in the container
#   - the container, on 127.0.0.1:5800 (HTTPS inside the container)
#   - nginx: /ftp/ (basic auth; the GUI has no login of its own)
#
# Usage: filezilla.sh [--dry-run]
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

sbox_require_root "the filezilla app"
log "filezilla app: FileZilla in ~/docker."
sbox_docker_app_install filezilla
sbox_note "filezilla app done: https://$(sbox_web_host)/ftp/"
