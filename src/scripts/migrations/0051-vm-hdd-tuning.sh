#!/usr/bin/env bash
# 0051-vm-hdd-tuning.sh — brings the base app's VM and hard disk settings to
# existing servers: /etc/sysctl.d/63-sbox-vm.conf (swappiness 1, fixed dirty
# limits) and /etc/udev/rules.d/69-sbox-readahead.rules (read-ahead of
# rotational disks and arrays at most 256 KiB). Both take effect at once and
# again at every boot. Swap already in use stays there; ~/recommendations.txt
# says how to take it back.

set -Eeuo pipefail

SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"

sbox_marker_installed base || exit 0

sbox_vm_tuning
sbox_hdd_readahead

sbox_note "base: tuned for hard disks: swappiness 1 and small, fixed write buffers (${SBOX_VM_CONF}), read-ahead of rotational disks and RAID arrays at most ${SBOX_READAHEAD_CAP_KB} KiB (${SBOX_READAHEAD_CONF})."
{
  printf 'Restore the Debian VM and hard disk read-ahead defaults:\n\n'
  printf '  sudo rm -f %s\n' "${SBOX_VM_CONF}"
  printf '  sudo sysctl -w vm.swappiness=60 vm.dirty_background_ratio=10 vm.dirty_ratio=20\n'
  printf '  sudo rm -f %s\n' "${SBOX_READAHEAD_CONF}"
  printf '  sudo udevadm control --reload-rules\n'
  printf '  # A RAID array gets its old read-ahead back at the next boot, or now with:\n'
  printf '  # sudo blockdev --setra <512-byte sectors> /dev/mdX\n'
  printf '  sudo rm -f /var/lib/sbox-pack/migrations/0051-vm-hdd-tuning.sh\n'
} | sbox_rollback_add "Undo 0051-vm-hdd-tuning.sh (restore Debian VM and HDD read-ahead defaults)"
