#!/usr/bin/env bash
# remove/cli-tools.sh — uninstall the terminal tools.
#
# apt-get remove glances btop htop fastfetch tmux eza powershell (lm-sensors stays: other
# tools use it). Config files stay (/etc/glances/glances.conf, ~/.config/tmux/tmux.conf,
# /etc/modules-load.d/sbox-drivetemp.conf); --purge purges the packages (which deletes
# /etc/glances/glances.conf too) and removes /etc/modules-load.d/sbox-drivetemp.conf
# (the master's ~/.config/tmux/tmux.conf is kept). The eza/PowerShell apt sources
# belong to bootstrap.sh and stay.
#
# Usage: cli-tools.sh [--purge] [--dry-run]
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

sbox_require_root "removing cli-tools"
pkgs=()
for p in glances btop htop fastfetch tmux eza powershell; do
  if dpkg-query -W -f '${Status}' "${p}" 2>/dev/null | grep -q 'install ok installed'; then
    pkgs+=("${p}")
  fi
done
if ((${#pkgs[@]})); then
  sbox_run env DEBIAN_FRONTEND=noninteractive apt-get "$( ((purge)) && printf purge || printf remove)" -y \
    -o "DPkg::Lock::Timeout=${SBOX_APT_LOCK_TIMEOUT}" "${pkgs[@]}"
fi
if ((purge)); then
  sbox_run rm -f "${SBOX_DRIVETEMP_CONF}"
fi
sbox_bashrc_block cli-tools ""
log "cli-tools removed (${pkgs[*]:-nothing was installed})."
