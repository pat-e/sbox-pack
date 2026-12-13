#!/usr/bin/env bash
# update/syncthing.sh — Syncthing's initial settings, again only on request.
#
# Run by `sudo sbox update` (and `sudo sbox update syncthing`). While
# ~/docker/syncthing/adjusted.txt exists it changes nothing; the image itself
# is updated with the other containers. Without that file it sets the
# initial settings again (new folders under ~/sync, no "no password"
# warning) and writes the file: deleting it is how a user resets them.
#
# Two cases it does not wait for (Syncthing writes config.xml only while it
# runs; waiting for a stopped one only ran into a 2-minute timeout):
#   - ~/docker/syncthing has no config.xml (the folder was deleted): Syncthing
#     is set up fresh, as `sudo sbox install syncthing --reinstall` does (a
#     new device ID; folders and devices have to be added again).
#   - The container is stopped (the user stopped it): nothing is changed and
#     it stays stopped; the next update while it runs sets the settings.
#
# Usage: syncthing.sh [--dry-run]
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

sbox_require_root "the syncthing update hook"
dir="$(sbox_docker_dir)/syncthing"
if [[ ! -f "${dir}/config.xml" ]]; then
  log "${dir} has no config.xml: setting Syncthing up fresh."
  args=()
  sbox_dry_run && args=(--dry-run)
  exec bash "${SBOX_ROOT}/scripts/install/syncthing.sh" "${args[@]}"
fi
if [[ "$(docker inspect -f '{{.State.Running}}' syncthing 2>/dev/null)" != true ]]; then
  if [[ -e "${dir}/adjusted.txt" ]]; then
    log "Syncthing is stopped; left as it is."
  else
    sbox_note "Syncthing is stopped, so its initial settings were not set again (and it stays stopped). Start it, then run: sudo sbox update syncthing"
  fi
  exit 0
fi
sbox_syncthing_initial
