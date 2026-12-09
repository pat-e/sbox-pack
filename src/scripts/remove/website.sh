#!/usr/bin/env bash
# remove/website.sh — stop and remove the website container, and switch host
# nginx's `location /` back to 404.
#
# ~/website is never deleted (not even with --purge). --purge deletes only
# ~/docker/website (the container's config).
#
# Usage: website.sh [--purge] [--dry-run]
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

sbox_docker_app_remove website "${purge}"
if sbox_marker_installed nginx; then
  SBOX_WEBSITE_REMOVING=1 sbox_nginx_render_site "$(sbox_web_host)"
  sbox_run rm -f -- /etc/nginx/snippets/website.conf
  sbox_nginx_reload
fi
log "Your files in ~/website were kept."
