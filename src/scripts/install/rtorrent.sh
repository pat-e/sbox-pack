#!/usr/bin/env bash
# install/rtorrent.sh — the rtorrent app: rTorrent + ruTorrent in one container
# (crazymax/rtorrent-rutorrent, docker/compose.d/rtorrent.yml), started with
# profile "rtorrent" in the master user's ~/docker project.
#
# What it sets up:
#   - ~/torrents/rtorrent (downloads) and ~/rwatch (watch folder), mounted at
#     the same paths inside the container
#   - ~/docker/rtorrent/data/rtorrent/.rtorrent.rc (docker/seed/rtorrent,
#     only when there is none): the image's default settings commented out,
#     each followed by sbox-pack's (DHT auto, no PEX, peer and slot limits,
#     encryption in rTorrent 0.16's form, preallocation, no hash check on
#     completion, a piece cache of 1/8 of the RAM)
#   - ~/docker/rtorrent/data/rutorrent/conf/users/<master>/config.php (only
#     when there is none): ruTorrent's folder dialogs limited to ~/torrents
#   - ~/docker/rtorrent/passwd/: rutorrent.htpasswd empty (host nginx +
#     Authelia guard /rutorrent/), rpc.htpasswd and webdav.htpasswd kept as
#     copies of the master's htpasswd so Sonarr/Prowlarr authenticate on RPC2
#   - the container: peers on 61963/tcp (public), ruTorrent on 127.0.0.1:8080,
#     XMLRPC on the Compose network only (http://rtorrent:8000/RPC2)
#   - nginx: /rutorrent/ (Authelia) and conf.d/sbox-rutorrent.conf (the
#     CSRF check the image switches off in ruTorrent)
#
# Usage: rtorrent.sh [--dry-run]
# Exit codes: 0 ok, 1 error, 2 usage.

set -Eeuo pipefail

SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"

case "${1:-}" in
  "") ;;
  --dry-run) export SBOX_DRY_RUN=1 ;;
  -h | --help)
    sed -n '2,/^# Exit codes/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
    exit 0
    ;;
  *) usage_error "unknown argument: $1" ;;
esac

sbox_require_root "the rtorrent app"
user=$(master_user)
home=$(sbox_master_home)
dir=$(sbox_docker_dir)
log "rtorrent app: rTorrent + ruTorrent (crazymax/rtorrent-rutorrent) in ~/docker."

# rTorrent's piece cache (mmap() ceiling): an eighth of the RAM, 256 MiB to
# 1 GiB, so it leaves room for the other containers on a server with much RAM.
kb=$(awk '$1 == "MemTotal:" { print $2 }' /proc/meminfo)
pieces=$((kb / 1024 / 8))
((pieces >= 256)) || pieces=256
((pieces <= 1024)) || pieces=1024

for d in "${home}/torrents" "${home}/torrents/rtorrent" "${home}/rwatch" \
  "${dir}/rtorrent" "${dir}/rtorrent/data" "${dir}/rtorrent/data/rtorrent" "${dir}/rtorrent/data/rutorrent" \
  "${dir}/rtorrent/data/rutorrent/conf" "${dir}/rtorrent/data/rutorrent/conf/users" \
  "${dir}/rtorrent/data/rutorrent/conf/users/${user}" "${dir}/rtorrent/passwd" "${dir}/rtorrent/downloads"; do
  sbox_master_dir "${d}"
done

# The seeds are rendered into a scratch directory, then copied only where no
# file exists yet: they are the user's from the first start on.
if sbox_dry_run; then
  log "Would seed ${dir}/rtorrent/data/rtorrent/.rtorrent.rc and ruTorrent user config if missing."
else
  work=$(mktemp -d)
  trap 'rm -rf -- "${work}"' EXIT
  SBOX_FILE_TRACK=0 sbox_render_template "${SBOX_ROOT}/docker/seed/rtorrent/rtorrent.rc" "${work}/rtorrent.rc" 0644 \
    "HOME=${home}" "PIECES_MEM=${pieces}"
  SBOX_FILE_TRACK=0 sbox_render_template "${SBOX_ROOT}/docker/seed/rtorrent/user-config.php" "${work}/config.php" 0644 \
    "HOME=${home}" "MASTER=${user}"
  sbox_master_seed "${work}/rtorrent.rc" "${dir}/rtorrent/data/rtorrent/.rtorrent.rc"
  sbox_master_seed "${work}/config.php" "${dir}/rtorrent/data/rutorrent/conf/users/${user}/config.php"
fi

SBOX_RT_INSTALLING=1 sbox_rtorrent_passwd_refresh
# The map and rate-limit zone rtorrent.conf / rtorrent-add.conf use must exist
# before nginx loads the locations.
sbox_install_file "${SBOX_ROOT}/nginx/conf.d/sbox-rutorrent.conf" /etc/nginx/conf.d/sbox-rutorrent.conf 0644
sbox_docker_app_install rtorrent
# Enable the add-only door (/rtorrent-add/php/addtorrent.php) with a dedicated
# app token in ~/rtorrent-door.txt (0600) for browser add-ons (Torrent to Web).
sbox_rtorrent_add_door_on on

sbox_note "rtorrent app done: https://$(sbox_web_host)/rutorrent/ (your web login). Peers: 61963/tcp."
sbox_note "Sonarr's download client: rTorrent, host rtorrent, port 8000, URL path RPC2, no SSL, your web login."
