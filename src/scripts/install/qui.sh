#!/usr/bin/env bash
# install/qui.sh — the qui app: qui (ghcr.io/autobrr/qui), a web UI for qBittorrent.
# A Docker app: one service in the master user's ~/docker project
# (docker/compose.d/qui.yml), started with profile "qui".
#
# What it sets up:
#   - ~/docker/qui (config, database; oidc.env and ca-bundle.pem for the OpenID
#     Connect sign-in)
#   - the container, on 127.0.0.1:10334, with ~/torrents/qbittorrent at the same path
#   - sign-in through Authelia (OpenID Connect, the "OpenID Connect" button): no
#     second password and no prompt for the master password; qui needs no local
#     account for it
#   - nginx: /qui/ behind the web login (Authelia) and the /qui -> /qui/ redirect
#
# Usage: qui.sh [--dry-run]
# Exit codes: 0 ok, 1 error, 2 usage.

set -Eeuo pipefail

SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"

case "${1:-}" in
  "") ;;
  --dry-run) export SBOX_DRY_RUN=1 ;;
  -h | --help)
    sed -n '2,/^# Exit codes/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
    exit 0
    ;;
  *) usage_error "unknown argument: $1" ;;
esac

sbox_require_root "the qui app"
home=$(sbox_master_home)
log "qui app: qui in ~/docker."
sbox_docker_app_install qui \
  "${home}/torrents" \
  "${home}/torrents/qbittorrent"
sbox_app_login qui fresh
sbox_note "qui app done: https://$(sbox_web_host)/qui/ (sign in with \"OpenID Connect\": your Authelia login, no second password)"
if ! sbox_letsencrypt_installed; then
  warn "qui's sign-in goes through Authelia and currently trusts this server's temporary self-signed certificate. Run: sudo sbox install letsencrypt (needs a public host name); it switches qui to the real certificate by itself."
fi
if sbox_marker_installed qbittorrent; then
  sbox_note "In qui, add qBittorrent as http://qbittorrent:10767 with qBittorrent's API key (Authentication: API key): ~/step_by_step_guide.txt says how to make it and print it."
else
  sbox_note "In qui, add your local or remote qBittorrent instance(s) under Settings > Instances."
fi
