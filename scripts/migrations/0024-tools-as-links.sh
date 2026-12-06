#!/usr/bin/env bash
# 0024-tools-as-links.sh — /usr/local/sbin/sbox-alert (base app) and
# /usr/local/sbin/sbox-f2b-ignore (fail2ban app) become links into
# /opt/sbox-pack/scripts, like sbox and sbox-compose. They were copies made
# at install time, which sbox update never refreshed: a server installed
# with v0.1.11 kept the sbox-alert that reports mdadm's DeviceDisappeared at
# every boot as critical, although v0.1.12 made it info. From now on both
# follow every update and rollback. Alerts recorded before stay as they are
# (acknowledge them on the dashboard's Health page).
set -Eeuo pipefail
SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"
if sbox_marker_installed base; then
  sbox_link_tool sbox-alert
fi
if sbox_marker_installed fail2ban && [[ -e /usr/local/sbin/sbox-f2b-ignore ]]; then
  sbox_link_tool sbox-f2b-ignore
fi
