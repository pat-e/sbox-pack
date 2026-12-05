#!/usr/bin/env bash
# remove/prowlarr.sh — stop and remove the prowlarr container.
#
# Stops and removes the container, drops "prowlarr" from COMPOSE_PROFILES and
# removes its nginx location(s). ~/docker/prowlarr (config) stays unless
# --purge; download and data directories always stay.
#
# Usage: prowlarr.sh [--purge] [--dry-run]
# Exit codes: 0 ok, 1 error, 2 usage.

set -Eeuo pipefail

SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"

purge=0
for arg in "$@"; do
  case "${arg}" in
    --purge) purge=1 ;;
    --dry-run) export SBOX_DRY_RUN=1 ;;
    -h | --help)
      sed -n '2,/^# Exit codes/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *) usage_error "unknown argument: ${arg}" ;;
  esac
done

sbox_require_root "removing prowlarr"
sbox_docker_app_remove prowlarr "${purge}"
log "prowlarr removed.$( ((purge)) || printf ' Its config in ~/docker/prowlarr stays; --purge deletes it.')"
