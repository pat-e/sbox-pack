#!/usr/bin/env bash
# 0005-single-sign-on.sh — one login for everything (maintainer's decision,
# 2026-11-30): the installed apps that can trust nginx's web login stop
# asking for a second one. Sonarr and Prowlarr switch to "External" (their
# API keeps its key), FileBrowser to proxy login behind basic auth (share
# links stay open), Syncthing drops its GUI login, qBittorrent lets the
# Docker gateway (nginx's requests) in without a login. qui and Jellyfin keep
# their own logins. Needs no password (sbox_app_sso). Each app is restarted
# once.
set -Eeuo pipefail
SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"
for app in ${SBOX_SSO_APPS}; do
  if sbox_marker_installed "${app}"; then
    sbox_app_sso "${app}" || warn "single sign-on for ${app} failed; sudo sbox logins ${app} tries again."
  fi
done
