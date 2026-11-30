#!/usr/bin/env bash
# 0004-qbittorrent-save-path.sh — qBittorrent's default save path becomes
# ~/torrents/qbittorrent as a full path. Earlier installs told the user to
# type "~/torrents/qbittorrent", which qBittorrent does not expand (it ends
# up in /config/Downloads/~/...). Only the image's defaults and "~" paths
# are replaced; qBittorrent is restarted only when one is. No-op without the
# qbittorrent app.
set -Eeuo pipefail
SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"
sbox_marker_installed qbittorrent || exit 0
sbox_qbt_save_path
