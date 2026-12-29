#!/usr/bin/env bash
# remove/webircchat.sh — stop and remove the webircchat container.
#
# Stops and removes the container, drops "webircchat" from COMPOSE_PROFILES and
# removes its nginx location(s). ~/docker/webircchat (config) stays unless
# --purge; the downloads in ~/irc always stay.
#
# Usage: webircchat.sh [--purge] [--dry-run]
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

sbox_require_root "removing webircchat"
sbox_docker_app_remove webircchat "${purge}"
log "webircchat removed.$( ((purge)) || printf ' Its config in ~/docker/webircchat stays; --purge deletes it.') Downloads in ~/irc always stay."
