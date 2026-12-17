#!/usr/bin/env bash
# remove/fail2ban.sh — stop fail2ban.
#
# Stops and disables fail2ban.service; its nftables table goes with it. The
# package stays. sbox-pack's jail, filter and action files, the whitelist and
# the permanent blacklist stay unless --purge.
#
# Usage: fail2ban.sh [--purge] [--dry-run]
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
      sed -n '2,9p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *) usage_error "unknown argument: ${arg}" ;;
  esac
done

sbox_require_root "removing fail2ban"
sbox_systemctl disable --now fail2ban.service
if ((purge)); then
  sbox_run rm -f /etc/fail2ban/jail.d/00-sbox-defaults.local "${SBOX_F2B_JAIL}" \
    /etc/fail2ban/jail.d/00-ignoreip.local /etc/fail2ban/jail.d/00-ignoreip.local.lock \
    /etc/fail2ban/filter.d/nginx-sbox-probe.conf /etc/fail2ban/filter.d/nginx-sbox-applogin.conf \
    /etc/fail2ban/filter.d/sbox-blacklist.conf /etc/fail2ban/action.d/sbox-blacklist.conf \
    /etc/fail2ban/sbox-blacklist.list /etc/fail2ban/sbox-blacklist.list.lock \
    /usr/local/sbin/sbox-f2b-ignore
fi
log "fail2ban stopped.$( ((purge)) || printf ' Its sbox-pack config stays; --purge removes it.')"
