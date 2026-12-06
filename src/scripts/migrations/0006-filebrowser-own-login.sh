#!/usr/bin/env bash
# 0006-filebrowser-own-login.sh — FileBrowser leaves the web login again
# (maintainer, 2026-11-30): behind it, its public share links asked for the
# web login. nginx gets the location without basic auth (and the
# filebrowser-share.conf of rc.20 goes), FileBrowser its own login form back.
# No-op without the filebrowser app.
set -Eeuo pipefail
SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"
sbox_marker_installed filebrowser || exit 0
sbox_run rm -f -- /etc/nginx/apps/filebrowser-share.conf
sbox_app_nginx_refresh filebrowser
# Its login (the original FileBrowser's database setting) is no longer
# touched here: migration 0025, which always follows, replaces that
# FileBrowser with FileBrowser Quantum and sets its login.
