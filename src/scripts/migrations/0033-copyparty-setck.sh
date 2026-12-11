#!/usr/bin/env bash
# 0033-copyparty-setck.sh — refreshes copyparty's nginx config so fresh
# browsers opening a public share link can call `GET /copyparty/?setck=...`
# (UI preference cookie) without triggering an nginx basic-auth prompt.
set -Eeuo pipefail
SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"

sbox_marker_installed copyparty || exit 0
sbox_marker_installed nginx || exit 0
sbox_app_nginx_refresh copyparty
