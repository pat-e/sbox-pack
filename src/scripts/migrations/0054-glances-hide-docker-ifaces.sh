#!/usr/bin/env bash
# 0054-glances-hide-docker-ifaces.sh — the new /etc/glances/glances.conf, which
# glances reads at its next start: its NETWORK list hides Docker's veth* and
# br-* interfaces. A hand-edited glances.conf is copied to the master's
# ~/backup first (sbox_install_file). No-op without the cli-tools app.

set -Eeuo pipefail

SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"

sbox_marker_installed cli-tools || exit 0

sbox_install_file "${SBOX_ROOT}/cli-tools/glances.conf" /etc/glances/glances.conf 0644

sbox_note "cli-tools: glances no longer lists Docker's veth* and br-* interfaces (real network cards and WireGuard stay; each container's Rx/Tx is in its containers list)."
{
  printf 'Show the Docker interfaces in glances again:\n\n'
  printf '  # After Step 1, /opt/sbox-pack has the earlier glances.conf:\n'
  printf '  sudo install -m 0644 /opt/sbox-pack/cli-tools/glances.conf /etc/glances/glances.conf\n'
  printf '  sudo rm -f /var/lib/sbox-pack/migrations/0054-glances-hide-docker-ifaces.sh\n'
} | sbox_rollback_add "Undo 0054-glances-hide-docker-ifaces.sh (show Docker interfaces in glances again)"
