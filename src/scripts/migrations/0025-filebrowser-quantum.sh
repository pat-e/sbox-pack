#!/usr/bin/env bash
# 0025-filebrowser-quantum.sh — the filebrowser app switches from the
# original FileBrowser (filebrowser/filebrowser, archived on 2026-09-01: no
# more releases or security fixes) to FileBrowser Quantum
# (gtstef/filebrowser:stable), its maintained fork. Quantum has another
# config file and database, so the switch starts it fresh:
#   - the old container and its image (filebrowser/filebrowser) go; its
#     config and database move to ~/backup/docker/filebrowser-original/
#     (the master's, 0700)
#   - Quantum gets ~/docker/filebrowser/data/config.yaml (as a new install)
#     and starts
#   - nginx: /filebrowser behind the web login, only the share links public
#     under /filebrowser/public/ (docs/apps/filebrowser.md)
#   - its login: the master user and password. In a terminal sbox update
#     asks for the master password here; otherwise `sudo sbox logins
#     filebrowser` sets it later (until then nobody can log in).
# Share links made in the old FileBrowser do not carry over (their URLs
# change too); make them again. Quantum could import them, but they come
# out broken (no source) and would need a hand-made fix in its database.
# No-op without the filebrowser app or when Quantum is already there.
set -Eeuo pipefail
SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"
sbox_marker_installed filebrowser || exit 0
dir=$(sbox_docker_dir)
fb="${dir}/filebrowser"
[[ -f "${fb}/data/config.yaml" ]] && exit 0
if sbox_dry_run; then
  log "Would replace FileBrowser with FileBrowser Quantum (old settings to ~/backup/docker/filebrowser-original/)."
  exit 0
fi

log "FileBrowser: the original is archived (no security fixes since 2026-09-01); switching to FileBrowser Quantum."
if [[ -f "${dir}/docker-compose.yml" ]]; then
  sbox_compose stop filebrowser || true
  sbox_compose rm -f filebrowser || true
fi
home=$(sbox_master_home)
user=$(master_user)
group=$(id -gn "${user}")
old="${home}/backup/docker/filebrowser-original"
moved=0
for sub in config database; do
  [[ -d "${fb}/${sub}" && ! -L "${fb}/${sub}" ]] || continue
  install -d -m 0700 -o "${user}" -g "${group}" "${home}/backup" "${home}/backup/docker" "${old}"
  if [[ -e "${old}/${sub}" ]]; then
    die "${old}/${sub} exists already; move it away and run sudo sbox update again."
  fi
  mv -- "${fb}/${sub}" "${old}/${sub}"
  moved=1
done
((moved)) && log "The old FileBrowser's settings and users are in ${old}."

sbox_filebrowser_seed
# Also installs the nginx files (sbox_app_nginx_refresh).
sbox_docker_app_install filebrowser
# The old image, by its tags (the last one deletes it), then any untagged
# copy. Docker refuses while a container still uses one; that is reported.
if docker image ls -q filebrowser/filebrowser | grep -q .; then
  mapfile -t refs < <(docker image ls --format '{{.Repository}}:{{.Tag}}' filebrowser/filebrowser | grep -v ':<none>$' || true)
  ((${#refs[@]} == 0)) || docker image rm "${refs[@]}" >/dev/null 2>&1 || true
  mapfile -t ids < <(docker image ls -q filebrowser/filebrowser | sort -u)
  ((${#ids[@]} == 0)) || docker image rm "${ids[@]}" >/dev/null 2>&1 || true
  if docker image ls -q filebrowser/filebrowser | grep -q .; then
    sbox_note "The old FileBrowser image is still there (does a container use it?): docker image ls filebrowser/filebrowser"
  else
    log "Removed the old FileBrowser image (filebrowser/filebrowser)."
  fi
fi
if [[ -t 0 || "${SBOX_PASSWORD_STDIN:-0}" == 1 ]] || { sbox_noninteractive && [[ -n "${SBOX_MASTER_PASSWORD_FILE:-}" ]]; }; then
  if (sbox_app_login filebrowser fresh); then
    sbox_note "FileBrowser is now FileBrowser Quantum: https://$(sbox_web_host)/filebrowser/ with the master user and password (the web login, then FileBrowser's own). Share links from the old FileBrowser are gone; make them again."
    exit 0
  fi
fi
sbox_note "FileBrowser is now FileBrowser Quantum, but its login is not set yet: sudo sbox logins filebrowser (asks for the master password). Share links from the old FileBrowser are gone; make them again."
