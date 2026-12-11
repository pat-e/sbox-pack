#!/usr/bin/env bash
# remove/openspeedtest.sh — take the speed test offline.
#
# Removes the four /speedtest locations, the snippet and conf.d file, and
# reloads nginx. /srv/openspeedtest stays unless --purge.
#
# Usage: openspeedtest.sh [--purge] [--dry-run]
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

sbox_require_root "removing openspeedtest"
# The locations first: they use the zones in conf.d, so they must not
# outlive it.
sbox_run rm -f -- /etc/nginx/apps/speedtest.conf /etc/nginx/apps/speedtest-download.conf \
  /etc/nginx/apps/speedtest-upload.conf /etc/nginx/apps/speedtest-redirect.conf \
  /etc/nginx/snippets/speedtest.conf /etc/nginx/conf.d/sbox-speedtest.conf
sbox_nginx_reload
if ((purge)); then
  sbox_run rm -rf -- /srv/openspeedtest
fi
log "Speed test offline.$( ((purge)) || printf ' /srv/openspeedtest stays; --purge deletes it.')"
