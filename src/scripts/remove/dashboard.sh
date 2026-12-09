#!/usr/bin/env bash
# remove/dashboard.sh — take the dashboard offline.
#
# Stops sbox-dash and sbox-docker-status.timer, removes /panel (and its login form) from nginx and
# deletes the sudo rule /etc/sudoers.d/sbox-dash right away (the dashboard's
# privileges go with it). vnstat keeps collecting. --purge also removes the
# units, /etc/sbox-dash, /var/lib/sbox-dash and the user sboxdash, and gives
# /etc/vnstat.conf back to Debian's vnstat package.
#
# Usage: dashboard.sh [--purge] [--dry-run]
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

sbox_require_root "removing the dashboard"
sbox_run rm -f -- "${SBOX_DASH_SUDOERS}"
sbox_systemctl disable --now sbox-dash.service sbox-docker-status.timer
if [[ -f /etc/nginx/apps/panel.conf || -f /etc/nginx/apps/panel-login.conf || -f /etc/nginx/apps/panel-logout.conf || -f /etc/nginx/apps/panel-redirect.conf || -f /etc/nginx/conf.d/sbox-panel.conf ]]; then
  # The map in conf.d goes last: panel.conf uses it until it is gone.
  sbox_run rm -f -- /etc/nginx/apps/panel.conf /etc/nginx/apps/panel-login.conf /etc/nginx/apps/panel-logout.conf \
    /etc/nginx/apps/panel-redirect.conf /etc/nginx/conf.d/sbox-panel.conf
  sbox_nginx_reload
fi
if ((purge)); then
  sbox_run rm -f -- /etc/systemd/system/sbox-dash.service /etc/systemd/system/sbox-docker-status.service \
    /etc/systemd/system/sbox-docker-status.timer /etc/systemd/system/sbox-container@.service \
    /run/sbox-pack/docker-status.json
  sbox_run rm -rf -- /etc/sbox-dash /var/lib/sbox-dash
  if [[ -f /etc/vnstat.conf ]] && grep -q "installed by sbox-pack" /etc/vnstat.conf; then
    sbox_restore_debian_file /etc/vnstat.conf vnstat
    sbox_systemctl restart vnstat.service
  fi
  sbox_systemctl daemon-reload
  if getent passwd sboxdash >/dev/null; then
    sbox_run userdel sboxdash
  fi
fi
log "Dashboard offline, its sudo rule removed.$( ((purge)) || printf ' Config and units stay; --purge deletes them and the user sboxdash.')"
