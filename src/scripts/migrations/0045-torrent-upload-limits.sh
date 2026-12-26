#!/usr/bin/env bash
# 0045-torrent-upload-limits.sh — raises nginx client_max_body_size for .torrent
# uploads: qui (nginx default 1 MB, HTTP 413 on a batch of ~100 files) and
# qBittorrent (20 MB) to 256 MB, the rtorrent add-only door
# (/rtorrent-add/php/addtorrent.php, when enabled) from 2 MB to 10 MB for large
# single files. Installs the files of installed apps only, then reloads nginx
# once. Hand-edited copies are backed up by sbox_install_file first.

set -Eeuo pipefail

SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"

root=$(sbox_root)
changed=0
if sbox_marker_installed qui; then
  sbox_install_file "${root}/nginx/apps/qui.conf" /etc/nginx/apps/qui.conf 0644
  changed=1
fi
if sbox_marker_installed qbittorrent; then
  sbox_install_file "${root}/nginx/apps/qbittorrent.conf" /etc/nginx/apps/qbittorrent.conf 0644
  changed=1
fi
if sbox_marker_installed rtorrent && [[ -f "${SBOX_RT_DOOR_CONF}" ]]; then
  sbox_install_file "${root}/nginx/apps/rtorrent-add.conf" "${SBOX_RT_DOOR_CONF}" 0644
  changed=1
fi
if ((changed)); then
  sbox_nginx_reload
  sbox_note "nginx: raised .torrent upload limits (qui and qBittorrent 256 MB, /rtorrent-add/ 10 MB; installed apps only)."
fi
