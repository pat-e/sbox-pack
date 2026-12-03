#!/usr/bin/env bash
# 0006-filebrowser-own-login.sh — FileBrowser leaves the web login again
# (maintainer, 2026-11-30): behind it, its public share links asked for the
# web login. nginx gets the location without basic auth (and the
# filebrowser-share.conf of rc.20 goes), FileBrowser its own login form back.
# Its master user keeps the password it has: the master password on servers
# installed with rc.11 or later; else `sudo sbox logins filebrowser` sets it.
# No-op without the filebrowser app.
set -Eeuo pipefail
SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"
sbox_marker_installed filebrowser || exit 0
sbox_run rm -f -- /etc/nginx/apps/filebrowser-share.conf
sbox_app_nginx_refresh filebrowser
db="$(sbox_docker_dir)/filebrowser/database"
if [[ -f "${db}/filebrowser.db" ]] && ! sbox_dry_run; then
  sbox_compose stop filebrowser
  sbox_compose run --rm --no-deps -T -w /database --entrypoint filebrowser filebrowser \
    config set --auth.method=json -d /database/filebrowser.db >/dev/null
  sbox_compose start filebrowser
fi
sbox_note "FileBrowser has its own login again (share links work without one): $(master_user) with the master password. If it refuses that password: sudo sbox logins filebrowser"
