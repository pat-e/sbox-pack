#!/usr/bin/env bash
# 0053-vm-swappiness-zero.sh — brings vm.swappiness = 0 to existing servers:
# the new /etc/sysctl.d/63-sbox-vm.conf, applied at once and again at every
# boot (Debian 13's Multi-Gen LRU still swaps at 1). Swap already in use stays
# there; ~/recommendations.txt says how to take it back.

set -Eeuo pipefail

SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"

sbox_marker_installed base || exit 0

sbox_vm_tuning

sbox_note "base: vm.swappiness = 0 in ${SBOX_VM_CONF} (Debian 13's Multi-Gen LRU still swapped out running programs at 1)."
{
  printf 'Restore vm.swappiness = 1:\n\n'
  printf '  # After Step 1, /opt/sbox-pack has the earlier file, with swappiness 1:\n'
  printf '  sudo install -m 0644 /opt/sbox-pack/sysctl/63-sbox-vm.conf %s\n' "${SBOX_VM_CONF}"
  printf '  sudo sysctl -w vm.swappiness=1\n'
  printf '  sudo rm -f /var/lib/sbox-pack/migrations/0053-vm-swappiness-zero.sh\n'
} | sbox_rollback_add "Undo 0053-vm-swappiness-zero.sh (restore vm.swappiness = 1)"
