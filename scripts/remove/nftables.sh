#!/usr/bin/env bash
# remove/nftables.sh — switch the sbox-pack firewall off.
#
# Deletes "table inet sbox" (Docker's and fail2ban's tables stay) and
# disables nftables.service. /etc/nftables.conf and the unit drop-in stay
# unless --purge, which puts Debian's original nftables.conf back from its
# oldest .bak-DATE copy and removes the drop-in. The nftables package stays.
#
# Usage: nftables.sh [--purge] [--dry-run]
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
      sed -n '2,10p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *) usage_error "unknown argument: ${arg}" ;;
  esac
done

sbox_require_root "removing the firewall"
if nft list table inet sbox >/dev/null 2>&1; then
  sbox_run nft delete table inet sbox
fi
sbox_systemctl disable nftables.service
if ((purge)); then
  original=$(find "$(dirname "${SBOX_NFT_CONF}")" -maxdepth 1 -name "$(basename "${SBOX_NFT_CONF}").bak-*" | sort | head -n 1)
  if [[ -n "${original}" ]]; then
    sbox_run install -m 0644 -o root -g root "${original}" "${SBOX_NFT_CONF}"
    log "Put Debian's nftables.conf back from ${original}. It starts with 'flush ruleset'; do not load it while Docker runs."
  fi
  sbox_run rm -f -- "${SBOX_NFT_DROPIN}"
  sbox_systemctl daemon-reload
fi
log "Firewall off: only sbox-pack's table was removed; Docker's and fail2ban's rules are untouched."
