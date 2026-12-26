#!/usr/bin/env bash
# 0047-sabnzbd-usenet-folders.sh — SABnzbd's folders move from ~/Downloads to
# ~/usenet/sabnzbd/{incomplete,complete,import}, as a fresh sabnzbd install
# sets them.
#
# Only SABnzbd's settings change, through its API (sbox_sabnzbd_arr
# --if-running), and only folders still at sbox-pack's earlier ~/Downloads
# paths or at the image's defaults; a folder the user chose stays, and the
# temporary one stays while downloads are queued. A stopped SABnzbd is skipped
# with a note. ~/Downloads itself and everything in it is left alone: notes
# say what may need the user's hand.
#
# No-op without the sabnzbd app.

set -Eeuo pipefail

SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"

sbox_marker_installed sabnzbd || exit 0

home=$(sbox_master_home)
sbox_sabnzbd_arr --if-running

old="${home}/Downloads"
if [[ -d "${old}/complete" ]] && [[ -n "$(find "${old}/complete" -mindepth 1 -maxdepth 1 -print -quit)" ]]; then
  sbox_note "SABnzbd downloads that finished before are still in ~/Downloads/complete, untouched. If you need them: move them to ~/usenet/sabnzbd/complete, or import them with Sonarr > Wanted > Manual Import."
fi
st_conf="$(sbox_docker_dir)/syncthing/config.xml"
st_matched=0
if [[ -f "${st_conf}" ]]; then
  st_out=$(_sbox_applogin syncthing-folders "${st_conf}" "${old}" 2>/dev/null) || st_out=""
  while IFS=$'\t' read -r st_label st_path; do
    [[ -n "${st_path}" ]] || continue
    st_matched=1
    if [[ "${st_path}" == "${old}/import" || "${st_path}" == "${old}/import/"* ]]; then
      sbox_note "Syncthing folder \"${st_label}\" still points to ${st_path}. Update it in Syncthing if you want it to target ${home}/usenet/sabnzbd/import (or ${home}/usenet/nzbget/import)."
    else
      sbox_note "Syncthing folder \"${st_label}\" still points to ${st_path} (inside the old ~/Downloads folder). Update it in Syncthing if it belongs to SABnzbd (${home}/usenet/sabnzbd)."
    fi
  done <<<"${st_out}"
fi
if ((!st_matched)) && [[ -d "${old}/import" ]]; then
  sbox_note "If you sync or drop files into ~/Downloads/import (for example with Syncthing), update that path to ~/usenet/sabnzbd/import."
fi

sbox_rollback_add "Undo 0047-sabnzbd-usenet-folders.sh (SABnzbd's folders in ~/Downloads again)" <<EOT
sudo sbox rollback leaves SABnzbd's folder settings as they are, and it works
with them. To use ~/Downloads again: in SABnzbd, with an empty queue,
Config > Folders:
  Temporary Download Folder:  ${old}/incomplete
  Completed Download Folder:  ${old}/complete
  Watched Folder:             ${old}/import
Save Changes. Downloads finished since the update stay in
${home}/usenet/sabnzbd/complete.
EOT
