#!/usr/bin/env bash
# 0032-filebrowser-to-copyparty.sh — replaces FileBrowser Quantum with
# copyparty (copyparty/min:latest) on servers that had the filebrowser app
# installed:
#   - stops and removes the filebrowser container, drops its Compose profile,
#     and removes its nginx files and unused Docker image(s)
#   - moves ~/docker/filebrowser to ~/backup/docker/filebrowser-quantum/
#     (0700, owned by the master user)
#   - installs copyparty (~/docker/copyparty/cfg/copyparty.conf, nginx
#     locations /copyparty, /copyparty/.cpr/, /copyparty/shares/), marks
#     copyparty installed, removes the filebrowser marker, and updates the
#     fail2ban filter and dashboard links
#   - sets copyparty's login to the master user and password (when interactive
#     or SBOX_MASTER_PASSWORD_FILE is set; otherwise instructs `sudo sbox
#     logins copyparty`).
# No-op on servers without the filebrowser app.
set -Eeuo pipefail
SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"

sbox_marker_installed filebrowser || exit 0
if sbox_dry_run; then
  log "Would replace FileBrowser with copyparty (old settings to ~/backup/docker/filebrowser-quantum/)."
  exit 0
fi

log "Replacing FileBrowser with copyparty (copyparty/min:latest)."
dir=$(sbox_docker_dir)
home=$(sbox_master_home)
user=$(master_user)
group=$(id -gn "${user}")

if [[ -f "${dir}/docker-compose.yml" ]] && command -v docker >/dev/null 2>&1; then
  sbox_compose stop filebrowser || true
  sbox_compose rm -f filebrowser || true
fi
if command -v docker >/dev/null 2>&1 && docker ps -a --format '{{.Names}}' | grep -Fxq filebrowser; then
  docker rm -f filebrowser >/dev/null 2>&1 || true
fi
sbox_compose_profiles_remove filebrowser

rm -f -- \
  /etc/nginx/apps/filebrowser.conf \
  /etc/nginx/apps/filebrowser-share.conf \
  /etc/nginx/apps/filebrowser-static.conf \
  /etc/nginx/apps/filebrowser-api.conf \
  /etc/nginx/conf.d/sbox-filebrowser.conf

fb="${dir}/filebrowser"
if [[ -d "${fb}" && ! -L "${fb}" ]]; then
  backup_root="${home}/backup/docker"
  dest="${backup_root}/filebrowser-quantum"
  [[ ! -e "${dest}" ]] || dest="${dest}.$(date +%Y%m%d%H%M%S)"
  install -d -m 0700 -o "${user}" -g "${group}" "${home}/backup" "${backup_root}"
  mv -- "${fb}" "${dest}"
  chmod 0700 -- "${dest}"
  log "Moved old FileBrowser data to ${dest}."
fi

if command -v docker >/dev/null 2>&1; then
  for repo in gtstef/filebrowser filebrowser/filebrowser; do
    if docker image ls -q "${repo}" | grep -q .; then
      mapfile -t refs < <(docker image ls --format '{{.Repository}}:{{.Tag}}' "${repo}" | grep -v ':<none>$' || true)
      ((${#refs[@]} == 0)) || docker image rm "${refs[@]}" >/dev/null 2>&1 || true
      mapfile -t ids < <(docker image ls -q "${repo}" | sort -u)
      ((${#ids[@]} == 0)) || docker image rm "${ids[@]}" >/dev/null 2>&1 || true
      if ! docker image ls -q "${repo}" | grep -q .; then
        log "Removed unused Docker image ${repo}."
      fi
    fi
  done
fi

sbox_marker_remove filebrowser
sbox_copyparty_seed
sbox_docker_app_install copyparty
sbox_marker_write copyparty

if sbox_marker_installed fail2ban; then
  sbox_install_file "${SBOX_ROOT}/fail2ban/filter.d/nginx-sbox-applogin.conf" /etc/fail2ban/filter.d/nginx-sbox-applogin.conf 0644
fi
if sbox_marker_installed dashboard; then
  sbox_dash_refresh
fi

if [[ -t 0 || "${SBOX_PASSWORD_STDIN:-0}" == 1 ]] || { sbox_noninteractive && [[ -n "${SBOX_MASTER_PASSWORD_FILE:-}" ]]; }; then
  if (sbox_app_login copyparty fresh); then
    sbox_note "FileBrowser has been replaced by copyparty: https://$(sbox_web_host)/copyparty/ (master user and password: nginx web login, then copyparty's own). Old FileBrowser shares do not carry over; create new shares from copyparty's UI."
    exit 0
  fi
fi
sbox_note "FileBrowser has been replaced by copyparty, but its login is not set yet: run 'sudo sbox logins copyparty' (asks for the master password). Old FileBrowser shares do not carry over."
