#!/usr/bin/env bash
# 0019-alerts-conf.sh — installs /etc/sbox-pack/alerts.conf on existing
# servers so disk alert thresholds become configurable (DISK_WARN_FREE /
# DISK_CRITICAL_FREE, defaulting to 10% and 5% free, or fixed sizes like 1TiB). sbox-health reads the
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
