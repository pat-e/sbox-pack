#!/usr/bin/env bash
# 0019-alerts-conf.sh — /etc/sbox-pack/alerts.conf on existing servers
# (maintainer's wish 2026-12-04): the disk space alert levels, until now a
# fixed 90 % used, become DISK_WARN_FREE / DISK_CRITICAL_FREE (default 10 %
# and 5 % free; percent or an amount such as 1TiB). sbox-health reads the
# file every minute; without it the defaults apply, so the order of this
# migration and the new sbox-health does not matter. An existing file is
# the user's and is left alone.
set -Eeuo pipefail
SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"
sbox_marker_installed base || exit 0
sbox_alerts_conf
