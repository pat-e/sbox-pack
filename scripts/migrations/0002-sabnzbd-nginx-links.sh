#!/usr/bin/env bash
# 0002-sabnzbd-nginx-links.sh — SABnzbd's nginx location now rewrites the
# absolute links SABnzbd builds from its internal address (the setup
# wizard's last "go to SABnzbd" link pointed at http://127.0.0.1:65080).
# Installs the new /etc/nginx/apps/sabnzbd.conf and reloads nginx (a hand
# edit goes to ~/backup first). No-op without the sabnzbd app.
set -Eeuo pipefail
SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"
sbox_marker_installed sabnzbd || exit 0
sbox_app_nginx_refresh sabnzbd
