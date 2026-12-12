#!/usr/bin/env bash
# 0010-www-root.sh — historical migration (superseded by 0030-website-container.sh,
# which replaced host /srv/www with the optional isolated `website` Docker app).
set -Eeuo pipefail
SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"
sbox_marker_installed nginx || exit 0
sbox_nginx_render_site "$(sbox_web_host)"
sbox_nginx_reload
