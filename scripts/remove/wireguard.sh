#!/usr/bin/env bash
# remove/wireguard.sh — stop the WireGuard exit node.
#
# Stops and disables wg-quick@wg1000 and removes the forward/NAT fragment
# (/etc/sbox-pack/nftables.d/wireguard.nft); at the end of the run the
# firewall closes the port and drops those chains. The sysctl file goes too,
# but IPv4 forwarding is not switched off now: Docker needs it for its
# containers, and switches it on again at boot by itself.
#
# The server key, the peers and /etc/wireguard/wg1000.conf stay, so a later
# install brings back the same server for the same peers. --purge deletes
# them (/etc/wireguard/wg1000.{conf,key}, /etc/sbox-pack/wireguard/).
#
# Usage: wireguard.sh [--purge] [--dry-run]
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

sbox_require_root "removing wireguard"
sbox_systemctl disable --now wg-quick@wg1000.service
sbox_run rm -f -- "${SBOX_NFT_FRAGMENTS}/wireguard.nft" /etc/sysctl.d/90-sbox-forward.conf
if ((purge)); then
  sbox_run rm -f -- /etc/wireguard/wg1000.conf /etc/wireguard/wg1000.key
  sbox_run rm -rf -- /etc/sbox-pack/wireguard
  log "WireGuard removed with its keys and peers. Peers that still have the old config cannot connect to a new install."
else
  log "WireGuard stopped. The server key and the peers stay in /etc/wireguard and /etc/sbox-pack/wireguard; --purge deletes them."
fi
