#!/usr/bin/env bash
# 0017-sabnzbd-categories.sh — the SABnzbd categories sonarr and prowlarr
# (the maintainer's names, used by ~/step_by_step_guide.txt for Sonarr's and
# Prowlarr's SABnzbd client), created through SABnzbd's API as a fresh
# sabnzbd install now does. Categories already there stay. A stopped
# SABnzbd is skipped with a note (sbox_sabnzbd_arr --if-running).
# No-op without the sabnzbd app.
set -Eeuo pipefail
SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"
sbox_marker_installed sabnzbd || exit 0
sbox_sabnzbd_arr --if-running
