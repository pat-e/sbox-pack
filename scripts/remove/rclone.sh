#!/usr/bin/env bash
# remove/rclone.sh — uninstall rclone.
#
# apt-get remove rclone (purge with --purge). fuse3 stays (other programs may
# use it), and so does /etc/fuse.conf; --purge puts Debian's back from the
# oldest fuse.conf.bak-<date>. The users' remotes in ~/.config/rclone/rclone.conf are never
# touched: they hold the cloud credentials, which are the user's.
#
# Usage: rclone.sh [--purge] [--dry-run]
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

sbox_require_root "removing rclone"
if dpkg-query -W -f '${Status}' rclone 2>/dev/null | grep -q 'install ok installed'; then
  sbox_run env DEBIAN_FRONTEND=noninteractive apt-get "$( ((purge)) && printf purge || printf remove)" -y \
    -o "DPkg::Lock::Timeout=${SBOX_APT_LOCK_TIMEOUT}" rclone
fi
if ((purge)); then
  oldest=$(find /etc -maxdepth 1 -name 'fuse.conf.bak-*' | sort | head -n 1)
  if [[ -n "${oldest}" ]]; then
    sbox_run cp -a -- "${oldest}" /etc/fuse.conf
    log "Put back ${oldest} as /etc/fuse.conf."
  fi
fi
log "rclone removed. Remotes in ~/.config/rclone stay."
