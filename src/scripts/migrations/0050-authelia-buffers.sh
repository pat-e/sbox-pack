#!/usr/bin/env bash
# 0050-authelia-buffers.sh — long URLs behind the web login (HTTP 431/500).
#
# nginx asks Authelia about every request (auth_request) and passes the full
# URL and the cookies along in headers. Authelia reads them into a 4096-byte
# buffer by default: a long URL such as qui's stream endpoint
# (/qui/api/stream?streams=...) did not fit, Authelia answered 431 and nginx
# turned that into 500. configuration.yml is rendered again with 16384-byte
# read and write buffers, validated and Authelia restarted.
#
# A no-op without the nginx app.

set -Eeuo pipefail

SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"

sbox_marker_installed nginx || exit 0
[[ -f "${SBOX_AUTHELIA_CONF}" ]] || exit 0

log "Migration 0050: larger header buffers for Authelia."
sbox_authelia_render_config "$(sbox_web_host)"
sbox_systemctl restart authelia.service
if sbox_systemd_running && ! sbox_dry_run; then
  _sbox_wait_url "http://127.0.0.1:9091/authelia/api/health" 30 || warn "Authelia did not answer on its health URL within 30 s (see: journalctl -u authelia)."
fi
sbox_note "Authelia's header buffer was raised to 16 KB, so long app URLs (like qui's stream endpoint) no longer end in HTTP 431/500."
