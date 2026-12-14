#!/usr/bin/env bash
# 0038-sabnzbd-nginx-52.sh — /etc/nginx/apps/sabnzbd.conf for the SABnzbd
# version the container runs (sbox_sabnzbd_nginx_sync in common.sh).
# SABnzbd 5.2.0 moved to Starlette + uvicorn's proxy-headers middleware: its
# trailing-slash redirects and some links point to https://127.0.0.1:65080/
# (it trusts nginx's X-Forwarded-Proto from the Docker network's gateway),
# and it answers 403 to an RFC 7239 Forwarded header. A server already on
# 5.2.0 or newer gets nginx/templates/sabnzbd-5.2.conf now (nginx is
# reloaded; a hand edit goes to ~/backup first). A server still on an older
# SABnzbd, or one whose version cannot be told, keeps its sabnzbd.conf. A
# server that gets 5.2.0 later in this same `sbox update` (migrations run
# before the containers are updated) is switched by update-docker.sh right
# after SABnzbd's new container starts (sbox_docker_update_apps).
# No-op without the sabnzbd app.
set -Eeuo pipefail
SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"
sbox_marker_installed sabnzbd || exit 0
# Keep the current sabnzbd.conf untouched on SABnzbd < 5.2.0 or when the
# version cannot be told (even if hand-edited).
ver=$(sbox_sabnzbd_version) || exit 0
sbox_version_ge "${ver}" 5.2.0 || exit 0
sbox_sabnzbd_nginx_sync
