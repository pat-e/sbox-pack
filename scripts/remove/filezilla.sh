#!/usr/bin/env bash
# remove/filezilla.sh — stop and remove the filezilla container.
#
# Stops and removes the container, drops "filezilla" from COMPOSE_PROFILES and
# removes its nginx location(s). ~/docker/filezilla (config) stays unless
# --purge; download and data directories always stay.
#
# Usage: filezilla.sh [--purge] [--dry-run]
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

sbox_require_root "removing filezilla"
sbox_docker_app_remove filezilla "${purge}"
log "filezilla removed.$( ((purge)) || printf ' Its config in ~/docker/filezilla stays; --purge deletes it.')"
