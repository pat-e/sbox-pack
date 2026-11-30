#!/usr/bin/env bash
# install/rclone.sh — rclone, from its creators' newest GitHub release.
#
# Debian 13's rclone is 1.60.1 (2022). This installs the official .deb of the
# newest release of github.com/rclone/rclone instead (checked against the
# SHA-256 GitHub lists for it), and fuse3 for `rclone mount`. Pin a version
# with SBOX_RCLONE_TAG=vX.Y.Z. Later: sudo sbox update rclone.
#
# /etc/fuse.conf (rclone/fuse.conf, Debian's file with user_allow_other on):
# a mount the master user makes with --allow-other is then visible to other
# users, such as the Docker containers. No mount is set up.
#
# Nothing is configured: remotes live in the user's own
# ~/.config/rclone/rclone.conf (rclone config, as that user).
#
# Usage: rclone.sh [--dry-run]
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

sbox_require_root "the rclone app"
pkg_install fuse3 curl python3
sbox_install_file "${SBOX_ROOT}/rclone/fuse.conf" /etc/fuse.conf 0644
tag=${SBOX_RCLONE_TAG:-$(sbox_github_latest_tag rclone/rclone)}
sbox_github_tag_ok "${tag}" || die "SBOX_RCLONE_TAG must look like vX.Y.Z"
if [[ "$(sbox_rclone_installed)" == "${tag}" ]]; then
  log "rclone ${tag} is already installed."
else
  sbox_rclone_install_tag "${tag}"
fi
sbox_note "rclone app done. Set up a remote as $(master_user): rclone config. Newer releases: sudo sbox update rclone"
