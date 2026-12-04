#!/usr/bin/env bash
# 0023-panel-login-form.sh — the dashboard's login form on servers with the
# dashboard: /panel/login/ (a page in the dashboard's look, like Swizzin's
# panel login), and /panel sends a browser that has not logged in yet to it
# instead of opening the browser's login popup. The rest is unchanged: every
# app keeps its web login, and the form's login is the same one, so after it
# the browser opens /rutorrent/, /sonarr/, ... without asking. No-op without
# the dashboard app.
set -Eeuo pipefail
SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"
sbox_marker_installed dashboard || exit 0
sbox_dash_nginx_install
log "Dashboard: login form at https://$(sbox_web_host)/panel/login/ (/panel opens it until you have logged in)."
