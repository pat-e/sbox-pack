#!/usr/bin/env bash
# update/rtorrent.sh — follow rTorrent's and ruTorrent's newest releases.
#
# Run by `sudo sbox update rtorrent`. Compares the installed tags
# (/var/lib/sbox-pack/rtorrent.versions) with the newest GitHub releases of
# rakshasa/rtorrent and Novik/ruTorrent and updates what is behind:
#   - rTorrent: builds the new version first (checked against GitHub's
#     digests) while the old one keeps running, then swaps the binary
#     (old one kept as rtorrent.prev) and restarts rtorrent@<master>.
#     rTorrent saves its session on stop; the socket stays open throughout.
#     If the new release does not start with ~/.rtorrent.rc, that file is
#     moved to ~/.rtorrent.rc.sbox-old-<date> and a fresh one is written.
#   - ruTorrent: unpacks the new release next to the live tree, adds
#     sbox-pack's config.local.php, swaps it in (old tree kept as .prev).
#     Profiles in /var/lib/rutorrent are not touched.
#
# --check                 only show installed and newest versions
# --rtorrent vX.Y.Z       install this rTorrent release instead of the newest
# --rutorrent vX.Y.Z      install this ruTorrent release instead of the newest
# --rollback              put rtorrent.prev and /srv/rutorrent.prev back
#
# Usage: rtorrent.sh [--check] [--rtorrent TAG] [--rutorrent TAG] [--rollback] [--dry-run]
# Exit codes: 0 ok (with --check: also when updates exist), 1 error, 2 usage.

set -Eeuo pipefail

SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"
# shellcheck source=scripts/lib/rtorrent.sh
source "${SBOX_ROOT}/scripts/lib/rtorrent.sh"

check=0 rollback=0 want_rt="" want_ru=""
while (($#)); do
  case "$1" in
    --check) check=1; shift ;;
    --rollback) rollback=1; shift ;;
    --rtorrent)
      [[ $# -ge 2 ]] || usage_error "--rtorrent needs a tag"
      want_rt=$2
      shift 2
      ;;
    --rutorrent)
      [[ $# -ge 2 ]] || usage_error "--rutorrent needs a tag"
      want_ru=$2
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
for t in "${want_rt}" "${want_ru}"; do
  [[ -z "${t}" ]] || sbox_rt_tag_ok "${t}" || usage_error "a tag looks like v0.16.29, not ${t}"
done

sbox_marker_installed rtorrent || die "the rtorrent app is not installed: sudo sbox install rtorrent"
have_rt=$(sbox_rt_installed_tag RTORRENT)
have_ru=$(sbox_rt_installed_tag RUTORRENT)

if ((rollback)); then
  sbox_require_root "sbox update rtorrent --rollback"
  user=$(master_user)
  [[ -x "${SBOX_RT_BIN}.prev" || -d "${SBOX_RU_DIR}.prev" ]] || die "nothing to roll back to (no ${SBOX_RT_BIN}.prev, no ${SBOX_RU_DIR}.prev)."
  if [[ -x "${SBOX_RT_BIN}.prev" ]]; then
    prev=$(sbox_rt_installed_tag RTORRENT_PREV)
    sbox_run mv -f -- "${SBOX_RT_BIN}.prev" "${SBOX_RT_BIN}"
    [[ -z "${prev}" ]] || sbox_rt_record_tag RTORRENT "${prev}"
    sbox_systemctl restart "rtorrent@${user}.service"
    log "rTorrent is back at ${prev:-the previous build}."
  fi
  if [[ -d "${SBOX_RU_DIR}.prev" ]]; then
    prev=$(sbox_rt_installed_tag RUTORRENT_PREV)
    sbox_run rm -rf -- "${SBOX_RU_DIR}.new"
    sbox_run mv -- "${SBOX_RU_DIR}" "${SBOX_RU_DIR}.new"
    sbox_run mv -- "${SBOX_RU_DIR}.prev" "${SBOX_RU_DIR}"
    sbox_run rm -rf -- "${SBOX_RU_DIR}.new"
    [[ -z "${prev}" ]] || sbox_rt_record_tag RUTORRENT "${prev}"
    log "ruTorrent is back at ${prev:-the previous tree}."
  fi
  exit 0
fi

new_rt=${want_rt:-$(sbox_rt_latest_tag rakshasa/rtorrent)}
new_ru=${want_ru:-$(sbox_rt_latest_tag Novik/ruTorrent)}
printf '%-10s installed %-10s %s %s\n' rTorrent "${have_rt:-none}" "$([[ -n "${want_rt}" ]] && printf 'requested' || printf 'newest')" "${new_rt}"
printf '%-10s installed %-10s %s %s\n' ruTorrent "${have_ru:-none}" "$([[ -n "${want_ru}" ]] && printf 'requested' || printf 'newest')" "${new_ru}"
if ((check)); then
  exit 0
fi

sbox_require_root "sbox update rtorrent"
user=$(master_user)
changed=0
if [[ "${have_rt}" != "${new_rt}" ]]; then
  sbox_rt_install "${new_rt}"
  if sbox_systemd_running; then
    sbox_rt_ensure_running "${user}" "$(sbox_master_home)"
  fi
  changed=1
else
  log "rTorrent ${have_rt} is current."
fi
if [[ "${have_ru}" != "${new_ru}" ]]; then
  local_conf=$(mktemp)
  sbox_ru_render_local_conf "${local_conf}"
  sbox_ru_install "${new_ru}" "${local_conf}"
  rm -f -- "${local_conf}"
  changed=1
else
  log "ruTorrent ${have_ru} is current."
fi
((changed)) && log "Updated. Back to the previous versions: sudo sbox update rtorrent --rollback"
exit 0
