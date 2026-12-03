#!/usr/bin/env bash
# install/flaresolverr.sh — the flaresolverr app: FlareSolverr (ghcr.io/flaresolverr/flaresolverr).
# A Docker app: one service in the master user's ~/docker project
# (docker/compose.d/flaresolverr.yml), started with profile "flaresolverr".
#
# What it sets up:
#   - the container, on 127.0.0.1:8191 (no web UI, no state, no nginx location)
#
# Usage: flaresolverr.sh [--dry-run]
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

sbox_require_root "the flaresolverr app"
log "flaresolverr app: FlareSolverr in ~/docker."
sbox_docker_app_install flaresolverr
sbox_note "flaresolverr app done."
sbox_note "In Prowlarr: Settings > Indexers > add FlareSolverr with host http://flaresolverr:8191/ and a tag; give that tag to the indexers that need it (details: ~/step_by_step_guide.txt)."
