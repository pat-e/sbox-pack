#!/usr/bin/env bash
# 0044-rtorrent-add-ratelimit.sh — raises the nginx rate limit on the ruTorrent
# add-only door (/rtorrent-add/php/addtorrent.php) from 10r/m burst=5 (503) to
# 5r/s burst=60 (429). Every magnet/torrent add sends two requests (POST plus
# the 302 redirect GET ?result[]=...), so the old limit allowed only three rapid
# clicks before returning 503 — often rejecting the follow-up GET right after a
# successful POST (adding the torrent while the add-on reported an error).
# Updates conf.d/sbox-rutorrent.conf and, when the door is enabled,
# apps/rtorrent-add.conf, then reloads nginx. Hand-edited copies are backed up
# by sbox_install_file first. No-op without the rtorrent app.

set -Eeuo pipefail

SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"

sbox_marker_installed rtorrent || exit 0

root=$(sbox_root)
sbox_install_file "${root}/nginx/conf.d/sbox-rutorrent.conf" /etc/nginx/conf.d/sbox-rutorrent.conf 0644
if [[ -f "${SBOX_RT_DOOR_CONF}" ]]; then
  sbox_install_file "${root}/nginx/apps/rtorrent-add.conf" "${SBOX_RT_DOOR_CONF}" 0644
fi
sbox_nginx_reload
sbox_note "rtorrent: raised /rtorrent-add/ rate limit to 5r/s (burst 60, HTTP 429) so rapid clicks in Torrent to Web no longer hit 503."
