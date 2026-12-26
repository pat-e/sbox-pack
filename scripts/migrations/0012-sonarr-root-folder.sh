#!/usr/bin/env bash
# 0012-sonarr-root-folder.sh — gives an existing Sonarr the root folder ~/tv
# (Settings > Media Management > Root Folders), as a fresh sonarr install now
# does, unless it has it already. Root folders the user added stay. A
# stopped Sonarr is skipped with a note (sbox_sonarr_rootfolder --if-running).
# No-op without the sonarr app.
set -Eeuo pipefail
SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"
sbox_marker_installed sonarr || exit 0
sbox_sonarr_rootfolder --if-running
