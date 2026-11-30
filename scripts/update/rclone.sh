#!/usr/bin/env bash
# update/rclone.sh — follow rclone's newest release.
#
# Run by `sudo sbox update rclone`. Compares the installed rclone with the
# newest release of github.com/rclone/rclone and installs that one when it
# is newer (the official .deb, checked against GitHub's digest).
#
# --check            only show installed and newest version
# --version vX.Y.Z   install this release instead of the newest (also older)
#
# Usage: rclone.sh [--check] [--version TAG] [--dry-run]
# Exit codes: 0 ok (with --check: also when an update exists), 1 error, 2 usage.

set -Eeuo pipefail

SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"

check=0 want=""
while (($#)); do
  case "$1" in
    --check) check=1; shift ;;
    --version)
      [[ $# -ge 2 ]] || usage_error "--version needs a tag"
      want=$2
      shift 2
      ;;
    --dry-run) export SBOX_DRY_RUN=1; shift ;;
    -h | --help)
      sed -n '2,/^# Exit codes/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *) usage_error "unknown argument: $1" ;;
  esac
done
[[ -z "${want}" ]] || sbox_github_tag_ok "${want}" || usage_error "a tag looks like v1.76.0, not ${want}"

have=$(sbox_rclone_installed)
new=${want:-$(sbox_github_latest_tag rclone/rclone)}
printf '%-8s installed %-10s %s %s\n' rclone "${have:-none}" "$([[ -n "${want}" ]] && printf requested || printf newest)" "${new}"
((check)) && exit 0
sbox_require_root "sbox update rclone"
if [[ "${have}" == "${new}" ]]; then
  log "rclone ${have} is current."
  exit 0
fi
# A requested older release is a downgrade; apt-get needs to be told.
if [[ -n "${want}" ]]; then
  export SBOX_APT_ALLOW_DOWNGRADE=1
fi
sbox_rclone_install_tag "${new}"
