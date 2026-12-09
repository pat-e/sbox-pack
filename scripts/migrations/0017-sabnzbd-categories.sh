#!/usr/bin/env bash
# 0017-sabnzbd-categories.sh — creates the sonarr and prowlarr categories
# (used by ~/step_by_step_guide.txt) through SABnzbd's API, leaving existing A stopped
# SABnzbd is skipped with a note (sbox_sabnzbd_arr --if-running).
# No-op without the sabnzbd app.
set -Eeuo pipefail
SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"
sbox_marker_installed sabnzbd || exit 0
sbox_sabnzbd_arr --if-running
