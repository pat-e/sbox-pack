#!/usr/bin/env bash
# update-docker.sh — new images for the master user's ~/docker project.
#
# Re-renders docker-compose.yml (sbox-compose install), pulls the images of
# the enabled apps (COMPOSE_PROFILES), then per app: only an app with a new
# image is stopped, saved as ~/backup/docker/<app>-before-update.7z and
# started on the new image (sbox_docker_update_apps); containers whose
# settings changed are recreated, the rest keep running. Removes containers
# no longer in the file and deletes dangling images. sbox update runs it; by hand: sudo update-docker.sh.
# Compose runs as the master user.
#
# Usage: update-docker.sh [--dry-run]
# Exit codes: 0 ok, 1 error, 2 usage.

set -Eeuo pipefail

script_path=$(readlink -f "${BASH_SOURCE[0]}")
SBOX_ROOT="${SBOX_ROOT:-$(cd "$(dirname "${script_path}")/.." && pwd)}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"

case "${1:-}" in
  "") ;;
  --dry-run) export SBOX_DRY_RUN=1 ;;
  -h | --help)
    sed -n '2,11p' "${script_path}" | sed 's/^# \{0,1\}//'
    exit 0
    ;;
  *) usage_error "unknown argument: $1" ;;
esac

sbox_require_root "update-docker.sh"
sbox_ipv6_keep_ra
bash "${SBOX_ROOT}/scripts/sbox-compose" install
# SBOX_DOCKER_IPV6 changed (migration 0014, or by hand): switch the network
# before the per-app update, which recreates single containers only.
sbox_docker_network_sync
if [[ -z "$(sbox_compose_profiles_get)" ]]; then
  log "COMPOSE_PROFILES is empty: no Docker app is enabled, nothing to pull."
  exit 0
fi
sbox_compose pull
sbox_docker_update_apps
if ! sbox_dry_run; then
  sbox_compose up -d --remove-orphans --no-recreate
fi
sbox_run docker image prune -f
log "Docker apps are up to date."
