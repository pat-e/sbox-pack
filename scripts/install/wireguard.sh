#!/usr/bin/env bash
# install/wireguard.sh — the wireguard app: this server as a WireGuard
# internet exit for its peers (wg-quick@wg1000, 51000/udp, 10.100.0.0/24).
#
# Runs wireguard/sbox-wg-install.sh setup, which asks for the WAN interface
# and the endpoint address (SBOX_WG_WAN, SBOX_WG_ENDPOINT, SBOX_WG_PORT,
# SBOX_WG_SUBNET when unattended). The firewall (nftables app) opens the
# port and loads the forward and NAT chains at the end of the install run,
# once this app is marked installed.
#
# Import: with install.sh --import <dir>, an existing server config in
# <dir>/wireguard/wg1000.conf is imported (server key, port, subnet, peers),
# so the existing peers need no change.
#
# Later: sudo sbox wg peer add|list|show|remove, sudo sbox wg --status.
#
# Usage: wireguard.sh [--dry-run]
# Exit codes: 0 ok, 1 error, 2 usage.

set -Eeuo pipefail

SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"

args=(setup)
case "${1:-}" in
  "") ;;
  --dry-run) args+=(--dry-run) ;;
  -h | --help)
    sed -n '2,/^# Exit codes/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
    exit 0
    ;;
  *) usage_error "unknown argument: $1" ;;
esac

sbox_require_root "the wireguard app"
if [[ -n "${SBOX_IMPORT:-}" && -f "${SBOX_IMPORT}/wireguard/wg1000.conf" ]]; then
  args+=(--import "${SBOX_IMPORT}/wireguard/wg1000.conf")
fi
bash "${SBOX_ROOT}/wireguard/sbox-wg-install.sh" "${args[@]}"
