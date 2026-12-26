#!/usr/bin/env bash
# 0018-sabnzbd-folders.sh — SABnzbd's folders where Sonarr can see them:
# ~/usenet/sabnzbd/{incomplete,complete} and the watched folder
# ~/usenet/sabnzbd/import, as a fresh sabnzbd install sets them (up to
# migration 0047 they were under ~/Downloads). Before,
# SABnzbd kept the image's defaults under /config (~/docker/sabnzbd), which
# only its own container mounts, so Sonarr could not import from it. Only a
# folder still at the image's default changes; the temporary one not while
# downloads are queued. A stopped SABnzbd is skipped with a note
# (sbox_sabnzbd_arr --if-running). No-op without the sabnzbd app.
set -Eeuo pipefail
SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"
sbox_marker_installed sabnzbd || exit 0
sbox_sabnzbd_arr --if-running
# Downloads that finished before stay where SABnzbd put them.
old="$(sbox_docker_dir)/sabnzbd/Downloads/complete"
if [[ -d "${old}" ]] && [[ -n "$(find "${old}" -mindepth 1 -maxdepth 1 -print -quit)" ]]; then
  sbox_note "SABnzbd downloads that finished before are still in ${old}. To import them: move them to $(sbox_master_home)/usenet/sabnzbd/complete, then Sonarr > Wanted > Manual Import."
fi
