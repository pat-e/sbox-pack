#!/usr/bin/env bash
# 0015-sabnzbd-access.sh — two SABnzbd fixes for existing servers:
#   - the new /etc/nginx/apps/sabnzbd.conf, which no longer passes the
#     visitor's address in X-Forwarded-For (SABnzbd 5 refused the page with
#     "External internet access denied"); nginx is reloaded, a hand edit goes
#     to ~/backup first;
#   - SABnzbd ready for Sonarr (through its API), as a fresh sabnzbd install
#     now does: "sabnzbd" on its host_whitelist, so Sonarr reaches it as
#     sabnzbd:8080 (the names already there stay), and its categories saved
#     (since v0.1.8 also sonarr and prowlarr, see 0017). A stopped SABnzbd is
#     skipped with a note (sbox_sabnzbd_arr --if-running).
# No-op without the sabnzbd app.
set -Eeuo pipefail
SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"
sbox_marker_installed sabnzbd || exit 0
sbox_app_nginx_refresh sabnzbd
sbox_sabnzbd_arr --if-running
