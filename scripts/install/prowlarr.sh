#!/usr/bin/env bash
# install/prowlarr.sh — the prowlarr app: Prowlarr (lscr.io/linuxserver/prowlarr).
# A Docker app: one service in the master user's ~/docker project
# (docker/compose.d/prowlarr.yml), started with profile "prowlarr".
#
# What it sets up:
#   - ~/docker/prowlarr (config)
#   - the container, on 127.0.0.1:9696
#   - nginx: /prowlarr (basic auth) and /prowlarr/api/ (API key; docs/apps/nginx.md)
#
# Usage: prowlarr.sh [--dry-run]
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

sbox_require_root "the prowlarr app"
log "prowlarr app: Prowlarr in ~/docker."
sbox_docker_app_install prowlarr
sbox_note "prowlarr app done: https://$(sbox_web_host)/prowlarr/"
sbox_note "On the first visit Prowlarr asks for a login method: pick Forms."
sbox_note "Apps: Sonarr at http://sonarr:8989/sonarr; FlareSolverr (if installed) at http://flaresolverr:8191."
