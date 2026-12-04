#!/usr/bin/env bash
# 0021-sabnzbd-categories-saved.sh — the SABnzbd categories sonarr and
# prowlarr, this time saved. Before, sbox-pack created them with just a name;
# SABnzbd then keeps them in memory only (it writes sabnzbd.ini only when an
# option changed), so they were gone after SABnzbd's next restart, e.g. the
# reboot right after a fresh install. sbox_sabnzbd_arr now gives each the
# next order number, which SABnzbd saves, and re-saves a category the API
# lists but sabnzbd.ini lacks. Categories already saved (also ones made by
# hand in SABnzbd) stay as they are. A stopped SABnzbd is skipped with a note
# (sbox_sabnzbd_arr --if-running). No-op without the sabnzbd app.
set -Eeuo pipefail
SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"
sbox_marker_installed sabnzbd || exit 0
sbox_sabnzbd_arr --if-running
