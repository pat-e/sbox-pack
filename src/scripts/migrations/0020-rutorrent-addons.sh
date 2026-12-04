#!/usr/bin/env bash
# 0020-rutorrent-addons.sh — /etc/nginx/conf.d/sbox-rutorrent.conf again on
# servers with the rtorrent app (2026-12-04): its cross-site check now lets
# browser add-ons (Origin moz-extension://…, e.g. Torrent to Web) and
# requests without Origin and Referer through; the login is still required.
# `sbox update` does not reinstall nginx files by itself, hence this step.
# A hand-edited copy is saved to ~/backup/<date>/ first (sbox_install_file).
set -Eeuo pipefail
SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"
sbox_marker_installed rtorrent || exit 0
sbox_install_file "$(sbox_root)/nginx/conf.d/sbox-rutorrent.conf" /etc/nginx/conf.d/sbox-rutorrent.conf 0644
sbox_nginx_reload
log "ruTorrent: browser add-ons such as Torrent to Web can send torrents (with the login)."
