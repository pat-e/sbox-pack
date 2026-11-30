#!/usr/bin/env bash
# install/nftables.sh — the nftables app: a default-drop firewall for host
# sockets that leaves Docker's and fail2ban's tables alone.
#
# What it sets up, and who reads it:
#   - /etc/nftables.conf with only "table inet sbox" (Debian's file, which
#     starts with "flush ruleset", is at its end, commented). nftables.service
#     loads it at boot.
#   - /etc/systemd/system/nftables.service.d/10-sbox.conf: stopping the
#     service deletes only that table instead of flushing every rule.
#   - /etc/sbox-pack/nftables.d/: fragments other apps add (WireGuard).
# The rules themselves are rendered and loaded by sbox_firewall_refresh
# (common.sh) at the end of the run, from the installed apps' ports
# (docs/apps/ports.md). The first activation asks for a confirmed new SSH
# login and switches itself off again after 120 s without one.
#
# Unattended: SBOX_FW_CONFIRM=yes lets the first activation happen without a
# dialog; without it the rules stay staged.
#
# Usage: nftables.sh [--dry-run]
# Exit codes: 0 ok, 1 error, 2 usage.

set -Eeuo pipefail

SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"

case "${1:-}" in
  "") ;;
  --dry-run) export SBOX_DRY_RUN=1 ;;
  -h | --help)
    sed -n '2,22p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
    exit 0
    ;;
  *) usage_error "unknown argument: $1" ;;
esac

sbox_require_root "the nftables app"
log "nftables app: firewall for host sockets; the rules are loaded at the end of this run."
pkg_install nftables
if [[ ! -d "${SBOX_NFT_FRAGMENTS}" ]]; then
  sbox_run install -d -m 0755 "${SBOX_NFT_FRAGMENTS}"
fi
# Render and check now, so a broken template fails this app's install; the
# marker is not written yet, hence the flag.
SBOX_FW_INSTALLING=1
sbox_firewall_render "${SBOX_PENDING}/nftables.conf"
if ! sbox_dry_run; then
  err=$(nft -c -f "${SBOX_PENDING}/nftables.conf" 2>&1) || die "the firewall rules do not load: ${err}"
fi
sbox_note "nftables app done. Open ports: $(SBOX_FW_INSTALLING=1 sbox_firewall_ports | paste -sd' ' -) (plus those of apps installed later)."
