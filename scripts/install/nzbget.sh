#!/usr/bin/env bash
# install/nzbget.sh — the nzbget app: NZBGet (lscr.io/linuxserver/nzbget).
# A Docker app: one service in the master user's ~/docker project
# (docker/compose.d/nzbget.yml), started with profile "nzbget". It can run
# next to SABnzbd.
#
# What it sets up:
#   - ~/docker/nzbget; ~/usenet/nzbget/{incomplete,complete,import}
#   - the container, on 127.0.0.1:6789, with the master's home at the same path
#   - nginx: /nzbget/ (web login), /nzbget redirects there
#   - ready for Sonarr and Prowlarr (sbox_nzbget_setup): no login of its own
#     (single sign-on), its folders under ~/usenet/nzbget (the image's
#     defaults point to /downloads, which is not mounted) and the categories
#     sonarr and prowlarr. Folders you chose yourself stay
#   - on a new config only: WriteBuffer, ArticleCache and ParBuffer (sized for
#     the server's RAM), DirectUnpack, ContinuePartial=no and
#     AppendCategoryDir=no (applogin.py), and the extensions Completion and
#     ExtendedUnpacker, downloaded by NZBGet and enabled
#
# Usage: nzbget.sh [--dry-run]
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

sbox_require_root "the nzbget app"
log "nzbget app: NZBGet in ~/docker."
# Before the first start: Docker would create a missing one as root.
sbox_usenet_dirs nzbget
# A new NZBGet (no config yet, e.g. after `sbox remove nzbget --purge`) gets
# sbox-pack's buffer and unpack settings and its extensions once, right after
# its first start (sbox_app_login). A reinstall over an existing config keeps
# the user's.
new=0
[[ -e "$(sbox_docker_dir)/nzbget/nzbget.conf" ]] || new=1
sbox_docker_app_install nzbget
SBOX_NZBGET_NEW=${new} sbox_app_login nzbget
sbox_note "nzbget app done: https://$(sbox_web_host)/nzbget/"
sbox_note "NZBGet: add your Usenet server in Settings > News-Servers. The folders are set: ~/usenet/nzbget/incomplete (temporary), ~/usenet/nzbget/complete, and ~/usenet/nzbget/import, which NZBGet watches for .nzb files and for .zip and other archives with .nzb files in them."
