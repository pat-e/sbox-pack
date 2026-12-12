#!/usr/bin/env bash
# remove/rtorrent.sh — stop and remove the rtorrent container.
#
# Stops and removes the container, drops "rtorrent" from COMPOSE_PROFILES,
# removes /rutorrent/ and conf.d/sbox-rutorrent.conf from nginx.
# ~/docker/rtorrent (session, settings, password copies) stays unless
# --purge; ~/torrents and ~/rwatch always stay.
#
# Usage: rtorrent.sh [--purge] [--dry-run]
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

sbox_require_root "removing rtorrent"
# Remove the add-only door before conf.d/sbox-rutorrent.conf (which defines its
# map and rate-limit zone). Token and ~/rtorrent-door.txt go on --purge.
if [[ -f "${SBOX_RT_DOOR_CONF}" ]]; then
  sbox_run rm -f -- "${SBOX_RT_DOOR_CONF}"
fi
if ((purge)); then
  sbox_rtorrent_add_door_off
fi
# Removes the container and /rutorrent/ (which uses the map), then the map.
sbox_docker_app_remove rtorrent "${purge}"
if [[ -f /etc/nginx/conf.d/sbox-rutorrent.conf ]]; then
  sbox_run rm -f -- /etc/nginx/conf.d/sbox-rutorrent.conf
  sbox_nginx_reload
fi
log "rtorrent removed.$( ((purge)) || printf ' ~/docker/rtorrent stays; --purge deletes it.') ~/torrents and ~/rwatch stay."
