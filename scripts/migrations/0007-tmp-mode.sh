#!/usr/bin/env bash
# 0007-tmp-mode.sh — /tmp back to 1777 (everyone may write, only the owner
# may delete). From rc.18 to rc.26, `sbox install <app>` set /tmp to 0755
# while fetching the app's files (install -d on the folder of a mktemp
# file). Then apt-get update failed to check the package lists ("Unable to
# mkstemp /tmp/apt.sig..."): apt checks them as the user _apt, which could
# no longer write to /tmp. A reboot also fixes it (/tmp is a tmpfs); this
# fixes it now. Only a root-owned /tmp that lost its usual mode is changed.
set -Eeuo pipefail
SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"
[[ -d /tmp && ! -L /tmp ]] || exit 0
mode=$(stat -c '%a %U' /tmp)
if [[ "${mode}" != "1777 root" && "${mode}" == *" root" ]]; then
  if sbox_dry_run; then
    log "Would set /tmp back to mode 1777 (it is ${mode% *})."
    exit 0
  fi
  chmod 1777 /tmp
  log "/tmp was mode ${mode% *}; set back to 1777, so apt can check package lists again."
fi
