#!/usr/bin/env bash
# 0043-reserved-ports.sh — installs /etc/sysctl.d/62-sbox-reserved-ports.conf
# on existing servers and applies it at once, so outgoing connections no
# longer take sbox-pack's ports in the ephemeral range (a webircchat update
# failed with "0.0.0.0:50002: address already in use"). Connections that are
# open keep their port until they close.

set -Eeuo pipefail

SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"

sbox_marker_installed base || exit 0

sbox_reserved_ports

if [[ -f "${SBOX_PORT_RESERVE_CONF}" ]]; then
  sbox_note "base: sbox-pack's ports (FTP passive, qBittorrent, webircchat DCC, WireGuard) are reserved, so outgoing connections cannot block them (${SBOX_PORT_RESERVE_CONF})."
  {
    printf 'Give these ports back to outgoing connections:\n\n'
    printf '  sudo rm -f %s\n' "${SBOX_PORT_RESERVE_CONF}"
    printf '  sudo sysctl -w net.ipv4.ip_local_reserved_ports=""\n'
    printf '  sudo rm -f /var/lib/sbox-pack/migrations/0043-reserved-ports.sh\n'
  } | sbox_rollback_add "Undo 0043-reserved-ports.sh (stop reserving sbox-pack's ports)"
fi
