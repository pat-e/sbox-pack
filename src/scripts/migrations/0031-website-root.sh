#!/usr/bin/env bash
# 0031-website-root.sh — switches existing `website` installs from mounting
# ~/website at /config/www to /www so linuxserver/nginx's init script never
# recreates a root-owned index.html or chowns ~/website on container restart.
# Updates ~/docker/website/nginx/site-confs/default.conf only if it still
# points at /config/www (backing up any custom edits into ~/backup first).
set -Eeuo pipefail
SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"

sbox_marker_installed website || exit 0
dir=$(sbox_docker_dir)
conf="${dir}/website/nginx/site-confs/default.conf"
seed="${SBOX_ROOT}/docker/seed/website/default.conf"
if [[ -f "${conf}" ]] && grep -qE '^[[:space:]]*root[[:space:]]+/config/www;' "${conf}"; then
  user=$(master_user)
  home=$(sbox_master_home)
  # Back up default.conf if it differs from the shipped template outside the
  # root path change (sbox_master_seed files are not in files.sha256).
  if ! cmp -s <(grep -vE '^[[:space:]]*root[[:space:]]+/(config/)?www;$' "${conf}") \
    <(grep -vE '^[[:space:]]*root[[:space:]]+/(config/)?www;$' "${seed}"); then
    day=$(date +%Y-%m-%d)
    bdir="${SBOX_EDITS_DIR:-${home}/backup}"
    dest="${bdir}/${day}${conf}"
    [[ ! -e "${dest}" ]] || dest="${dest}.$(date +%H%M%S)"
    [[ ! -L "${bdir}" ]] || die "refusing ${bdir}: it is a symlink"
    # shellcheck disable=SC2016 # $1/$2 are expanded by inner sh as master user
    runuser -u "${user}" -- sh -c '
      set -eu
      umask 077
      mkdir -p -- "$1" "$(dirname -- "$2")"
      chmod 0700 -- "$1"
      cat >"$2"
    ' sh "${bdir}" "${dest}" <"${conf}"
    log "Saved a copy of your customized ${conf} to ${dest}."
  fi
  # shellcheck disable=SC2016 # $1 is expanded by inner sh as master user
  runuser -u "${user}" -- sh -c '
    set -eu
    umask 077
    cat >"$1.new"
    mv -f -- "$1.new" "$1"
  ' sh "${conf}" <"${seed}"
  log "Updated ${conf} (root /config/www -> /www; ~/website is no longer modified on container restarts)."
fi
# Ensure browsing.conf exists on servers installed with v0.1.39 before it was added.
sbox_master_seed "${SBOX_ROOT}/docker/seed/website/browsing.conf" "${dir}/website/nginx/browsing.conf"
