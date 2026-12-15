#!/usr/bin/env bash
# 0040-smart-temp-drivetemp.sh — drops the cached SMART snapshot so
# sbox-health immediately re-scans drives with `smartctl --scan-open` (fixing
# SATA drives reporting 0 C under `-d scsi`), and loads the kernel's drivetemp
# module for cli-tools so SATA drive temperatures show up in `sensors` and
# glances.

set -Eeuo pipefail

SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"

# Drop the 30-minute SMART cache so sbox_finish's sbox-health run refreshes
# SATA drive temperatures right away instead of showing stale 0 C values.
sbox_run rm -f /run/sbox-pack/smart-cache.json

sbox_marker_installed cli-tools || exit 0

sbox_drivetemp

if [[ -f "${SBOX_DRIVETEMP_CONF}" ]]; then
  sbox_note "cli-tools: drivetemp kernel module enabled (${SBOX_DRIVETEMP_CONF}) so SATA drive temperatures show up in sensors and glances."
  {
    printf 'Stop loading the drivetemp module at boot:\n\n'
    printf '  sudo rm -f %s\n' "${SBOX_DRIVETEMP_CONF}"
    printf '  sudo rm -f /var/lib/sbox-pack/migrations/0040-smart-temp-drivetemp.sh\n'
  } | sbox_rollback_add "Undo 0040-smart-temp-drivetemp.sh (stop loading drivetemp at boot)"
fi
