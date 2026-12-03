#!/usr/bin/env bash
# install/sabnzbd.sh — the sabnzbd app: SABnzbd (lscr.io/linuxserver/sabnzbd).
# A Docker app: one service in the master user's ~/docker project
# (docker/compose.d/sabnzbd.yml), started with profile "sabnzbd".
#
# What it sets up:
#   - ~/docker/sabnzbd, seeded with sabnzbd.ini (url_base /sabnzbd) before the
#     first start; ~/Downloads/{incomplete,complete,import}
#   - the container, on 127.0.0.1:65080, with the master's home at the same path
#   - nginx: /sabnzbd (basic auth)
#   - ready for Sonarr and Prowlarr (sbox_sabnzbd_arr): its folders under
#     ~/Downloads (the image keeps them under /config, which Sonarr cannot
#     see; the master's home is mounted at the same path), "sabnzbd" on its
#     host_whitelist, so they reach it as sabnzbd:8080, and the categories
#     sonarr and prowlarr
#
# Usage: sabnzbd.sh [--dry-run]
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

sbox_require_root "the sabnzbd app"
home=$(sbox_master_home)
dir=$(sbox_docker_dir)
log "sabnzbd app: SABnzbd in ~/docker."
# The app reads these at its first start; sbox_docker_app_install starts it.
sbox_master_dir "${dir}/sabnzbd"
sbox_master_dir "${home}/Downloads"
sbox_master_dir "${home}/Downloads/incomplete"
sbox_master_dir "${home}/Downloads/complete"
sbox_master_dir "${home}/Downloads/import"
sbox_master_seed "${SBOX_ROOT}/docker/seed/sabnzbd/sabnzbd.ini" "${dir}/sabnzbd/sabnzbd.ini"
sbox_docker_app_install sabnzbd
sbox_sabnzbd_arr
sbox_note "sabnzbd app done: https://$(sbox_web_host)/sabnzbd/"
sbox_note "The wizard asks for your Usenet server; the folders are set: ~/Downloads/incomplete (temporary), ~/Downloads/complete, and ~/Downloads/import, which SABnzbd watches for .nzb files (for example a Syncthing folder)."
