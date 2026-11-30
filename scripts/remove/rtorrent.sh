#!/usr/bin/env bash
# remove/rtorrent.sh — stop rTorrent and take ruTorrent offline.
#
# Stops and disables rtorrent@<master>.service and its socket and removes
# the nginx locations (/rutorrent/, /<master>), and the GeoIP timer. The
# binary, /srv/rutorrent, the profiles and the GeoIP files stay unless
# --purge; packages (and sbox-non-free.sources) always stay. Never deleted:
# ~/.rtorrent.rc, the session in ~/.sessions and the downloads.
#
# Usage: rtorrent.sh [--purge] [--dry-run]
# Exit codes: 0 ok, 1 error, 2 usage.

set -Eeuo pipefail

SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"
# shellcheck source=scripts/lib/rtorrent.sh
source "${SBOX_ROOT}/scripts/lib/rtorrent.sh"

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
user=$(master_user)
sbox_systemctl disable --now "rtorrent@${user}.service" "rtorrent@${user}.socket" sbox-geoip-update.timer
removed=0
for f in /etc/nginx/apps/rutorrent.conf /etc/nginx/apps/rtorrent-scgi.conf; do
  if [[ -f "${f}" ]]; then
    sbox_run rm -f -- "${f}"
    removed=1
  fi
done
((removed == 0)) || sbox_nginx_reload
if ((purge)); then
  sbox_run rm -rf -- "${SBOX_RU_DIR}" "${SBOX_RU_DIR}.prev" "${SBOX_RU_PROFILES}"
  sbox_run rm -f -- "${SBOX_RT_BIN}" "${SBOX_RT_BIN}.prev" "${SBOX_RT_VERSIONS}" \
    /etc/systemd/system/rtorrent@.service /etc/systemd/system/rtorrent@.socket \
    /etc/systemd/system/sbox-geoip-update.service /etc/systemd/system/sbox-geoip-update.timer \
    /usr/share/GeoIP/GeoLite2-City.mmdb /usr/share/GeoIP/GeoLite2-ASN.mmdb
  sbox_run rm -rf -- /var/lib/sbox-pack/geoip
  sbox_systemctl daemon-reload
fi
log "rTorrent stopped and ruTorrent offline.$( ((purge)) || printf ' Binary, ruTorrent and profiles stay; --purge deletes them.') ~/.rtorrent.rc, the session and the downloads stay."
