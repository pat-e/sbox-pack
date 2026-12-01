#!/usr/bin/env bash
# update/syncthing.sh — Syncthing's initial settings, again only on request.
#
# Run by `sudo sbox update` (and `sudo sbox update syncthing`). While
# ~/docker/syncthing/adjusted.txt exists it changes nothing; the image itself
# is updated with the other containers. Without that file it sets the
# initial settings again (new folders under ~/sync, no "no password"
# warning) and writes the file: deleting it is how a user resets them.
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
sbox_syncthing_initial
