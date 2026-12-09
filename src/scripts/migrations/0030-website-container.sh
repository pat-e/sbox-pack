#!/usr/bin/env bash
# 0030-website-container.sh — replaces host nginx's /srv/www block in
# sbox.conf with `return 404;` (website hosting now lives in the optional
# isolated `website` Docker app, serving ~/website). Removes /srv/www only if
# it is empty; any existing user files are kept untouched with a notice.
set -Eeuo pipefail
SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"

sbox_marker_installed nginx || exit 0
sbox_nginx_render_site "$(sbox_web_host)"
sbox_nginx_reload

if [[ -d /srv/www && ! -L /srv/www ]]; then
  if rmdir /srv/www 2>/dev/null; then
    log "Removed empty /srv/www (website hosting is now the optional Docker app: sudo sbox install website)."
  else
    sbox_note "/srv/www is no longer served by host nginx and was kept untouched because it is not empty. To host pages in an isolated container: sudo sbox install website, then move your files into ~/website."
  fi
fi
