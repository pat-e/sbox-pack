#!/usr/bin/env bash
# 0010-www-root.sh — the site's `location /` now serves your own web page
# from /srv/www (docs/website.md) instead of always answering 404. Renders
# the new /etc/nginx/sites-available/sbox.conf (a hand edit goes to
# ~/backup first), creates the empty /srv/www (master:www-data, 2750) and
# reloads nginx after nginx -t. While /srv/www is empty nothing changes for
# visitors: every path no app claims is still a 404. No-op without nginx.
set -Eeuo pipefail
SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"
sbox_marker_installed nginx || exit 0
sbox_nginx_render_site "$(sbox_web_host)"
sbox_nginx_reload
log "Your own web page can now go into ${SBOX_WWW} (empty: https://$(sbox_web_host)/ stays a 404). See docs/website.md."
