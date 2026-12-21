#!/usr/bin/env bash
# install/webircchat.sh — the webircchat app: web IRC client with XDCC downloads
# (ghcr.io/pat-e/webircchat), beta and optional.
# A Docker app: one service in the master user's ~/docker project
# (docker/compose.d/webircchat.yml), started with profile "webircchat".
#
# What it sets up:
#   - ~/docker/webircchat (config) and ~/irc (downloads and incomplete, /irc in
#     the container, on one mount so finished downloads move atomically)
#   - the container, on 127.0.0.1:9000, alone on its own Docker network
#   - Passive DCC: 50000-50020/tcp (public)
#   - nginx: /irc/ (Authelia; the app has no login of its own)
#
# Usage: webircchat.sh [--dry-run]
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

sbox_require_root "the webircchat app"
home=$(sbox_master_home)
log "webircchat app: webircchat (beta) in ~/docker."
sbox_docker_app_install webircchat \
  "${home}/irc" "${home}/irc/downloads" "${home}/irc/incomplete"
sbox_note "webircchat app done: https://$(sbox_web_host)/irc/ Passive DCC: 50000-50020/tcp (public)."
sbox_note "Finished downloads: ~/irc/downloads (in progress: ~/irc/incomplete); config: ~/docker/webircchat."
