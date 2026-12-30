#!/usr/bin/env bash
# 0052-net-backlog.sh — brings net.core.netdev_max_backlog = 16384 to existing
# servers: the new /etc/sysctl.d/61-sbox-net-buffers.conf, applied at once with
# `sysctl --system` (not in a container) and again at every boot.

set -Eeuo pipefail

SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"

sbox_marker_installed base || exit 0

sbox_net_buffers

sbox_note "base: net.core.netdev_max_backlog = 16384 in ${SBOX_NETBUF_CONF} (fewer packets dropped in bursts on fast links)."
{
  printf 'Restore the Debian netdev_max_backlog default:\n\n'
  printf '  # After Step 1, /opt/sbox-pack has the earlier file, without this setting:\n'
  printf '  sudo install -m 0644 /opt/sbox-pack/sysctl/61-sbox-net-buffers.conf %s\n' "${SBOX_NETBUF_CONF}"
  printf '  sudo sysctl -w net.core.netdev_max_backlog=1000\n'
  printf '  sudo rm -f /var/lib/sbox-pack/migrations/0052-net-backlog.sh\n'
} | sbox_rollback_add "Undo 0052-net-backlog.sh (restore Debian netdev_max_backlog default)"
