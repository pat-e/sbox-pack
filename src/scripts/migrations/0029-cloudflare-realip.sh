#!/usr/bin/env bash
# 0029-cloudflare-realip.sh — installs /etc/nginx/conf.d/sbox-cloudflare.conf
# on existing servers with nginx so requests arriving through Cloudflare proxy
# log and pass the real client IP (CF-Connecting-IP) instead of Cloudflare's
# edge IP. Direct connections are unaffected.
set -Eeuo pipefail
SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"

sbox_marker_installed nginx || exit 0
sbox_install_file "${SBOX_ROOT}/nginx/conf.d/sbox-cloudflare.conf" /etc/nginx/conf.d/sbox-cloudflare.conf 0644
sbox_nginx_reload
