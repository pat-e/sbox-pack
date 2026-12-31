# shellcheck shell=bash
# lib/docker.sh — Docker and Compose: the one Compose project in the master user's ~/docker
# (profiles, app install/remove, SABnzbd's version-gated nginx), app logins and
# single sign-on, IPv6 / TCP BBR / network buffers / Docker networks, and the
# image-digest check, pre-update backup and update runner.
#
# Loaded by scripts/lib/common.sh (at its end), never sourced on its own: it
# defines functions and defaults only and uses the core helpers (log, die,
# sbox_run, sbox_install_file, ...) from common.sh.

# ---------------------------------------------------------------------------
# Compose profiles. The docker app's install script is what creates ~/docker.
# These helpers only edit COMPOSE_PROFILES, and only when that file is there
# or when a test points SBOX_COMPOSE_ENV at a scratch file.
# ---------------------------------------------------------------------------

# docker.service waits for an IPv4 DNS server before it starts (the drop-in
# docker/docker.service.d-sbox.conf runs scripts/sbox-wait-dns). Installed by
# the docker app and by migration 0001; effective at the next Docker start.
SBOX_DOCKER_DROPIN="${SBOX_DOCKER_DROPIN:-/etc/systemd/system/docker.service.d/10-sbox-wait-dns.conf}"

sbox_docker_wait_dns_install() {
  local before=""
  [[ -f "${SBOX_DOCKER_DROPIN}" ]] && before=$(sha256sum "${SBOX_DOCKER_DROPIN}")
  sbox_run install -d -m 0755 "$(dirname "${SBOX_DOCKER_DROPIN}")"
  sbox_install_file "$(sbox_root)/docker/docker.service.d-sbox.conf" "${SBOX_DOCKER_DROPIN}" 0644
  if [[ "$(sha256sum "${SBOX_DOCKER_DROPIN}" 2>/dev/null)" != "${before}" ]] && sbox_systemd_running && ! sbox_dry_run; then
    systemctl daemon-reload
  fi
}

# Container hostname (SBOX_HOSTNAME in ~/docker/.env): uses the server's
# short name (first label of SBOX_HOSTNAME, else hostname -s) so Syncthing
# displays a clean device name and the full FQDN still resolves to the host
# rather than the container itself. (/etc/sbox-pack/sbox.conf keeps the FQDN.)
sbox_container_hostname() {
  local name
  name=$(sbox_conf_get SBOX_HOSTNAME 2>/dev/null || true)
  [[ "${name}" =~ ^[0-9.]+$ ]] && name="" # an IPv4 address has no short name
  name=${name%%.*}
  if ! [[ "${name}" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$ ]]; then
    name=$(hostname -s 2>/dev/null || hostname)
    name=${name%%.*}
  fi
  printf '%s\n' "${name}"
}

# ~/docker/.env files from before a key existed get it (the compose file
# would otherwise refuse to render). Run by sbox-compose install.
sbox_compose_env_ensure() {
  local file
  file=$(sbox_compose_env_file)
  [[ -f "${file}" ]] || return 0
  if ! grep -q '^SBOX_HOSTNAME=' "${file}"; then
    sbox_conf_set SBOX_HOSTNAME "$(sbox_container_hostname)" "${file}"
    log "Added SBOX_HOSTNAME to ${file}."
  fi
}

sbox_compose_env_file() {
  if [[ -n "${SBOX_COMPOSE_ENV:-}" ]]; then
    printf '%s\n' "${SBOX_COMPOSE_ENV}"
    return 0
  fi
  printf '%s/.env\n' "$(sbox_docker_dir)"
}

sbox_compose_profiles_get() {
  local file current
  file=$(sbox_compose_env_file)
  current=""
  if [[ -f "${file}" ]]; then
    current=$(sbox_conf_get COMPOSE_PROFILES "${file}" || true)
  fi
  printf '%s' "${current}"
}

sbox_compose_profiles_add() {
  _sbox_compose_config_cache_clear
  local app=$1
  [[ "${app}" =~ ^[a-z][a-z0-9-]*$ ]] || die "bad compose profile ${app}"
  local file current
  file=$(sbox_compose_env_file)
  current=$(sbox_compose_profiles_get)
  local -a parts=() next=()
  local part found=0
  IFS=',' read -r -a parts <<<"${current// /}"
  for part in "${parts[@]}"; do
    _sbox_trim_var part
    [[ -n "${part}" ]] || continue
    next+=("${part}")
    [[ "${part}" == "${app}" ]] && found=1
  done
  if ((found)); then
    log "COMPOSE_PROFILES already contains ${app}."
    return 0
  fi
  next+=("${app}")
  local joined
  joined=$(
    IFS=,
    printf '%s' "${next[*]}"
  )
  if [[ ! -f "${file}" ]] && [[ -z "${SBOX_COMPOSE_ENV:-}" ]]; then
    die "Compose env file does not exist yet: ${file}. Install the docker app first."
  fi
  sbox_conf_set COMPOSE_PROFILES "${joined}" "${file}"
  log "Added ${app} to COMPOSE_PROFILES."
}

sbox_compose_profiles_remove() {
  _sbox_compose_config_cache_clear
  local app=$1
  [[ "${app}" =~ ^[a-z][a-z0-9-]*$ ]] || die "bad compose profile ${app}"
  local file current
  file=$(sbox_compose_env_file)
  [[ -f "${file}" ]] || return 0
  current=$(sbox_compose_profiles_get)
  local -a parts=() next=()
  local part
  IFS=',' read -r -a parts <<<"${current// /}"
  for part in "${parts[@]}"; do
    _sbox_trim_var part
    [[ -n "${part}" ]] || continue
    [[ "${part}" == "${app}" ]] && continue
    next+=("${part}")
  done
  local joined=""
  if ((${#next[@]})); then
    joined=$(
      IFS=,
      printf '%s' "${next[*]}"
    )
  fi
  sbox_conf_set COMPOSE_PROFILES "${joined}" "${file}"
  log "Removed ${app} from COMPOSE_PROFILES."
}

# ---------------------------------------------------------------------------
# Docker apps. One Compose project in the master user's ~/docker, rendered by
# scripts/sbox-compose from docker/compose.d/<app>.yml. Compose runs as the
# master user, who is in group docker (the docker app put them there).
# runuser looks the groups up again, so this works before that user has
# logged in anew.
# ---------------------------------------------------------------------------

sbox_master_home() {
  local user home
  user=$(master_user)
  home=$(getent passwd "${user}" | awk -F: '{ print $6 }')
  [[ -n "${home}" ]] || die "cannot find the home directory of ${user}"
  printf '%s\n' "${home}"
}

# ~/docker of the master user. Tests point SBOX_DOCKER_DIR at a scratch dir.
sbox_docker_dir() {
  if [[ -n "${SBOX_DOCKER_DIR:-}" ]]; then
    printf '%s\n' "${SBOX_DOCKER_DIR}"
    return 0
  fi
  printf '%s/docker\n' "$(sbox_master_home)"
}

# A directory owned by the master user and their primary group. Root creates
# it inside that user's home, so a symlink there is refused, not followed.
# An existing directory keeps its mode and owner.
sbox_master_dir() {
  local dir=$1 mode=${2:-0750} user group
  user=$(master_user)
  group=$(id -gn "${user}")
  [[ ! -L "${dir}" ]] || die "refusing ${dir}: it is a symlink"
  if [[ -d "${dir}" ]]; then
    log "Exists: ${dir}"
    return 0
  fi
  [[ ! -e "${dir}" ]] || die "${dir} exists and is not a directory"
  sbox_run install -d -m "${mode}" -o "${user}" -g "${group}" "${dir}"
}

# Read-only docker compose query (runs even under --dry-run, without logging).
sbox_compose_query() {
  local user dir
  user=$(master_user)
  dir=$(sbox_docker_dir)
  [[ -d "${dir}" ]] || return 1
  (cd "${dir}" && runuser -u "${user}" -- docker compose "$@")
}

# docker compose in ~/docker, as the master user. Running it from that
# directory (not with -f) makes Compose read .env and, when the admin has
# written one, docker-compose.override.yml.
sbox_compose() {
  local user dir
  user=$(master_user)
  dir=$(sbox_docker_dir)
  log "+ docker compose $* (as ${user} in ${dir})"
  if sbox_dry_run; then
    return 0
  fi
  (cd "${dir}" && runuser -u "${user}" -- docker compose "$@")
}

# The Compose project's name (the name: line sbox-compose writes); Docker's
# labels carry it. A variable so the tests can use a scratch project.
SBOX_COMPOSE_PROJECT="${SBOX_COMPOSE_PROJECT:-sbox}"

# The project's services whose container exists but does not run, one per
# line: stopped by the user (exited), or re-created while stopped and not
# started since (created; Compose's `ps --status exited` misses those).
# `sbox update` never starts them. By Compose's labels, so a service from
# docker-compose.override.yml without a container_name counts as well.
_sbox_docker_stopped_services() {
  local out
  out=$(docker ps -a --filter "label=com.docker.compose.project=${SBOX_COMPOSE_PROJECT}" \
    --filter label=com.docker.compose.oneoff=False \
    --format '{{.Label "com.docker.compose.service"}} {{.State}}') ||
    die "could not ask Docker which containers are stopped."
  awk 'NF { all[$1] = 1 }
    $2 == "running" || $2 == "restarting" || $2 == "paused" { up[$1] = 1 }
    END { for (s in all) if (!(s in up)) print s }' <<<"${out}" | sort
}

# 0 when app $1 has a container that does not run (no container: 1).
_sbox_docker_app_stopped() {
  local -a stopped=()
  sbox_capture_lines stopped _sbox_docker_stopped_services
  [[ " ${stopped[*]} " == *" $1 "* ]]
}

# The shared part of a Docker app's install script. $1 = app id (= service
# = profile); the rest are data directories to create for the master user
# before the first start (Docker would create a missing bind-mount source
# as root). Steps: ~/docker/<app>, the regenerated compose file, the
# profile in COMPOSE_PROFILES, `up -d`, and the app's nginx locations
# (sbox_app_nginx_files).
sbox_docker_app_install() {
  local app=$1
  shift
  [[ "${app}" =~ ^[a-z][a-z0-9-]*$ ]] || die "bad app id ${app}"
  sbox_require_root "installing ${app}"
  if ! sbox_dry_run; then
    command -v docker >/dev/null 2>&1 || die "docker is not installed. Install the docker app first (sudo sbox install docker)."
  fi
  local dir d
  dir=$(sbox_docker_dir)
  [[ -d "${dir}" ]] || sbox_dry_run || die "${dir} does not exist. Install the docker app first (sudo sbox install docker)."
  sbox_master_dir "${dir}/${app}"
  for d in "$@"; do
    sbox_master_dir "${d}"
  done
  bash "$(sbox_root)/scripts/sbox-compose" install
  sbox_compose_profiles_add "${app}"
  sbox_compose up -d "${app}"
  sbox_app_nginx_refresh "${app}"
}

# Install (again) an app's nginx locations from the tree and reload nginx
# when there are any. Used at install and by migrations that change them.
# An app's http-level settings (rate-limit zones its locations use, e.g.
# conf.d/sbox-sftpgo.conf) come first, or nginx -t fails.
sbox_app_nginx_refresh() {
  local app=$1 conf src
  local -a confs=()
  sbox_capture_lines confs sbox_app_nginx_files "${app}"
  if ((${#confs[@]})); then
    if [[ -f "$(sbox_root)/nginx/conf.d/sbox-${app}.conf" ]]; then
      sbox_install_file "$(sbox_root)/nginx/conf.d/sbox-${app}.conf" "/etc/nginx/conf.d/sbox-${app}.conf" 0644
    fi
    for conf in "${confs[@]}"; do
      src="$(sbox_root)/nginx/apps/${conf}"
      # SABnzbd 5.2.0 and newer need another location (sbox_sabnzbd_nginx_src).
      if [[ "${app}" == sabnzbd && "${conf}" == sabnzbd.conf ]]; then
        src=$(sbox_sabnzbd_nginx_src)
      fi
      sbox_install_file "${src}" "/etc/nginx/apps/${conf}" 0644
    done
    sbox_nginx_reload
  fi
}

# ---------------------------------------------------------------------------
# SABnzbd's nginx location depends on its version. 5.2.0 replaced CherryPy
# with Starlette + uvicorn's proxy-headers middleware: it builds redirects as
# https://127.0.0.1:65080/... from nginx's X-Forwarded-Proto and Host, and it
# refuses an RFC 7239 Forwarded header with 403. nginx/templates/
# sabnzbd-5.2.conf handles both; nginx/apps/sabnzbd.conf stays as it was for
# older (or unknown) versions. The template is not under nginx/apps/, so the
# location globs there (sbox_app_nginx_files, the tests) never pick up both.
# ---------------------------------------------------------------------------

SBOX_SABNZBD_NGINX_CONF="${SBOX_SABNZBD_NGINX_CONF:-/etc/nginx/apps/sabnzbd.conf}"

# The first X.Y[.Z] in a string as three base-10 numbers ("5 2 0"); fails
# when there is none. "5.2.0-ls287", "v5.2.0", "5.2.0RC1" -> 5 2 0.
_sbox_version_triplet() {
  local re='([0-9]+)\.([0-9]+)(\.([0-9]+))?'
  [[ "${1:-}" =~ ${re} ]] || return 1
  printf '%d %d %d\n' "$((10#${BASH_REMATCH[1]}))" "$((10#${BASH_REMATCH[2]}))" "$((10#${BASH_REMATCH[4]:-0}))"
}

# sbox_version_ge <have> <min>: true when have's first X.Y[.Z] is at least
# min's (a missing Z counts as 0). False when either has no version in it.
sbox_version_ge() {
  local h w i
  h=$(_sbox_version_triplet "${1:-}") || return 1
  w=$(_sbox_version_triplet "${2:-}") || return 1
  local -a hv wv
  read -ra hv <<<"${h}"
  read -ra wv <<<"${w}"
  for i in 0 1 2; do
    if ((hv[i] > wv[i])); then
      return 0
    fi
    if ((hv[i] < wv[i])); then
      return 1
    fi
  done
  return 0
}

# The version the sabnzbd container runs (X.Y or X.Y.Z on stdout), or
# failure when it cannot be told. First the image's labels, read from the
# container (so the version it runs, not a newer image pulled next to it;
# works while it is stopped): linuxserver.io's org.opencontainers.image.version
# ("5.2.0-ls287"), else its build_version ("Linuxserver.io version:-
# 5.2.0-ls287 Build-date:- ...", cut before the date). Then, for an image
# without such labels, SABnzbd's own API (mode=version needs no key; only
# answers while it runs).
sbox_sabnzbd_version() {
  local raw="" re='([0-9]+)\.([0-9]+)(\.[0-9]+)?'
  if command -v docker >/dev/null 2>&1; then
    raw=$(docker inspect --type container -f '{{index .Config.Labels "org.opencontainers.image.version"}}' sabnzbd 2>/dev/null) || raw=""
    if [[ ! "${raw}" =~ ${re} ]]; then
      raw=$(docker inspect --type container -f '{{index .Config.Labels "build_version"}}' sabnzbd 2>/dev/null) || raw=""
      raw=${raw%%Build-date*}
    fi
  fi
  if [[ ! "${raw}" =~ ${re} ]] && command -v curl >/dev/null 2>&1; then
    raw=$(curl -fsS --max-time 2 "http://127.0.0.1:65080/sabnzbd/api?mode=version&output=json" 2>/dev/null) || raw=""
    if [[ "${raw}" =~ \"version\"[[:space:]]*:[[:space:]]*\"([^\"]*)\" ]]; then
      raw=${BASH_REMATCH[1]}
    else
      raw=""
    fi
  fi
  [[ "${raw}" =~ ${re} ]] || return 1
  printf '%s\n' "${BASH_REMATCH[0]}"
}

# The template for /etc/nginx/apps/sabnzbd.conf: the 5.2.0 one only when the
# container is known to run 5.2.0 or newer, else the one from before.
sbox_sabnzbd_nginx_src() {
  local ver new
  new="$(sbox_root)/nginx/templates/sabnzbd-5.2.conf"
  if [[ -f "${new}" ]] && ver=$(sbox_sabnzbd_version) && sbox_version_ge "${ver}" 5.2.0; then
    printf '%s\n' "${new}"
  else
    printf '%s\n' "$(sbox_root)/nginx/apps/sabnzbd.conf"
  fi
}

# Install the SABnzbd location that fits the running version, when it is not
# the one installed already (then nothing happens, nginx is not reloaded).
# A hand-edited file is saved to ~/backup first (sbox_install_file), as for
# any template. With --if-unmodified it is left alone instead: only a file
# that is one of the two templates, or still what sbox-pack installed
# (files.sha256), is replaced. sbox update uses that when the container did
# not change in this run (it may have been updated by hand before).
sbox_sabnzbd_nginx_sync() {
  local only_unmodified=0 dest=${SBOX_SABNZBD_NGINX_CONF} want root rec ver
  [[ "${1:-}" != --if-unmodified ]] || only_unmodified=1
  sbox_marker_installed sabnzbd || return 0
  [[ -f "${dest}" ]] || return 0
  # A version that cannot be told now (container gone, image without
  # labels and SABnzbd stopped) is no reason to overwrite the current file.
  ver=$(sbox_sabnzbd_version) || return 0
  root=$(sbox_root)
  want="${root}/nginx/apps/sabnzbd.conf"
  if [[ -f "${root}/nginx/templates/sabnzbd-5.2.conf" ]] && sbox_version_ge "${ver}" 5.2.0; then
    want="${root}/nginx/templates/sabnzbd-5.2.conf"
  fi
  if cmp -s "${want}" "${dest}"; then
    return 0
  fi
  if ((only_unmodified)); then
    rec=$(_sbox_file_recorded "${dest}") || rec=""
    if ! cmp -s "${root}/nginx/apps/sabnzbd.conf" "${dest}" &&
      ! cmp -s "${root}/nginx/templates/sabnzbd-5.2.conf" "${dest}" &&
      [[ -z "${rec}" || "$(sha256sum -- "${dest}" | cut -d' ' -f1)" != "${rec}" ]]; then
      log "Kept ${dest}: it was changed by hand. sbox-pack's location for this SABnzbd version is ${want}."
      return 0
    fi
  fi
  log "SABnzbd ${ver}: installing its nginx location ${want#"${root}/"}."
  sbox_install_file "${want}" "${dest}" 0644
  sbox_nginx_reload
}

# ---------------------------------------------------------------------------
# App logins: single sign-on behind nginx wherever an app can trust the proxy:
#   Sonarr, Prowlarr   "External" authentication (APIs still require API keys)
#   Syncthing          no GUI login of its own
#   qBittorrent        login bypass only for the Docker gateway (nginx); other
#                      containers (Sonarr, Prowlarr) still use the master login
#   SFTPGo             OpenID Connect through Authelia ("Sign in with
#                      OpenID"; sbox_sftpgo_oidc_refresh). The master user's
#                      record in sftpgo.db gets a random password nobody
#                      knows, so only the Authelia login opens it. Public
#                      share links under /sftpgo/web/client/pubshares/ stay
#                      open.
#   qui                OpenID Connect through Authelia too (the "OpenID
#                      Connect" button; sbox_qui_oidc_refresh). A local
#                      account from before gets a random password; its API
#                      keys and instances stay.
# Apps that require their own auth use the master user and password: Jellyfin
# and qBittorrent (for internal clients). Only password hashes are
# stored; passwords travel on stdin. Per-app helpers live in
# scripts/lib/applogin.py (run as master user).
# ---------------------------------------------------------------------------

SBOX_LOGIN_APPS="jellyfin nzbget prowlarr qbittorrent qui sftpgo sonarr syncthing"
# The apps whose setup needs the master password (a login of their own).
SBOX_LOGIN_PW_APPS="jellyfin qbittorrent"
# The apps that trust the web login (SFTPGo and qui through OpenID Connect).
SBOX_SSO_APPS="nzbget prowlarr qbittorrent qui sftpgo sonarr syncthing"

sbox_app_needs_password() {
  case " ${SBOX_LOGIN_PW_APPS} " in
    *" $1 "*) return 0 ;;
  esac
  return 1
}

sbox_app_has_login() {
  case " ${SBOX_LOGIN_APPS} " in
    *" $1 "*) return 0 ;;
  esac
  return 1
}

# True when the password in the variable named $1 is the master's web login
# (checked against the htpasswd file, password on stdin).
sbox_master_password_ok() {
  local -n _pwc=$1
  local user file
  user=$(master_user)
  file="/etc/htpasswd.d/htpasswd.${user}"
  [[ -f "${file}" ]] || die "${file} is missing. Install the nginx app first."
  printf '%s\n' "${_pwc}" | htpasswd -v -i "${file}" "${user}" >/dev/null 2>&1
}

# The master password, checked against the web login. `sbox install` and
# `sbox logins` ask once and hold it for the app scripts (sbox_hold_password).
sbox_master_password_get() {
  local -n _pwg=$1
  ask_password _pwg
  sbox_master_password_ok _pwg || {
    _pwg=""
    die "that is not the master password (the web login). Nothing was changed."
  }
}

_sbox_applogin() {
  runuser -u "$(master_user)" -- python3 -I "$(sbox_root)/scripts/lib/applogin.py" "$@"
}

# SBOX_WAIT_FACTOR (a positive integer) multiplies every wait below, for a
# busy server (a RAID rebuild makes a container start slowly) or a test.
_sbox_wait_secs() {
  local secs=$1
  if [[ "${SBOX_WAIT_FACTOR:-}" =~ ^[1-9][0-9]*$ ]]; then
    secs=$((secs * SBOX_WAIT_FACTOR))
  fi
  printf '%s\n' "${secs}"
}

# The container did not come up in time: show the end of its log, then stop
# with the way to go on. $1 the container name, $2 what happened.
_sbox_container_wait_fail() {
  local container=$1 message=$2 logs=""
  if command -v docker >/dev/null 2>&1; then
    logs=$(docker logs --tail 10 "${container}" 2>&1 || true)
    if [[ -n "${logs}" ]]; then
      warn "Last lines of the ${container} container's log:
  ${logs//$'\n'/$'\n'  }"
    fi
  fi
  die "${message} If the server is busy (for example a RAID rebuild), wait a moment and try again with: sudo sbox resume (or sudo sbox install ${container})."
}

# Wait up to $2 seconds for file $1 (and, with $3, for that text in it).
_sbox_wait_file() {
  local f=$1 secs text=${3:-} i
  secs=$(_sbox_wait_secs "$2")
  for ((i = 0; i < secs; i++)); do
    if [[ -f "${f}" ]] && { [[ -z "${text}" ]] || grep -q -- "${text}" "${f}"; }; then
      return 0
    fi
    sleep 1
  done
  return 1
}

# Wait up to $2 seconds until URL $1 answers with HTTP 200.
_sbox_wait_url() {
  local url=$1 secs i
  secs=$(_sbox_wait_secs "$2")
  for ((i = 0; i < secs; i++)); do
    [[ "$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "${url}")" == 200 ]] && return 0
    sleep 1
  done
  return 1
}

# qBittorrent's default save path: ~/torrents/qbittorrent as a full path
# (the folder is mounted at the same path; qBittorrent does not expand "~").
# Only replaces the image's defaults or a "~" path, never the user's choice.
# The container rewrites its file when it stops, so it is stopped first, and
# only when a change is due (and started again only if it ran). sbox_app_login
# does it in its own stop window.
sbox_qbt_save_path() {
  local conf was_stopped=0
  conf="$(sbox_docker_dir)/qbittorrent/qBittorrent/qBittorrent.conf"
  [[ -f "${conf}" ]] || return 0
  if ! _sbox_applogin qbittorrent-savepath "${conf}" "$(sbox_master_home)/torrents/qbittorrent" --check; then
    log "qBittorrent's save path is already set; kept."
    return 0
  fi
  if sbox_dry_run; then
    log "Would set qBittorrent's default save path to $(sbox_master_home)/torrents/qbittorrent."
    return 0
  fi
  ! _sbox_docker_app_stopped qbittorrent || was_stopped=1
  ((was_stopped)) || sbox_compose stop qbittorrent
  _sbox_applogin qbittorrent-savepath "${conf}" "$(sbox_master_home)/torrents/qbittorrent"
  ((was_stopped)) || sbox_compose start qbittorrent
  log "qBittorrent's default save path is $(sbox_master_home)/torrents/qbittorrent."
}

# Syncthing as sbox-pack sets it up (applogin.py syncthing-setup): no GUI
# login of its own (single sign-on). With "first" (sbox_syncthing_initial,
# once per marker file): also insecureAdminAccess (no "GUI has no password"
# warning: nginx's login sits in front) and new folders under ~/sync as a
# full path (Syncthing's "~" is /config in the container). Syncthing rewrites
# config.xml itself, so it is stopped first, and only when a change is due; a
# Syncthing that was stopped already stays stopped.
# Sets SBOX_SYNCTHING_CHANGED to 1 when it changed config.xml, else 0 (the
# callers word their message by it).
sbox_syncthing_setup() {
  local first=${1:-} conf home was_stopped=0
  local -a opts=()
  conf="$(sbox_docker_dir)/syncthing/config.xml"
  home=$(sbox_master_home)
  [[ "${first}" == first ]] && opts=(--first)
  if sbox_dry_run; then
    log "Would set Syncthing up: no second login${first:+, new folders under ${home}/sync}."
    return 0
  fi
  _sbox_wait_file "${conf}" 120 "<gui" || _sbox_container_wait_fail syncthing "Syncthing did not create ${conf}."
  SBOX_SYNCTHING_CHANGED=0
  # Nothing to change: no restart and no message (the caller says what holds).
  _sbox_applogin syncthing-setup "${conf}" "${home}" "${opts[@]}" --check || return 0
  ! _sbox_docker_app_stopped syncthing || was_stopped=1
  ((was_stopped)) || sbox_compose stop syncthing
  _sbox_applogin syncthing-setup "${conf}" "${home}" "${opts[@]}"
  ((was_stopped)) || sbox_compose start syncthing
  SBOX_SYNCTHING_CHANGED=1
}

# Syncthing's initial settings (sbox_syncthing_setup first), once per marker:
# ~/docker/syncthing/adjusted.txt marks initial settings as applied so user
# changes are preserved; delete it and run `sudo sbox update syncthing` to
# reset them. Run by install/syncthing.sh and update/syncthing.sh.
sbox_syncthing_initial() {
  local marker home
  marker="$(sbox_docker_dir)/syncthing/adjusted.txt"
  home=$(sbox_master_home)
  if [[ -e "${marker}" ]]; then
    log "Syncthing's initial settings were set before (${marker} exists); kept."
    return 0
  fi
  if sbox_dry_run; then
    log "Would set Syncthing's initial settings (new folders under ${home}/sync, no \"no password\" warning) and write ${marker}."
    return 0
  fi
  sbox_syncthing_setup first
  # shellcheck disable=SC2016 # $1 is expanded by the inner sh, not here
  runuser -u "$(master_user)" -- sh -c 'umask 022; cat >"$1"' sh "${marker}" <<EOF
sbox-pack set Syncthing's initial settings on $(date -u +%Y-%m-%d):
  - new folders start in ${home}/sync
    (Actions > Settings > Defaults; Syncthing's "~" is /config in the container)
  - no warning that the GUI has no password (insecureAdminAccess: nginx's
    web login is in front of Syncthing)

While this file exists, sbox-pack does not set them again, so your own
changes stay. To get the initial settings back: delete this file, then run
  sudo sbox update syncthing
(or wait for the next "sudo sbox update").
EOF
  if [[ "${SBOX_SYNCTHING_CHANGED:-0}" == 1 ]]; then
    sbox_note "Syncthing: initial settings set (new folders under ${home}/sync); delete ~/docker/syncthing/adjusted.txt to get them back later."
  else
    log "Syncthing's initial settings were already in place; nothing changed. Wrote ${marker} again."
  fi
}

# The master's folders of a Usenet downloader ($1: sabnzbd or nzbget), under
# ~/usenet, which Sonarr sees at the same path. import is its watched folder.
# The app would create them as well, but these get the master's mode.
sbox_usenet_dirs() {
  local app=$1 home sub
  home=$(sbox_master_home)
  sbox_master_dir "${home}/usenet"
  sbox_master_dir "${home}/usenet/${app}"
  for sub in incomplete complete import; do
    sbox_master_dir "${home}/usenet/${app}/${sub}"
  done
}

# NZBGet as sbox-pack sets it up (applogin.py nzbget-setup): no login of its
# own (single sign-on; Sonarr and Prowlarr use it with an empty user name and
# password), its folders under ~/usenet/nzbget where they are still the
# image's defaults (/downloads, which is not mounted), and the categories
# sonarr and prowlarr. NZBGet reads nzbget.conf only at its start, so it is
# stopped first, and only when a change is due; a stopped one stays stopped.
# A new install (install/nzbget.sh sets SBOX_NZBGET_NEW=1) also gets buffer and
# unpack settings sized for the server's RAM and the default extensions
# (_sbox_nzbget_extensions), which are the user's afterwards.
sbox_nzbget_setup() {
  local conf home kb rc=0 was_stopped=0
  local -a tuning=()
  home=$(sbox_master_home)
  conf="$(sbox_docker_dir)/nzbget/nzbget.conf"
  if sbox_dry_run; then
    log "Would set NZBGet up: no second login, folders under ${home}/usenet/nzbget, categories sonarr and prowlarr."
    return 0
  fi
  sbox_usenet_dirs nzbget
  ! _sbox_docker_app_stopped nzbget || was_stopped=1
  if ((was_stopped)) && [[ ! -f "${conf}" ]]; then
    # Only a starting NZBGet container writes the file; do not wait for it.
    sbox_note "NZBGet is stopped and has no settings yet. Start it, then run: sudo sbox logins nzbget"
    return 0
  fi
  _sbox_wait_file "${conf}" 120 "ControlPort=" || _sbox_container_wait_fail nzbget "NZBGet did not create ${conf}."
  if [[ "${SBOX_NZBGET_NEW:-0}" == 1 ]]; then
    kb=$(awk '$1 == "MemTotal:" { print $2 }' /proc/meminfo)
    tuning=(--first "$((kb / 1024))")
  fi
  _sbox_applogin nzbget-setup "${conf}" "${home}" "${tuning[@]}" --check || rc=$?
  case "${rc}" in
    0)
      ((was_stopped)) || sbox_compose stop nzbget
      _sbox_applogin nzbget-setup "${conf}" "${home}" "${tuning[@]}"
      ((was_stopped)) || sbox_compose start nzbget
      sbox_note "NZBGet: no second login; the web login is enough (single sign-on). It has the categories sonarr and prowlarr."
      if ((${#tuning[@]})); then
        sbox_note "NZBGet: performance settings set (WriteBuffer=1024, ArticleCache and ParBuffer sized for this server's RAM, DirectUnpack=yes, ContinuePartial=no, AppendCategoryDir=no). Change them in NZBGet as you like; sbox-pack sets them only on a new install."
      fi
      ;;
    3) log "NZBGet is set up already (no second login, categories sonarr and prowlarr); not restarted." ;;
    *) die "could not read NZBGet's settings in ${conf}." ;;
  esac
  # NZBGet downloads the extensions itself, so only while it runs.
  if [[ "${SBOX_NZBGET_NEW:-0}" == 1 ]] && ((!was_stopped)); then
    _sbox_nzbget_extensions "${conf}"
  fi
}

# The extensions of a new NZBGet (nzbget.conf $1): NZBGet downloads them from
# nzbgetcom's releases (applogin.py nzbget-extensions-install), then they are
# enabled while it is stopped, since it reads nzbget.conf only at its start. A
# server that cannot reach GitHub still gets a working NZBGet and a note. Only
# for a new config: an extension the user disabled or removed stays so.
# SBOX_NZBGET_EXT_CATALOG replaces the catalog's URL (tests).
_sbox_nzbget_extensions() {
  local conf=$1 url="http://127.0.0.1:6789" out="" rc=0 name
  local -a wanted=(Completion ExtendedUnpacker) catalog=() installed=() failed=()
  [[ -z "${SBOX_NZBGET_EXT_CATALOG:-}" ]] || catalog=(--catalog "${SBOX_NZBGET_EXT_CATALOG}")
  if _sbox_wait_url "${url}/jsonrpc/version" 60; then
    # Exit 1 = not all of them; the output names the ones that did install.
    out=$(_sbox_applogin nzbget-extensions-install "${url}" "${catalog[@]}" "${wanted[@]}") || true
  else
    warn "NZBGet does not answer on ${url}."
  fi
  [[ -z "${out}" ]] || mapfile -t installed <<<"${out}"
  for name in "${wanted[@]}"; do
    [[ " ${installed[*]} " == *" ${name} "* ]] || failed+=("${name}")
  done
  if ((!${#installed[@]})); then
    sbox_note "NZBGet: could not download the default extensions (Completion, ExtendedUnpacker) right now; you can install them anytime in Settings > Extension Manager."
    return 0
  fi
  sbox_compose stop nzbget
  _sbox_applogin nzbget-enable-extensions "${conf}" "${installed[@]}" || rc=$?
  sbox_compose start nzbget
  if ((rc != 0 && rc != 3)); then
    sbox_note "NZBGet: downloaded the default extensions but could not enable them; enable them in Settings > Extension Manager, then Save all changes."
    return 0
  fi
  name="${installed[*]}"
  sbox_note "NZBGet: installed and enabled ${name// / and } (Settings > Extension Manager; disable or remove them there anytime if you do not want them)."
  if ((${#failed[@]})); then
    sbox_note "NZBGet: could not download ${failed[*]} right now; you can install it anytime in Settings > Extension Manager."
  fi
}

# The IPv4 Docker gateway of the Compose network: nginx's requests to a
# container arrive from it (docker-proxy), other containers' from their own
# address. With IPv6 on, the network has an IPv6 gateway as well; nginx
# talks to 127.0.0.1, so the IPv4 one is the one that counts.
sbox_docker_gateway() {
  local gw
  gw=$(docker network inspect sbox_default -f '{{range .IPAM.Config}}{{.Gateway}} {{end}}' 2>/dev/null |
    tr ' ' '\n' | grep -E -m1 '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$') || return 1
  printf '%s\n' "${gw}"
}

# The interface of the IPv6 default route, when it has a public (global
# unicast, 2000::/3) address that is usable: not tentative, not deprecated.
sbox_ipv6_uplink() {
  local dev
  dev=$(ip -6 route show default 2>/dev/null |
    awk '{ for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit } }')
  [[ "${dev}" =~ ^[A-Za-z0-9_.:-]+$ ]] || return 1
  ip -6 addr show dev "${dev}" scope global -tentative -deprecated 2>/dev/null |
    grep -Eq '^[[:space:]]*inet6 [23][0-9a-f]{0,3}:' || return 1
  printf '%s\n' "${dev}"
}

# 0 when the containers use IPv6 (SBOX_DOCKER_IPV6=yes in sbox.conf).
sbox_docker_ipv6() {
  [[ "$(sbox_conf_get SBOX_DOCKER_IPV6 2>/dev/null)" == yes ]]
}

# Decide once: SBOX_DOCKER_IPV6 from the environment (answers file) when it
# is yes or no, else yes exactly when the server has a public IPv6 address
# and default route. An existing value in sbox.conf is kept.
sbox_docker_ipv6_decide() {
  local cur want
  cur=$(sbox_conf_get SBOX_DOCKER_IPV6 2>/dev/null) || cur=""
  if [[ "${cur}" == yes || "${cur}" == no ]]; then
    log "Containers with IPv6: ${cur} (SBOX_DOCKER_IPV6 in ${SBOX_CONF})."
    return 0
  fi
  case "${SBOX_DOCKER_IPV6:-}" in
    yes | no) want=${SBOX_DOCKER_IPV6} ;;
    "") if sbox_ipv6_uplink >/dev/null; then want=yes; else want=no; fi ;;
    *) die "SBOX_DOCKER_IPV6 must be yes or no, not ${SBOX_DOCKER_IPV6}" ;;
  esac
  sbox_conf_set SBOX_DOCKER_IPV6 "${want}"
  if [[ "${want}" == yes ]]; then
    sbox_note "Containers use IPv6 as well (the server has a public IPv6 address): trackers and peers reachable only over IPv6 work, and the public ports accept IPv6. Off: SBOX_DOCKER_IPV6=no in ${SBOX_CONF}, then sudo sbox update."
  else
    log "Containers use IPv4 only (no public IPv6 address and default route found). On later: SBOX_DOCKER_IPV6=yes in ${SBOX_CONF}, then sudo sbox update."
  fi
}

# TCP congestion control BBR (base app, migration 0016; see
# sysctl/60-sbox-tcp-bbr.conf). Applied via systemd-sysctl for that one key so
# a later user file (99-*.conf, /etc/sysctl.conf) still wins. Without systemd
# (e.g. a container), falls back to sysctl -w.
SBOX_BBR_CONF=/etc/sysctl.d/60-sbox-tcp-bbr.conf

sbox_tcp_bbr() {
  local key=net.ipv4.tcp_congestion_control cur was
  sbox_install_file "$(sbox_root)/sysctl/60-sbox-tcp-bbr.conf" "${SBOX_BBR_CONF}" 0644
  sbox_dry_run && return 0
  cur=$(sysctl -n "${key}" 2>/dev/null) || cur=""
  if [[ "${cur}" == bbr ]]; then
    log "TCP congestion control is bbr already."
    return 0
  fi
  was=${cur:-?}
  if [[ -x /usr/lib/systemd/systemd-sysctl ]] && sbox_systemd_running; then
    /usr/lib/systemd/systemd-sysctl --prefix="${key}" 2>/dev/null || true
  else
    sysctl -q -w "${key}=bbr" 2>/dev/null || true
  fi
  cur=$(sysctl -n "${key}" 2>/dev/null) || cur="?"
  if [[ "${cur}" == bbr ]]; then
    sbox_note "TCP congestion control is now BBR (was ${was}): this server sends faster over the internet (downloads from it, seeding). Docker apps take it at their next start (a reboot, or in ~/docker: docker compose restart)."
  else
    log "TCP congestion control stays ${cur}: ${SBOX_BBR_CONF} asks for bbr, but a later file of yours wins, or this system cannot change it (a container, a kernel without BBR)."
  fi
}

# sbox-pack's public ports inside the ephemeral range are never given to
# outgoing connections (base app, migration 0043; see
# sysctl/62-sbox-reserved-ports.conf). Applied like sbox_tcp_bbr, so a later
# user file still wins.
SBOX_PORT_RESERVE_CONF=/etc/sysctl.d/62-sbox-reserved-ports.conf

sbox_reserved_ports() {
  local key=net.ipv4.ip_local_reserved_ports want=40000-40100,42181,50000-50020,51000 cur
  sbox_install_file "$(sbox_root)/sysctl/62-sbox-reserved-ports.conf" "${SBOX_PORT_RESERVE_CONF}" 0644
  sbox_dry_run && return 0
  cur=$(sysctl -n "${key}" 2>/dev/null) || cur=""
  if [[ "${cur}" == "${want}" ]]; then
    log "Ports ${want} are reserved already."
    return 0
  fi
  if [[ -x /usr/lib/systemd/systemd-sysctl ]] && sbox_systemd_running; then
    /usr/lib/systemd/systemd-sysctl --prefix="${key}" 2>/dev/null || true
  else
    sysctl -q -w "${key}=${want}" 2>/dev/null || true
  fi
  cur=$(sysctl -n "${key}" 2>/dev/null) || cur=""
  if [[ "${cur}" == "${want}" ]]; then
    log "Ports ${want} are now reserved: outgoing connections no longer take them."
  else
    log "Reserved ports stay '${cur}': ${SBOX_PORT_RESERVE_CONF} asks for ${want}, but a later file of yours wins, or this system cannot change it (a container)."
  fi
}

# Virtual memory for hard disks: swappiness and fixed dirty limits (base app,
# migration 0051; see sysctl/63-sbox-vm.conf). Applied via systemd-sysctl for
# these keys only, so a later user file still wins. The two *_ratio keys are
# listed as well: sbox-pack's file does not set them, but a later file of the
# user's that does must replace our *_bytes now, as it will at boot.
SBOX_VM_CONF="${SBOX_VM_CONF:-/etc/sysctl.d/63-sbox-vm.conf}"

sbox_vm_tuning() {
  local key
  local -a prefixes=()
  sbox_install_file "$(sbox_root)/sysctl/63-sbox-vm.conf" "${SBOX_VM_CONF}" 0644
  sbox_dry_run && return 0
  if ! sbox_systemd_running; then
    log "No systemd (a container?): ${SBOX_VM_CONF} takes effect at the next boot; containers cannot change the host's vm.* values."
    return 0
  fi
  if [[ -x /usr/lib/systemd/systemd-sysctl ]]; then
    for key in swappiness dirty_background_ratio dirty_background_bytes dirty_ratio dirty_bytes; do
      prefixes+=("--prefix=vm.${key}")
    done
    /usr/lib/systemd/systemd-sysctl "${prefixes[@]}" 2>/dev/null || true
  else
    sysctl --system >/dev/null 2>&1 || true
  fi
  log "Virtual memory: vm.swappiness=$(sysctl -n vm.swappiness 2>/dev/null), vm.dirty_background_bytes=$(sysctl -n vm.dirty_background_bytes 2>/dev/null), vm.dirty_bytes=$(sysctl -n vm.dirty_bytes 2>/dev/null)."
}

# Read-ahead of hard disks and MD arrays on them, at most 256 KiB (base app,
# migration 0051; see udev/69-sbox-readahead.rules). The rule covers boot and
# devices added later. Devices that are up now are written directly: a
# `udevadm trigger` would replay change events on mounted RAID arrays.
SBOX_READAHEAD_CONF="${SBOX_READAHEAD_CONF:-/etc/udev/rules.d/69-sbox-readahead.rules}"
SBOX_READAHEAD_CAP_KB=256

sbox_hdd_readahead() {
  local dir dev rot ra
  sbox_install_file "$(sbox_root)/udev/69-sbox-readahead.rules" "${SBOX_READAHEAD_CONF}" 0644
  sbox_dry_run && return 0
  if ! sbox_systemd_running && [[ -z "${SBOX_SYS_BLOCK:-}" ]]; then
    log "No systemd (a container?): ${SBOX_READAHEAD_CONF} takes effect at the next boot; the running values are left alone."
    return 0
  fi
  if sbox_systemd_running && command -v udevadm >/dev/null 2>&1; then
    udevadm control --reload-rules 2>/dev/null || true
  fi
  for dir in "${SBOX_SYS_BLOCK:-/sys/block}"/*; do
    dev=${dir##*/}
    case "${dev}" in
      loop* | ram* | sr* | zram*) continue ;;
    esac
    rot=""
    ra=""
    { read -r rot <"${dir}/queue/rotational"; } 2>/dev/null || continue
    { read -r ra <"${dir}/queue/read_ahead_kb"; } 2>/dev/null || continue
    [[ "${rot}" == 1 && "${ra}" =~ ^[1-9][0-9]*$ ]] || continue
    ((ra > SBOX_READAHEAD_CAP_KB)) || continue
    [[ -w "${dir}/queue/read_ahead_kb" ]] || continue
    if { printf '%s\n' "${SBOX_READAHEAD_CAP_KB}" >"${dir}/queue/read_ahead_kb"; } 2>/dev/null; then
      log "${dev}: read_ahead_kb ${ra} -> ${SBOX_READAHEAD_CAP_KB} KiB"
    else
      warn "${dev}: could not lower read_ahead_kb (${ra} KiB)"
    fi
  done
}

# Socket buffers and fq (base app, migration 0026; see
# sysctl/61-sbox-net-buffers.conf). Applied via `sysctl --system` on systemd
# hosts so later user files still win; skipped in containers since net.core.*
# is global.
SBOX_NETBUF_CONF=/etc/sysctl.d/61-sbox-net-buffers.conf

sbox_net_buffers() {
  local cur
  sbox_install_file "$(sbox_root)/sysctl/61-sbox-net-buffers.conf" "${SBOX_NETBUF_CONF}" 0644
  sbox_dry_run && return 0
  if ! sbox_systemd_running; then
    log "No systemd (a container?): ${SBOX_NETBUF_CONF} takes effect at the next boot; the running values are left alone."
    return 0
  fi
  # Non-zero when any key of any file fails (an old key in a file of the
  # user's); the values that matter are read back below.
  sysctl --system >/dev/null 2>&1 || true
  cur=$(sysctl -n net.core.rmem_max 2>/dev/null) || cur="?"
  log "Socket buffers: net.core.rmem_max=${cur}, net.ipv4.tcp_rmem=$(sysctl -n net.ipv4.tcp_rmem 2>/dev/null | tr -s '[:space:]' ' '), net.core.default_qdisc=$(sysctl -n net.core.default_qdisc 2>/dev/null), net.core.netdev_max_backlog=$(sysctl -n net.core.netdev_max_backlog 2>/dev/null)."
  sbox_qdisc_fq
}

# The default route's interface gets fq now: net.core.default_qdisc only
# applies to interfaces set up later (at boot, all of them). Kernel defaults
# only are replaced: fq_codel or pfifo_fast as root, or as the children of
# mq (a card with several send queues keeps mq, each queue gets fq).
# Anything else (htb, cake, ...) was set on purpose and stays. Idempotent.
sbox_qdisc_fq() {
  local dev root handle n
  dev=$(sbox_default_iface)
  if [[ ! "${dev}" =~ ^[A-Za-z0-9_.:@-]+$ ]]; then
    log "No IPv4 default route: no interface switched to fq now (all get it at the next boot)."
    return 0
  fi
  command -v tc >/dev/null 2>&1 || return 0
  if [[ "$(sysctl -n net.core.default_qdisc 2>/dev/null)" != fq ]]; then
    log "net.core.default_qdisc is not fq (a later sysctl file of yours?); ${dev} keeps its queue discipline."
    return 0
  fi
  read -r root handle < <(tc qdisc show dev "${dev}" root 2>/dev/null | awk 'NR == 1 { print $2, $3 }') || true
  case "${root}" in
    fq)
      log "${dev}: queue discipline fq already."
      ;;
    mq)
      n=$(_sbox_mq_default_children "${dev}" | wc -l)
      if ((n == 0)); then
        log "${dev}: queue discipline mq with fq on every queue already."
        return 0
      fi
      # The mq the kernel sets up has handle 0:, and tc cannot name its
      # queues (parent :1 is "not found"). A new mq with a handle gets its
      # queues from net.core.default_qdisc, i.e. fq; any queue that still
      # has a kernel default is then switched by name (1:<queue>).
      if [[ "${handle}" == 0: ]]; then
        sbox_run tc qdisc replace dev "${dev}" root handle 1: mq
      fi
      local parent
      while read -r parent; do
        # :<queue> only before the new mq (a dry run): it is 1:<queue> then.
        [[ "${parent}" != :* ]] || parent="1${parent}"
        sbox_run tc qdisc replace dev "${dev}" parent "${parent}" fq
      done < <(_sbox_mq_default_children "${dev}")
      sbox_dry_run || [[ -z "$(_sbox_mq_default_children "${dev}")" ]] || die "${dev}: some send queues did not switch to fq (tc qdisc show dev ${dev})."
      sbox_note "${dev}: its ${n} send queues use fq now (BBR paces with it)."
      ;;
    fq_codel | pfifo_fast)
      sbox_run tc qdisc replace dev "${dev}" root fq
      sbox_note "${dev}: queue discipline fq now (was ${root}; BBR paces with it)."
      ;;
    *)
      log "${dev}: queue discipline ${root:-none} (set on purpose, or the device has no queue); left as it is."
      ;;
  esac
}

# The queues of an mq root that still have a kernel default (fq_codel,
# pfifo_fast), as their parent (":3" under the kernel's mq, "1:3" under ours).
_sbox_mq_default_children() {
  tc qdisc show dev "$1" 2>/dev/null |
    awk '$1 == "qdisc" && ($2 == "fq_codel" || $2 == "pfifo_fast") && $4 == "parent" && $5 ~ /^[0-9a-f]*:[0-9a-f]+$/ { print $5 }'
}

SBOX_IPV6_RA_CONF=/etc/sysctl.d/90-sbox-ipv6-ra.conf
sbox_ipv6_keep_ra() {
  local dev cur
  sbox_docker_ipv6 || return 0
  dev=$(sbox_ipv6_uplink) || return 0
  cur=$(sysctl -n "net/ipv6/conf/${dev}/accept_ra" 2>/dev/null) || return 0
  [[ "${cur}" == 1 || -f "${SBOX_IPV6_RA_CONF}" ]] || return 0
  sbox_render_template "$(sbox_root)/docker/90-sbox-ipv6-ra.conf" "${SBOX_IPV6_RA_CONF}" 0644 "IF=${dev}"
  if [[ "${cur}" != 2 ]]; then
    sbox_run sysctl -q -w "net/ipv6/conf/${dev}/accept_ra=2"
    log "IPv6: ${dev} keeps taking its route from router advertisements while Docker forwards (accept_ra=2)."
  fi
}

# The project's Docker networks (sbox_default, sbox_browser, ...; Compose
# labels them with the project), one name per line; none while dockerd is
# not running (a fresh install before its first start).
sbox_docker_networks() {
  local out
  out=$(docker network ls --filter "label=com.docker.compose.project=${SBOX_COMPOSE_PROJECT}" --format '{{.Name}}' 2>/dev/null) || return 0
  [[ -z "${out}" ]] || sort <<<"${out}"
}

# "<Docker network name> <IPv6 true|false> <bridge name or ->" per network the
# compose file declares (docker-compose.override.yml merged in; external ones
# are not the project's to create). "-": no bridge name asked for.
_sbox_compose_network_settings() {
  _sbox_compose_config_json | python3 -I -c '
import json, sys
raw = sys.stdin.read()
cfg = json.loads(raw) if raw.strip() else {}
for key, net in sorted((cfg.get("networks") or {}).items()):
    net = net or {}
    if net.get("external"):
        continue
    ipv6 = "true" if str(net.get("enable_ipv6", "")).lower() == "true" else "false"
    bridge = (net.get("driver_opts") or {}).get("com.docker.network.bridge.name") or "-"
    print(net.get("name", f"sbox_{key}"), ipv6, bridge)
'
}

# Compare the existing network of a settings line ($1) with it. Prints what
# differs: "ipv6", "bridge", both or nothing. Status 1: no such network.
_sbox_docker_network_differs() {
  local net v6 bridge have have_v6 have_bridge
  read -r net v6 bridge <<<"$1"
  have=$(docker network inspect "${net}" -f '{{.EnableIPv6}} {{index .Options "com.docker.network.bridge.name"}}' 2>/dev/null) || return 1
  read -r have_v6 have_bridge <<<"${have}"
  local -a what=()
  if [[ "${have_v6}" != "${v6}" ]]; then what+=(ipv6); fi
  if [[ "${bridge}" != - && "${have_bridge}" != "${bridge}" ]]; then what+=(bridge); fi
  printf '%s\n' "${what[*]}"
}

# The Compose networks follow the compose file: IPv6 (SBOX_DOCKER_IPV6) and the
# bridge name (br-<network>). Run after sbox-compose install.
#
# Docker cannot change either on an existing network, so a differing one is
# removed and created again. Compose alone is not enough for that: it keeps a
# network that carries no config hash, and it stops the apps and then fails
# when a container of yours is attached. So: stop the apps, detach other
# containers, remove the networks, then `up --no-start --force-recreate`
# (creates networks and containers, starts none; unlike `down` it keeps each
# container's anonymous volumes), start the apps that ran and attach the other
# containers again. Apps that were stopped never start; their containers are
# new ones on the new network. qBittorrent's login bypass follows the IPv4
# gateway if it moved. Bind-mounted data is not touched.
# No network yet: the first `up` creates it right.
sbox_docker_network_sync() {
  local gw_old gw_new net name project svc oneoff line what rc=0 v6=0 br=0 onoff=off change
  local -a stopped=() stopped_enabled=() nets=() services=() to_start=() settings=()
  local -a differ=() attached=() others=() images=() missing=() wrong=()
  sbox_capture_lines nets sbox_docker_networks
  ((${#nets[@]})) || return 0
  if [[ -z "$(sbox_compose_profiles_get)" ]]; then
    # Nothing to restart, and the compose file names no network to compare
    # with: drop the unused ones, the next app creates them as they should be.
    sbox_docker_networks_prune
    return 0
  fi
  _sbox_compose_config_cache_clear
  _sbox_compose_config_prime
  [[ -n "${_SBOX_COMPOSE_CONFIG_JSON}" ]] ||
    die "docker compose config failed in $(sbox_docker_dir), so the Docker networks were not checked. Run it there to see why."
  sbox_capture_lines settings _sbox_compose_network_settings
  for line in "${settings[@]}"; do
    net=${line%% *}
    [[ " ${nets[*]} " == *" ${net} "* ]] || continue
    what=$(_sbox_docker_network_differs "${line}") || continue
    [[ -n "${what}" ]] || continue
    differ+=("${net}")
    [[ " ${what} " != *" ipv6 "* ]] || v6=1
    [[ " ${what} " != *" bridge "* ]] || br=1
  done
  ((${#differ[@]})) || return 0
  if sbox_docker_ipv6; then onoff=on; fi
  if ((v6 && br)); then
    change="IPv6 ${onoff}, bridges named br-<network>"
  elif ((v6)); then
    change="IPv6 ${onoff}"
  else
    change="bridges named br-<network>"
  fi
  log "The Docker networks change (${change}): every running container restarts once; stopped ones stay stopped."
  sbox_dry_run && return 0

  # Everything that can fail without harm comes first: nothing is stopped yet.
  sbox_capture_lines images _sbox_compose_images
  for line in "${images[@]}"; do
    docker image inspect "${line#* }" >/dev/null 2>&1 || missing+=("${line%% *}")
  done
  ((${#missing[@]} == 0)) || sbox_compose pull "${missing[@]}" ||
    die "could not download the images of ${missing[*]}; the Docker networks were left as they are. Run sudo sbox update again later."
  gw_old=$(sbox_docker_gateway) || gw_old=""
  sbox_capture_lines stopped _sbox_docker_stopped_services
  sbox_capture_lines services sbox_compose_query config --services
  for svc in "${services[@]}"; do
    if [[ " ${stopped[*]} " == *" ${svc} "* ]]; then
      stopped_enabled+=("${svc}")
    else
      to_start+=("${svc}")
    fi
  done
  # Containers on these networks that `up` below does not re-create: your own
  # ones, or of a service that is not enabled.
  for net in "${differ[@]}"; do
    sbox_capture_lines attached docker ps -a --filter "network=${net}" \
      --format '{{.Names}}|{{.Label "com.docker.compose.project"}}|{{.Label "com.docker.compose.service"}}|{{.Label "com.docker.compose.oneoff"}}'
    for line in "${attached[@]}"; do
      IFS='|' read -r name project svc oneoff <<<"${line}"
      if [[ "${project}" == "${SBOX_COMPOSE_PROJECT}" && "${oneoff}" != True && " ${services[*]} " == *" ${svc} "* ]]; then
        continue
      fi
      others+=("${net} ${name}")
    done
  done

  # From here on a failure must not leave the apps that ran down: go on, and
  # report it at the end.
  sbox_compose stop || rc=1
  for line in "${others[@]}"; do
    log "${line#* }: detached from ${line%% *} while the network is re-created."
    docker network disconnect -f "${line%% *}" "${line#* }" || rc=1
  done
  for net in "${differ[@]}"; do
    docker network rm "${net}" >/dev/null || rc=1
  done
  sbox_compose up --no-start --force-recreate || rc=1
  ((${#to_start[@]} == 0)) || sbox_compose up -d --no-deps "${to_start[@]}" || rc=1
  for line in "${others[@]}"; do
    if ! docker network connect "${line%% *}" "${line#* }"; then
      warn "could not attach ${line#* } again; run: docker network connect ${line%% *} ${line#* }"
      rc=1
    fi
  done
  sbox_docker_networks_prune
  for line in "${settings[@]}"; do
    net=${line%% *}
    if ! what=$(_sbox_docker_network_differs "${line}"); then
      wrong+=("${net} (missing)")
    elif [[ -n "${what}" ]]; then
      wrong+=("${net} (${what})")
    fi
  done
  # Before any die: a second run finds the networks right and would skip this.
  gw_new=$(sbox_docker_gateway) || gw_new=""
  if [[ -n "${gw_new}" && "${gw_old}" != "${gw_new}" ]] && sbox_marker_installed qbittorrent; then
    log "The network's IPv4 gateway moved (${gw_old:-?} -> ${gw_new}); qBittorrent's bypass for nginx follows."
    sbox_app_sso qbittorrent
  fi
  ((${#wrong[@]} == 0)) || die "these Docker networks are not as the compose file says: ${wrong[*]} (see above)."
  ((rc == 0)) || die "docker compose could not switch the Docker networks cleanly (see above); check: docker compose ps -a"
  sbox_note "Docker networks: ${change}; every container was restarted once${stopped_enabled[*]:+ (left stopped: ${stopped_enabled[*]})}."
}

# Every app container on exactly the networks the compose file names for it
# (docs/apps/network.md). `sbox update` brings the project up with
# --no-recreate, so a container would keep the networks it was created with
# when a release moves its app to another network: such a container is
# re-created here, a running one started again, a stopped one left stopped
# (Compose creates it without starting it). Then unused networks go.
sbox_docker_networks_apply() {
  local app want have state line
  local -a lines=() apps=()
  local -A running=() networks=()
  sbox_capture_lines lines _sbox_compose_service_networks
  for line in "${lines[@]}"; do
    apps+=("${line%% *}")
  done
  if ((${#apps[@]})); then
    while IFS='|' read -r app state have; do
      app=${app#/}
      running[${app}]=${state}
      networks[${app}]=$(tr ' ' '\n' <<<"${have}" | sed '/^$/d' | sort | paste -sd' ')
    done < <(docker inspect --type container -f '{{.Name}}|{{.State.Running}}|{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' "${apps[@]}" 2>/dev/null || true)
  fi
  for line in "${lines[@]}"; do
    app=${line%% *}
    want=${line#* }
    state=${running[${app}]:-}
    [[ -n "${state}" ]] || continue
    have=${networks[${app}]}
    [[ "${have}" != "${want}" ]] || continue
    log "${app}: Docker networks ${have:-none} -> ${want}; re-creating its container (its settings and data stay)."
    sbox_dry_run && continue
    if [[ "${state}" == true ]]; then
      sbox_compose up -d --no-deps --force-recreate "${app}"
    else
      sbox_compose up --no-start --no-deps --force-recreate "${app}"
    fi
  done
  sbox_docker_networks_prune
}

# Prime in the update script itself. Readers often run in process
# substitutions, which inherit the snapshot but cannot set it for siblings.
_SBOX_COMPOSE_CONFIG_JSON=""
_sbox_compose_config_cache_clear() { _SBOX_COMPOSE_CONFIG_JSON=""; }

_sbox_compose_config_prime() {
  _SBOX_COMPOSE_CONFIG_JSON=$(sbox_compose_query config --format json 2>/dev/null || true)
}

_sbox_compose_config_json() {
  if [[ -n "${_SBOX_COMPOSE_CONFIG_JSON}" ]]; then
    printf '%s\n' "${_SBOX_COMPOSE_CONFIG_JSON}"
  else
    sbox_compose_query config --format json 2>/dev/null || true
  fi
}

# "<service> <network> [<network>...]" per enabled service, the Docker names
# of its networks (sbox_<name>) sorted, from the rendered compose file.
_sbox_compose_service_networks() {
  _sbox_compose_config_json | python3 -I -c '
import json, sys
raw = sys.stdin.read()
cfg = json.loads(raw) if raw.strip() else {}
names = {k: (v or {}).get("name", f"sbox_{k}") for k, v in (cfg.get("networks") or {}).items()}
for svc, conf in sorted((cfg.get("services") or {}).items()):
    nets = sorted(names.get(n, f"sbox_{n}") for n in (conf.get("networks") or {"default": None}))
    print(svc, " ".join(nets))
'
}

# Remove the project's networks that no container uses any more, running or
# stopped (an app moved to another network, or every app on it was removed).
# A network a stopped container still names stays: removing it would keep
# that container from starting. Compose creates a network again when an app
# on it starts. Networks of other projects are never touched.
sbox_docker_networks_prune() {
  local net ids
  local -a nets=()
  sbox_capture_lines nets sbox_docker_networks
  for net in "${nets[@]}"; do
    # Any container, stopped ones too (removing their network would keep
    # them from starting); no answer from Docker = keep the network.
    ids=$(docker ps -aq --filter "network=${net}" 2>/dev/null) || continue
    [[ -z "${ids}" ]] || continue
    if sbox_dry_run; then
      log "Would remove the unused Docker network ${net}."
      continue
    fi
    if docker network rm "${net}" >/dev/null 2>&1; then
      log "Removed the unused Docker network ${net}."
    fi
  done
}

# sbox_app_sso <app>: let the app trust nginx's web login. Needs no password
# (migration 0005 runs it). No-op for apps without single sign-on. Where only
# files change (qBittorrent, Syncthing, SFTPGo, qui, NZBGet) a stopped app stays
# stopped.
sbox_app_sso() {
  local app=$1 dir label gw was_stopped=0
  case " ${SBOX_SSO_APPS} " in *" ${app} "*) ;; *) return 0 ;; esac
  label=$(sbox_app_field "${app}" label)
  if sbox_dry_run; then
    log "Would let ${label} trust the web login (single sign-on)."
    return 0
  fi
  dir=$(sbox_docker_dir)
  case "${app}" in
    sftpgo)
      sbox_sftpgo_oidc_setup
      return 0
      ;;
    qui)
      sbox_qui_oidc_setup
      return 0
      ;;
    nzbget)
      # Writes its own note: a stopped, never started NZBGet is not set up.
      sbox_nzbget_setup
      return 0
      ;;
    sonarr | prowlarr)
      local port=8989 ver=v3
      [[ "${app}" == prowlarr ]] && port=9696 ver=v1
      _sbox_wait_url "http://127.0.0.1:${port}/${app}/ping" 180 || _sbox_container_wait_fail "${app}" "${label} did not start (http://127.0.0.1:${port}/${app}/ping)."
      _sbox_wait_file "${dir}/${app}/config.xml" 30 "<ApiKey>" || _sbox_container_wait_fail "${app}" "${label} has no API key yet."
      _sbox_applogin arr-external "http://127.0.0.1:${port}/${app}" "${dir}/${app}/config.xml" "${ver}"
      sbox_compose restart "${app}"
      ;;
    syncthing)
      sbox_syncthing_setup
      ;;
    qbittorrent)
      local conf="${dir}/qbittorrent/qBittorrent/qBittorrent.conf"
      ! _sbox_docker_app_stopped qbittorrent || was_stopped=1
      if ((was_stopped)) && [[ ! -f "${conf}" ]]; then
        # Only a running qBittorrent writes the file; do not wait for it.
        sbox_note "qBittorrent is stopped and has no settings yet. Start it, then run: sudo sbox logins qbittorrent"
        return 0
      fi
      _sbox_wait_file "${conf}" 120 || _sbox_container_wait_fail qbittorrent "qBittorrent did not create ${conf}."
      gw=$(sbox_docker_gateway) || die "could not read the Docker gateway of sbox_default."
      ((was_stopped)) || sbox_compose stop qbittorrent
      _sbox_applogin qbittorrent-bypass "${conf}" "${gw}/32"
      ((was_stopped)) || sbox_compose start qbittorrent
      ;;
  esac
  sbox_note "${label}: no second login; the web login is enough (single sign-on)."
}

# SFTPGo and qui sign their users in through Authelia (OpenID Connect), so they
# need no password of the master user. Authelia's side (the "sftpgo" and "qui"
# clients in /etc/authelia/configuration.yml: redirect URIs of the cookie host,
# secret as a PBKDF2 digest) is rendered by sbox_authelia_render_config. The
# app's side, which holds the plain client secret, lives in files of the master
# user's ~/docker/<app>, never in ~/docker/.env or docker-compose.yml:
#   oidc.env       0600; Compose's env_file (required: false in
#                  docker/compose.d/<app>.yml) for the OIDC settings and
#                  SSL_CERT_FILE; rewritten whole on every refresh
#   ca-bundle.pem  0644; the system CAs plus the certificate nginx serves for
#                  the web host. The app (both are Go programs) fetches
#                  https://<host>/authelia/.well-known/openid-configuration
#                  at start, so it must trust that certificate: Let's Encrypt
#                  through the system CAs, the self-signed placeholder through
#                  the appended file. SSL_CERT_FILE replaces Go's root set.
# The container reaches nginx through extra_hosts (<host>:host-gateway), so a
# Cloudflare proxy, a NAT without hairpinning or a ".local" name do not matter;
# SBOX_AUTHELIA_HOST in ~/docker/.env (a name, no secret) feeds that line.
# Refreshed by the app's install, `sbox logins`, `sbox update`, migrations 0035
# (SFTPGo) and 0049 (qui), `sbox hostname set` and the Let's Encrypt installer
# (new host name and certificate).

# The OIDC settings of oidc.env, for the cookie host $1 and client secret $2.
_sbox_sftpgo_oidc_env() {
  printf 'SFTPGO_HTTPD__BINDINGS__0__OIDC__CLIENT_ID=sftpgo\n'
  printf 'SFTPGO_HTTPD__BINDINGS__0__OIDC__CLIENT_SECRET=%s\n' "$2"
  printf 'SFTPGO_HTTPD__BINDINGS__0__OIDC__CONFIG_URL=https://%s/authelia\n' "$1"
  printf 'SFTPGO_HTTPD__BINDINGS__0__OIDC__REDIRECT_BASE_URL=https://%s\n' "$1"
  printf 'SFTPGO_HTTPD__BINDINGS__0__OIDC__USERNAME_FIELD=preferred_username\n'
  printf 'SFTPGO_HTTPD__BINDINGS__0__OIDC__SCOPES=openid,profile,email\n'
  # Web client: the OpenID button only. The master user's password in
  # sftpgo.db is random and unknown, so the form could not log in anyway.
  printf 'SFTPGO_HTTPD__BINDINGS__0__ENABLED_LOGIN_METHODS=2\n'
  printf 'SSL_CERT_FILE=/var/lib/sftpgo/ca-bundle.pem\n'
}

_sbox_qui_oidc_env() {
  printf 'QUI__OIDC_ENABLED=true\n'
  printf 'QUI__OIDC_ISSUER=https://%s/authelia\n' "$1"
  printf 'QUI__OIDC_CLIENT_ID=qui\n'
  printf 'QUI__OIDC_CLIENT_SECRET=%s\n' "$2"
  printf 'QUI__OIDC_REDIRECT_URL=https://%s/qui/api/auth/oidc/callback\n' "$1"
  # Hides the password form only; qui's API still takes a local password
  # (sbox_qui_oidc_setup replaces it). No QUI__OIDC_ALLOWED_*: Authelia's one
  # user is the master, and nginx asks for the web login on the callback too.
  printf 'QUI__OIDC_DISABLE_BUILT_IN_LOGIN=true\n'
  printf 'SSL_CERT_FILE=/config/ca-bundle.pem\n'
}

# _sbox_oidc_app_refresh <app> <label> <callback path> [web host]: (re)write
# the app's oidc.env and ca-bundle.pem and SBOX_AUTHELIA_HOST for the host, and
# make sure Authelia knows the client for that host (rendering its
# configuration and restarting it when not). Does not touch the container: the
# caller recreates it. Returns 1 (and logs why) when Authelia is not installed,
# 0 otherwise.
_sbox_oidc_app_refresh() {
  local app=$1 label=$2 callback=$3 host=${4:-$(sbox_web_host)}
  local cookie_host user group dir key secret bundle env tmp
  cookie_host=$(sbox_authelia_host "${host}")
  if sbox_dry_run; then
    log "Would write ~/docker/${app}/oidc.env (0600) and ca-bundle.pem for ${cookie_host} and set SBOX_AUTHELIA_HOST."
    return 0
  fi
  if [[ ! -f "${SBOX_AUTHELIA_CONF}" ]]; then
    log "Authelia is not installed yet; ${label}'s OpenID Connect sign-in waits for it."
    return 1
  fi
  sbox_authelia_ensure_secrets
  if ! grep -qF "https://${cookie_host}${callback}" "${SBOX_AUTHELIA_CONF}"; then
    log "Teaching Authelia the ${label} client for ${cookie_host}."
    sbox_authelia_render_config "${host}"
    sbox_systemctl restart authelia.service
    sbox_systemd_running && _sbox_wait_url "http://127.0.0.1:9091/authelia/api/health" 30 || true
  fi
  user=$(master_user)
  group=$(id -gn "${user}")
  dir="$(sbox_docker_dir)/${app}"
  [[ -d "${dir}" && ! -L "${dir}" ]] || die "${dir} is missing; install the ${app} app first."
  key="AUTHELIA_${app^^}_CLIENT_SECRET"
  secret=$(_sbox_authelia_secret_get "${key}")
  [[ -n "${secret}" ]] || die "${SBOX_AUTHELIA_SECRETS} has no ${key}."
  env="${dir}/oidc.env"
  bundle="${dir}/ca-bundle.pem"
  [[ ! -L "${env}" && ! -L "${bundle}" ]] || die "refusing to write ${dir}: oidc.env or ca-bundle.pem is a symlink."
  tmp=$(mktemp "${dir}/.tmp.XXXXXX")
  (
    umask 077
    {
      printf '%s\n' "# sbox-pack: ${label}'s OpenID Connect sign-in through Authelia (Compose env_file of the" \
        "# ${app} service; 0600 because of the client secret). Rewritten by sudo sbox logins," \
        "# sudo sbox update and the Let's Encrypt installer: do not edit."
      "_sbox_${app}_oidc_env" "${cookie_host}" "${secret}"
    } >"${tmp}"
  )
  chown "${user}:${group}" "${tmp}"
  mv -f -- "${tmp}" "${env}"
  tmp=$(mktemp "${dir}/.tmp.XXXXXX")
  {
    cat /etc/ssl/certs/ca-certificates.crt 2>/dev/null || true
    [[ -f "${SBOX_NGINX_SSL}/${host}/fullchain.pem" ]] && cat "${SBOX_NGINX_SSL}/${host}/fullchain.pem"
  } >"${tmp}" || true
  [[ -s "${tmp}" ]] || {
    rm -f -- "${tmp}"
    die "no CA certificates found for ${label} (/etc/ssl/certs/ca-certificates.crt)."
  }
  chmod 0644 "${tmp}"
  chown "${user}:${group}" "${tmp}"
  mv -f -- "${tmp}" "${bundle}"
  sbox_conf_set SBOX_AUTHELIA_HOST "${cookie_host}" "$(sbox_compose_env_file)"
}

# sbox_sftpgo_oidc_refresh [web host], sbox_qui_oidc_refresh [web host]: the
# files above for one app; see _sbox_oidc_app_refresh for the return code.
sbox_sftpgo_oidc_refresh() {
  _sbox_oidc_app_refresh sftpgo SFTPGo /sftpgo/web/oidc/redirect "${1:-}"
}

sbox_qui_oidc_refresh() {
  _sbox_oidc_app_refresh qui qui /qui/api/auth/oidc/callback "${1:-}"
}

# sbox_sftpgo_oidc_setup: the whole SFTPGo sign-in: the files above, the
# master user's record in sftpgo.db (new, or updated with the shares kept),
# the container recreated on the new settings, and a check that SFTPGo came
# up with the OpenID button. SFTPGo exits at start when Authelia's discovery
# document cannot be fetched, hence the check and the logs in the error. A
# stopped SFTPGo gets all of it too, but is not started (so not checked).
sbox_sftpgo_oidc_setup() {
  local user dir url rc=0 page was_stopped=0
  if sbox_dry_run; then
    log "Would set up SFTPGo's OpenID Connect sign-in through Authelia and the master user's record."
    return 0
  fi
  sbox_sftpgo_oidc_refresh || {
    sbox_note "SFTPGo: its OpenID sign-in needs Authelia (the nginx app); sudo sbox logins sftpgo finishes it."
    return 0
  }
  user=$(master_user)
  dir="$(sbox_docker_dir)/sftpgo"
  url="http://127.0.0.1:8089/sftpgo"
  ! _sbox_docker_app_stopped sftpgo || was_stopped=1
  ((was_stopped)) || sbox_compose stop sftpgo
  _sbox_applogin sftpgo-loaddata "${dir}/.load.json" "${user}"
  sbox_compose run --rm --no-deps -T sftpgo sftpgo initprovider \
    --loaddata-from /var/lib/sftpgo/.load.json --loaddata-mode 0 --loaddata-clean >/dev/null 2>&1 || rc=$?
  rm -f -- "${dir}/.load.json"
  ((rc == 0)) || die "SFTPGo initprovider could not create the record of ${user}."
  if ((was_stopped)); then
    sbox_compose up --no-start --no-deps --force-recreate sftpgo
    sbox_note "SFTPGo is stopped and stays stopped; its sign-in through Authelia is set up for its next start."
    return 0
  fi
  sbox_compose up -d --force-recreate sftpgo
  if ! _sbox_wait_url "${url}/static/favicon.png" 120; then
    _sbox_container_wait_fail sftpgo "SFTPGo did not start with the OpenID settings (it needs https://$(sbox_authelia_host)/authelia reachable from the container; see: docker logs sftpgo)."
  fi
  page=$(curl -s --max-time 10 "${url}/web/client/login" || true)
  grep -qi 'oidc' <<<"${page}" || die "SFTPGo's login page has no OpenID button (see: docker logs sftpgo)."
  sbox_note "SFTPGo: sign in with \"Sign in with OpenID\" (Authelia; one click when you are signed in to Authelia already). The master user's SFTPGo password is random and unknown on purpose."
}

# 0 when qui offers the sign-in through the issuer $1 and hides its password
# form. qui answers this only after it has read Authelia's discovery document
# (503 until then; it tries again when asked, at most every 10 s).
_sbox_qui_oidc_ready() {
  curl -s --max-time 5 http://127.0.0.1:10334/qui/api/auth/oidc/config | python3 -I -c '
import json, sys
try:
    c = json.load(sys.stdin)
except ValueError:
    sys.exit(1)
ok = (c.get("enabled") is True and c.get("disableBuiltInLogin") is True and c.get("issuerUrl") == sys.argv[1]
      and str(c.get("authorizationUrl")).startswith(sys.argv[1] + "/api/oidc/authorization?"))
sys.exit(0 if ok else 1)' "$1"
}

# sbox_qui_oidc_setup: the whole qui sign-in: the files above, a random
# password for a local account from before, the container recreated on the new
# settings, and a check that qui offers the sign-in. qui needs no local account
# for it. The old account stays in qui.db with the instances and API keys, but
# its password (the master password of that day) would go on opening qui's API
# to the other containers, whatever `sbox passwd` sets later, so nobody gets to
# know it any more. A stopped qui gets all of it too, but is not started (so
# not checked).
sbox_qui_oidc_setup() {
  local user pw out status=0 was_stopped=0 issuer secs i
  if sbox_dry_run; then
    log "Would set up qui's OpenID Connect sign-in through Authelia."
    return 0
  fi
  sbox_qui_oidc_refresh || {
    sbox_note "qui: its OpenID sign-in needs Authelia (the nginx app); sudo sbox logins qui finishes it."
    return 0
  }
  user=$(master_user)
  ! _sbox_docker_app_stopped qui || was_stopped=1
  ((was_stopped)) || sbox_compose stop qui
  pw=$(openssl rand -hex 32)
  out=$(printf '%s\n%s\n' "${pw}" "${pw}" | sbox_compose run --rm --no-deps -T qui change-password --config-dir /config --username "${user}" 2>&1) || status=$?
  pw=""
  if ((status)); then
    case "${out}" in
      *"database not found"* | *"no user account found"*) ;; # a new qui: no local account, none needed
      *"' not found"*) sbox_note "qui: its local account has another name than ${user}; it stays as it is (qui's page no longer offers its password form)." ;;
      *) warn "qui's old local password could not be replaced: $(tail -n 1 <<<"${out}"). Run sudo sbox logins qui to try again." ;;
    esac
  fi
  if ((was_stopped)); then
    sbox_compose up --no-start --no-deps --force-recreate qui
    sbox_note "qui is stopped and stays stopped; its sign-in through Authelia is set up for its next start."
    return 0
  fi
  sbox_compose up -d --no-deps --force-recreate qui
  issuer="https://$(sbox_authelia_host)/authelia"
  secs=$(_sbox_wait_secs 120)
  for ((i = 0; i < secs; i++)); do
    _sbox_qui_oidc_ready "${issuer}" && break
    sleep 1
  done
  ((i < secs)) || _sbox_container_wait_fail qui "qui does not offer the OpenID sign-in (it needs ${issuer} reachable from the container; see: docker logs qui)."
  sbox_note "qui: sign in with \"OpenID Connect\" (Authelia; one click when you are signed in to Authelia already). Its instances and API keys work as before."
}

# sbox_sonarr_rootfolder [--if-running]: ~/tv (the folder the sonarr app
# creates and mounts at the same path) as Sonarr's root folder, so adding the
# first series needs no trip to Settings > Media Management. Added through
# Sonarr's API with the key from its config.xml, only when missing; root
# folders the user added stay. Runs as the master (applogin.py). Called by
# the sonarr install and by migration 0012; --if-running (the migration): a
# stopped Sonarr or a missing ~/tv only gets a note, so the update goes on.
sbox_sonarr_rootfolder() {
  local dir path rc=0 wait=180 soft=0
  [[ "${1:-}" == --if-running ]] && soft=1 wait=30
  path="$(sbox_master_home)/tv"
  if sbox_dry_run; then
    log "Would add ${path} as Sonarr's root folder."
    return 0
  fi
  dir=$(sbox_docker_dir)
  if [[ -d "${path}" ]] && _sbox_wait_url "http://127.0.0.1:8989/sonarr/ping" "${wait}" &&
    _sbox_wait_file "${dir}/sonarr/config.xml" 30 "<ApiKey>"; then
    _sbox_applogin arr-rootfolder "http://127.0.0.1:8989/sonarr" "${dir}/sonarr/config.xml" v3 "${path}" || rc=$?
  else
    rc=1
  fi
  case "${rc}" in
    0) sbox_note "Sonarr: root folder ${path} is set (Settings > Media Management); new series go there." ;;
    3) log "Sonarr already has the root folder ${path}." ;;
    *)
      ((soft)) || _sbox_container_wait_fail sonarr "could not add ${path} as Sonarr's root folder (is Sonarr running?)."
      sbox_note "Sonarr: ${path} was not added as its root folder (Sonarr not running, or the folder is missing). Add it in Settings > Media Management > Root Folders."
      ;;
  esac
}

# SABnzbd ready as Sonarr's and Prowlarr's download client (host sabnzbd,
# port 8080, categories sonarr and prowlarr), through SABnzbd's API
# (applogin.py sabnzbd-arr): its folders ~/usenet/sabnzbd/{incomplete,complete}
# and the watched folder ~/usenet/sabnzbd/import, only where they are still the
# image's defaults (under /config, which Sonarr cannot see) or sbox-pack's
# earlier ones (~/Downloads/...), "sabnzbd" on its host_whitelist (it answers
# other containers only under a known name; an address is always fine, and
# nginx sends 127.0.0.1:65080), its default categories saved (a fresh SABnzbd
# keeps them in memory only, and Sonarr's Test then says "Category does not
# exist"), and the categories sonarr and prowlarr created when missing (with
# an order number, or SABnzbd never writes them to sabnzbd.ini). Run by the
# sabnzbd app and migrations 0015, 0017, 0018, 0021 and 0047.
sbox_sabnzbd_arr() {
  local dir home rc=0 wait=180 soft=0
  [[ "${1:-}" == --if-running ]] && soft=1 wait=30
  if sbox_dry_run; then
    log "Would make SABnzbd ready for Sonarr and Prowlarr (folders under ~/usenet/sabnzbd, host name sabnzbd, categories sonarr and prowlarr)."
    return 0
  fi
  dir=$(sbox_docker_dir)
  home=$(sbox_master_home)
  sbox_usenet_dirs sabnzbd
  if _sbox_wait_url "http://127.0.0.1:65080/sabnzbd/api?mode=version" "${wait}" &&
    _sbox_wait_file "${dir}/sabnzbd/sabnzbd.ini" 30 "api_key = "; then
    _sbox_applogin sabnzbd-arr "http://127.0.0.1:65080/sabnzbd" "${dir}/sabnzbd/sabnzbd.ini" "${home}" || rc=$?
  else
    rc=1
  fi
  case "${rc}" in
    0) sbox_note "SABnzbd is ready for Sonarr and Prowlarr: folders ~/usenet/sabnzbd/incomplete and ~/usenet/sabnzbd/complete (Sonarr sees them at the same path), watched folder ~/usenet/sabnzbd/import (a folder you chose yourself stays), the name sabnzbd and the categories sonarr and prowlarr." ;;
    3) log "SABnzbd was ready for Sonarr and Prowlarr already (folders, name sabnzbd, categories sonarr and prowlarr)." ;;
    *)
      ((soft)) || _sbox_container_wait_fail sabnzbd "could not make SABnzbd ready for Sonarr and Prowlarr (is SABnzbd running?)."
      sbox_note "SABnzbd: not made ready for Sonarr and Prowlarr (SABnzbd not running). Start it, then run: sudo sbox install sabnzbd --reinstall. By hand: Config > Folders, ${home}/usenet/sabnzbd/incomplete, ${home}/usenet/sabnzbd/complete and ${home}/usenet/sabnzbd/import; Config > Special > host_whitelist, add sabnzbd; Config > Categories, add sonarr and prowlarr."
      ;;
  esac
}

# sbox_app_login <app> [fresh]: the app's login as decided above: single
# sign-on where it can (sbox_app_sso), else the master user and password.
# fresh: right after the first start.
sbox_app_login() {
  local app=$1 pw="" user dir label
  sbox_app_has_login "${app}" || return 0
  label=$(sbox_app_field "${app}" label)
  if ! sbox_app_needs_password "${app}"; then
    sbox_app_sso "${app}"
    return 0
  fi
  if sbox_dry_run; then
    log "Would set the ${label} login to the master user."
    return 0
  fi
  user=$(master_user)
  dir=$(sbox_docker_dir)
  sbox_master_password_get pw
  log "Setting the ${label} login to ${user}."
  case "${app}" in
    qbittorrent)
      local conf="${dir}/qbittorrent/qBittorrent/qBittorrent.conf"
      _sbox_wait_file "${conf}" 120 || _sbox_container_wait_fail qbittorrent "qBittorrent did not create ${conf}."
      sbox_compose stop qbittorrent
      printf '%s\n' "${pw}" | _sbox_applogin qbittorrent-conf "${conf}" "${user}"
      _sbox_applogin qbittorrent-savepath "${conf}" "$(sbox_master_home)/torrents/qbittorrent"
      # A new qBittorrent (install/qbittorrent.sh sets SBOX_QBT_NEW=1):
      # seeding settings sized for this server's RAM, the disks under its
      # downloads and its link speed (applogin.py qbittorrent_seeding_profile).
      if [[ "${SBOX_QBT_NEW:-0}" == 1 ]]; then
        local mem storage link
        mem=$(sbox_mem_total_mib)
        storage=$(sbox_path_storage_type "$(sbox_master_home)/torrents/qbittorrent")
        link=$(sbox_link_speed_mbps)
        _sbox_applogin qbittorrent-seeding "${conf}" --mem-mib "${mem}" --storage "${storage}" --link-mbps "${link}"
        sbox_note "qBittorrent: seeding settings set, sized for this server (${mem} MiB RAM, ${storage^^}, ${link} Mbit/s): Torrent Queueing off, OS page cache with a small disk cache, connection and upload slot limits, files preallocated. Change them in qBittorrent as you like; sbox-pack sets them only on a new install."
      fi
      sbox_compose start qbittorrent
      pw=""
      sbox_note "qBittorrent login for other apps (Sonarr, Prowlarr): ${user} with the master password. qui uses qBittorrent's API key instead (~/step_by_step_guide.txt)."
      sbox_app_sso qbittorrent
      return 0
      ;;
    jellyfin)
      local status=0
      _sbox_wait_url "http://127.0.0.1:8096/jellyfin/System/Info/Public" 300 || _sbox_container_wait_fail jellyfin "Jellyfin did not start."
      printf '%s\n' "${pw}" | _sbox_applogin jellyfin-wizard "http://127.0.0.1:8096/jellyfin" "${user}" || status=$?
      if ((status == 3)); then
        warn "Jellyfin's first-start wizard was already done, so its users are Jellyfin's own (Dashboard > Users). Nothing was changed."
        pw=""
        return 0
      fi
      ((status == 0)) || die "Jellyfin's wizard did not finish."
      ;;
  esac
  pw=""
  sbox_note "${label} login: ${user} with the master password."
}

# After a master password change: Sonarr's or Prowlarr's download clients
# that log in to this server's qBittorrent or rTorrent (host qbittorrent or
# rtorrent on the Compose network) as the master get the new password,
# through the app's API (applogin arr-clients-password; password on stdin).
# Other clients are the user's own and stay as they are.
sbox_arr_clients_password() {
  local app=$1 port ver user dir label out rc=0 pw=""
  case "${app}" in
    sonarr) port=8989 ver=v3 ;;
    prowlarr) port=9696 ver=v1 ;;
    *) die "sbox_arr_clients_password: no such app: ${app}" ;;
  esac
  sbox_marker_installed "${app}" || return 0
  label=$(sbox_app_field "${app}" label)
  if sbox_dry_run; then
    log "Would give ${label}'s qBittorrent and rTorrent download clients the new password."
    return 0
  fi
  user=$(master_user)
  dir=$(sbox_docker_dir)
  if ! _sbox_wait_url "http://127.0.0.1:${port}/${app}/ping" 120; then
    warn "${label} is not running, so its download clients still have the old password. Start it and run sudo sbox passwd ${user} again, or change them in ${label} (Settings > Download Clients)."
    return 1
  fi
  sbox_master_password_get pw
  out=$(printf '%s\n' "${pw}" | _sbox_applogin arr-clients-password "http://127.0.0.1:${port}/${app}" "${dir}/${app}/config.xml" "${ver}" "${user}") || rc=$?
  pw=""
  case "${rc}" in
    0) log "${label}: new password in its download clients: $(paste -sd, <<<"${out}" | sed 's/,/, /g')." ;;
    3) log "${label}: no download client logs in to qBittorrent or rTorrent as ${user}; nothing to change." ;;
    *)
      warn "${label} did not take the new password for its download clients. Change it in ${label} (Settings > Download Clients)."
      return 1
      ;;
  esac
}

# sudo sbox passwd <master>: rotate the master password everywhere sbox-pack
# set it (Linux login via chpasswd, nginx/ruTorrent htpasswd, app logins via
# sbox_app_login, and Sonarr/Prowlarr download clients). SFTPGo and qui sign in
# through Authelia, so they need nothing here. An app that fails does not stop the others; the run
# then ends with an error. The current password again skips the two logins
# and re-applies it to the apps. The password travels on stdin only.
sbox_master_password_change() {
  local user ht pw="" tmp app label
  local -a failed=() manual=()
  user=$(master_user)
  ht="/etc/htpasswd.d/htpasswd.${user}"
  if sbox_dry_run; then
    log "Would set a new password for ${user}: the Linux login, the web login (${ht}) and ruTorrent's copies, then the master logins of the installed apps and Sonarr's/Prowlarr's qBittorrent and rTorrent download clients."
    return 0
  fi
  ask_password pw "New password for ${user}"
  sbox_notes_begin "sbox passwd ${user}"
  if [[ -f "${ht}" ]] && sbox_master_password_ok pw; then
    log "That is the current password of ${user}: the Linux and web logins stay as they are; the apps get it again."
  else
    log "Setting the new password of ${user}: Linux login (SSH, sudo, FTP)."
    # printf is a shell builtin, so the password is not a process argument.
    printf '%s:%s\n' "${user}" "${pw}" | chpasswd || {
      pw=""
      die "chpasswd failed. Nothing was changed."
    }
    if [[ -f "${ht}" ]]; then
      log "Web login: ${ht}."
      tmp=$(mktemp)
      printf '%s\n' "${pw}" | htpasswd -i -B -c "${tmp}" "${user}" >/dev/null 2>&1 || {
        rm -f -- "${tmp}"
        pw=""
        die "htpasswd could not write the web login. The Linux login has the new password already; run sudo sbox passwd ${user} again."
      }
      install -m 0640 -o root -g www-data "${tmp}" "${ht}"
      rm -f -- "${tmp}"
      sbox_rtorrent_passwd_refresh
    fi
    if [[ -f "${SBOX_AUTHELIA_USERS}" ]] || sbox_marker_installed nginx; then
      log "Authelia web login: ${SBOX_AUTHELIA_USERS}."
      sbox_authelia_set_password "${user}" pw
    fi
  fi
  sbox_hold_password pw
  pw=""
  trap 'sbox_shred_password_file || true' EXIT
  for app in ${SBOX_LOGIN_PW_APPS}; do
    sbox_marker_installed "${app}" || continue
    (sbox_app_login "${app}") || failed+=("$(sbox_app_field "${app}" label)")
  done
  for app in sonarr prowlarr; do
    sbox_marker_installed "${app}" || continue
    (sbox_arr_clients_password "${app}") || failed+=("$(sbox_app_field "${app}" label)")
  done
  sbox_shred_password_file || true
  sbox_note "New master password for ${user}: Linux login (SSH, sudo, FTP), web login, and every app that uses the master login. Browsers ask for the new web login on their next page."
  if sbox_marker_installed qui; then
    manual+=("qui: its qBittorrent instance, only if it logs in with user and password instead of the API key (Settings > Instances)")
  fi
  if sbox_marker_installed jellyfin; then
    manual+=("Jellyfin, if its first-start wizard was done before sbox-pack set the login: Dashboard > Users")
  fi
  manual+=("programs elsewhere that log in as ${user}: FTP programs, apps on a phone, Sonarr or Prowlarr on other servers, passwords saved in browsers")
  for label in "${manual[@]}"; do
    sbox_note "Change by hand: ${label}."
  done
  sbox_note "Logins that are open now may stay open until they end: SSH sessions (see them with: who) and sessions in SFTPGo or qui."
  ((${#failed[@]} == 0)) || die "the new password is set, but not in: ${failed[*]} (see the messages above). When that is fixed, run sudo sbox passwd ${user} again with the same password."
}

# An app's nginx locations: nginx/apps/<app>.conf and <app>-*.conf (one
# location per file, e.g. sonarr-api.conf), as file names.
sbox_app_nginx_files() {
  local app=$1 f
  for f in "$(sbox_root)/nginx/apps/${app}.conf" "$(sbox_root)/nginx/apps/${app}"-*.conf; do
    [[ -f "${f}" ]] && printf '%s\n' "${f##*/}"
  done
  return 0
}

# A config file the app reads at its first start (e.g. SABnzbd's url_base),
# installed only while the app has none, as the master user's 0600 file.
# After that the file is the app's: it rewrites it with its own settings.
sbox_master_seed() {
  local src=$1 dest=$2 mode=${3:-0600} user group
  [[ -f "${src}" ]] || die "seed file not found: ${src}"
  if [[ -e "${dest}" || -L "${dest}" ]]; then
    log "Keeping ${dest}."
    return 0
  fi
  user=$(master_user)
  group=$(id -gn "${user}")
  sbox_run install -m "${mode}" -o "${user}" -g "${group}" "${src}" "${dest}"
}

# The shared part of a Docker app's remove script: stop and delete the
# container, drop the profile and the nginx location. ~/docker/<app> goes
# only with purge=1. Data directories (downloads, media) are never deleted.
sbox_docker_app_remove() {
  local app=$1 purge=${2:-0}
  [[ "${app}" =~ ^[a-z][a-z0-9-]*$ ]] || die "bad app id ${app}"
  sbox_require_root "removing ${app}"
  local dir
  dir=$(sbox_docker_dir)
  if [[ -f "${dir}/docker-compose.yml" ]] && command -v docker >/dev/null 2>&1; then
    sbox_compose stop "${app}"
    sbox_compose rm -f "${app}"
  fi
  sbox_compose_profiles_remove "${app}"
  command -v docker >/dev/null 2>&1 && sbox_docker_networks_prune
  local -a confs=()
  local f
  for f in "/etc/nginx/apps/${app}.conf" "/etc/nginx/apps/${app}"-*.conf; do
    [[ -f "${f}" ]] && confs+=("${f}")
  done
  # Its http-level file (sbox_app_nginx_refresh) after the locations that use it.
  [[ -f "/etc/nginx/conf.d/sbox-${app}.conf" ]] && confs+=("/etc/nginx/conf.d/sbox-${app}.conf")
  if ((${#confs[@]})); then
    sbox_run rm -f -- "${confs[@]}"
    sbox_nginx_reload
  fi
  if [[ "${purge}" == 1 ]]; then
    [[ ! -L "${dir}/${app}" ]] || die "refusing to purge ${dir}/${app}: it is a symlink"
    sbox_run rm -rf -- "${dir:?}/${app}"
  fi
}

# Docker app updates, one app at a time (only changed apps are backed up and
# restarted).
#   0. Digest check (sbox_docker_image_states): compares remote vs local digest
#      before pulling, avoiding slow no-op pulls on busy disks.
#   1. docker compose pull: new images are downloaded; containers keep running.
#   2. For each enabled app, the image its container runs is compared with
#      the image the compose file names now (pulled, or changed by a pin in
#      docker-compose.override.yml).
#   3. Only an app with a new image is stopped, its ~/docker/<app> saved as
#      ~/backup/docker/<app>-before-update.7z (7-Zip; one archive per app,
#      replaced only when the new one is complete; 0600, the master's: it
#      holds the app's keys) and started on the new image.
#   4. docker compose up -d for the other running (or not yet created) apps
#      only recreates a container whose settings changed; untouched apps keep
#      running. A full update also removes containers no longer in the file.
# An app the user stopped is never started, on a full update or a targeted
# one: `up --no-start` recreates its container on the new image (after the
# backup) or on changed settings, and leaves it stopped. `up -d` always gets
# app names, and --no-deps, so it cannot start a stopped app that another
# one names in depends_on (docker-compose.override.yml).
# A failed backup leaves that app on its old image (with a warning); the
# other apps update. SBOX_UPDATE_NO_BACKUP=1 (sbox update --no-backup)
# skips the backups. Restore: docker/README.md.

# The enabled apps and the image each should run: "app image" per line.
_sbox_compose_images() {
  _sbox_compose_config_json |
    python3 -I -c 'import json, sys
raw = sys.stdin.read()
cfg = json.loads(raw) if raw.strip() else {}
for name, svc in sorted((cfg.get("services") or {}).items()):
    if svc.get("image"):
        print(name, svc["image"])'
}

# Is there a newer image on the image server? Prints one word:
#   same     the server's digest for the tag is one this host already has
#   new      the server has another image under that tag
#   missing  no local image of that name (a first pull)
#   unknown  the server did not answer (refused, rate limit, no buildx)
# The digest of a tag (the manifest list's, for multi-platform images) is
# what `docker pull` records in the image's RepoDigests, so comparing the
# two needs one small request and writes nothing on this host. A pull of an
# unchanged image asks the same server the same question, but goes through
# containerd, which writes to its database on every pull: slow on a server
# whose disk is busy. Asked as the master user, with the master's Docker
# login (if any), like the pull itself.
sbox_docker_image_state() {
  local image=$1 digests remote user home
  if ! digests=$(docker image inspect -f '{{join .RepoDigests " "}}' "${image}" 2>/dev/null); then
    printf 'missing\n'
    return 0
  fi
  user=$(master_user)
  home=$(sbox_master_home)
  remote=$(cd / && timeout 60 runuser -u "${user}" -- env HOME="${home}" \
    docker buildx imagetools inspect --format '{{json .Manifest}}' "${image}" 2>/dev/null |
    python3 -I -c 'import json, sys; print(json.load(sys.stdin)["digest"])' 2>/dev/null) || remote=""
  if [[ ! "${remote}" =~ ^sha256:[0-9a-f]{64}$ ]]; then
    printf 'unknown\n'
  elif [[ " ${digests} " == *"@${remote} "* ]]; then
    printf 'same\n'
  else
    printf 'new\n'
  fi
}

# "app image state" per enabled app (all, or only the apps named), the
# image servers asked at the same time.
sbox_docker_image_states() {
  local tmp app image f
  tmp=$(mktemp -d)
  while read -r app image; do
    [[ -n "${app}" ]] || continue
    if (($#)) && [[ " $* " != *" ${app} "* ]]; then
      continue
    fi
    (printf '%s %s %s\n' "${app}" "${image}" "$(sbox_docker_image_state "${image}")" >"${tmp}/${app}") &
  done < <(_sbox_compose_images)
  wait
  for f in "${tmp}"/*; do
    [[ -f "${f}" ]] && cat -- "${f}"
  done
  rm -rf -- "${tmp}"
}

# Inspect a snapshot of "app image [state]" rows. Docker still prints the
# objects it found when a missing container or image makes the batch fail.
_sbox_docker_inspect_apps() {
  local -n _images=$1 _ids=$2
  shift 2
  local row app image state id tags digests ref
  local -a targets=() refs=() names=()
  local -A seen=()
  for row in "$@"; do
    read -r app image state <<<"${row}"
    # Only "same" needs a local comparison in the check report.
    [[ -z "${state}" || "${state}" == same ]] || continue
    targets+=("${app}")
    if [[ -z "${seen[${image}]:-}" ]]; then
      refs+=("${image}")
      seen[${image}]=1
    fi
  done
  ((${#targets[@]})) || return 0
  while IFS='|' read -r app id; do
    app=${app#/}
    _images["${app}"]=${id}
  done < <(docker inspect --type container -f '{{.Name}}|{{.Image}}' "${targets[@]}" 2>/dev/null || true)
  while IFS='|' read -r id tags digests; do
    read -ra names <<<"${tags} ${digests}"
    for ref in "${names[@]}"; do
      _ids["${ref}"]=${id}
    done
  done < <(docker image inspect -f '{{.Id}}|{{join .RepoTags " "}}|{{join .RepoDigests " "}}' "${refs[@]}" 2>/dev/null || true)
  # Overrides can use a spelling Docker normalizes (e.g. an omitted :latest).
  for image in "${refs[@]}"; do
    if [[ -z "${_ids["${image}"]:-}" ]]; then
      _ids["${image}"]=$(docker image inspect -f '{{.Id}}' "${image}" 2>/dev/null) || _ids["${image}"]=""
    fi
  done
}

# sbox update --check: which Docker apps have a new image, nothing changed.
sbox_docker_check_report() {
  local app image state note cur id row news=() rows=()
  local -A cur_img=() image_ids=()
  printf 'Docker images (compared with the image servers; nothing is downloaded):\n'
  mapfile -t rows < <(sbox_docker_image_states "$@")
  _sbox_docker_inspect_apps cur_img image_ids "${rows[@]}"
  for row in "${rows[@]}"; do
    read -r app image state <<<"${row}"
    case "${state}" in
      same)
        note="up to date"
        # Pulled before, but the container still runs the older image (an
        # update that stopped half-way): the next update switches it.
        cur=${cur_img[${app}]:-}
        id=${image_ids["${image}"]:-}
        if [[ -n "${cur}" && -n "${id}" && "${cur}" != "${id}" ]]; then
          note="new image downloaded, not running yet"
          news+=("${app}")
        fi
        ;;
      new)
        note="UPDATE available"
        news+=("${app}")
        ;;
      missing) note="not downloaded yet" ;;
      *) note="no answer from the image server (try again later)" ;;
    esac
    printf '  %-14s %-46s %s\n' "${app}" "${image}" "${note}"
  done
  if ((${#rows[@]} == 0)); then
    printf '  no Docker app is enabled\n'
  elif ((${#news[@]})); then
    printf 'Update them all: sudo sbox update    only one: sudo sbox update %s\n' "${news[0]}"
  else
    printf 'Every Docker app runs the newest image.\n'
  fi
}

# Save ~/docker/<app> as ~/backup/docker/<app>-before-update.7z (the app is
# stopped by the caller).
sbox_docker_app_backup() {
  local app=$1 user home dest tmp
  user=$(master_user)
  home=$(sbox_master_home)
  [[ -d "$(sbox_docker_dir)/${app}" ]] || return 0
  dest="${home}/backup/docker/${app}-before-update.7z"
  tmp="${home}/backup/docker/.${app}-before-update.7z.new"
  command -v 7z >/dev/null 2>&1 || pkg_install 7zip >&2 || return 1
  log "Backing up ~/docker/${app} before update..."
  # Run 7z as the master user so symlinks inside ~/docker or ~/backup cannot
  # make root read or overwrite files outside the master user's privileges.
  # -snl stores symbolic links as links instead of dereferencing them:
  # containers like crazymax/rtorrent-rutorrent create symlinks pointing to
  # in-container paths (e.g. /data/...) that are dangling on the host, which
  # would otherwise make 7z exit 1 with errno=2 and block the update.
  # Jellyfin's cache and transcodes are rebuilt by Jellyfin; logs are not needed.
  # shellcheck disable=SC2016 # $1..$4 are expanded by the inner sh as the master user
  if ! runuser -u "${user}" -- sh -c '
    set -eu
    umask 077
    home=$1; app=$2; tmp=$3; dest=$4
    mkdir -p -- "$home/backup/docker"
    chmod 0700 -- "$home/backup" "$home/backup/docker"
    rm -f -- "$tmp"
    cd "$home"
    if ! 7z a -t7z -snl -mx=1 -bd -bso0 -bsp0 \
      -x"!docker/jellyfin/cache" -x"!docker/jellyfin/transcodes" -xr"!logs" -xr"!*.log" \
      "$tmp" "docker/$app"; then
      rm -f -- "$tmp"
      exit 1
    fi
    chmod 0600 -- "$tmp"
    mv -f -- "$tmp" "$dest"
  ' sh "${home}" "${app}" "${tmp}" "${dest}"; then
    return 1
  fi
  log "Saved ~/docker/${app} as ${dest} ($(du -h "${dest}" | cut -f1))."
}

# Steps 2-4 above, after the pull. Prints nothing on stdout.
sbox_docker_update_apps() {
  local app image cur new was_running row rows=() orphans=()
  local -A cur_img=() image_ids=()
  local -a stopped=() same_apps=() same_stopped=() new_apps=() held_apps=() left_stopped=()
  while read -r app image; do
    [[ -n "${app}" ]] || continue
    # sbox update <app>: only the apps named ($@).
    if (($#)) && [[ " $* " != *" ${app} "* ]]; then
      continue
    fi
    rows+=("${app} ${image}")
  done < <(_sbox_compose_images)
  _sbox_docker_inspect_apps cur_img image_ids "${rows[@]}"
  sbox_capture_lines stopped _sbox_docker_stopped_services
  for row in "${rows[@]}"; do
    read -r app image <<<"${row}"
    cur=${cur_img[${app}]:-}
    new=${image_ids["${image}"]:-}
    # An app without a container (never created, removed) counts as running:
    # it is created and started.
    was_running=true
    if [[ " ${stopped[*]} " == *" ${app} "* ]]; then
      was_running=false
      left_stopped+=("${app}")
    fi
    if [[ -z "${cur}" || -z "${new}" || "${cur}" == "${new}" ]]; then
      if [[ "${was_running}" == true ]]; then
        same_apps+=("${app}")
      else
        same_stopped+=("${app}")
      fi
      continue
    fi
    log "${app}: new image (${image})."
    if sbox_dry_run; then
      if [[ "${was_running}" == true ]]; then
        log "Would stop ${app}, save ~/docker/${app} and recreate it on the new image."
      else
        log "Would save ~/docker/${app} and recreate it on the new image without starting it (it is stopped)."
      fi
      new_apps+=("${app}")
      continue
    fi
    sbox_compose stop "${app}"
    if [[ "${SBOX_UPDATE_NO_BACKUP:-0}" != 1 ]] && ! sbox_docker_app_backup "${app}"; then
      warn "Saving ~/docker/${app} failed, so ${app} stays on its old image. Free some space, then: sudo sbox update"
      if [[ "${was_running}" == true ]]; then
        sbox_compose start "${app}"
      fi
      held_apps+=("${app}")
      continue
    fi
    if [[ "${was_running}" == true ]]; then
      sbox_compose up -d --no-deps "${app}"
    else
      sbox_compose up --no-start --no-deps "${app}"
    fi
    new_apps+=("${app}")
  done
  if ! sbox_dry_run; then
    # Fold orphan cleanup into the first settings refresh of a full update.
    # A targeted update must leave the rest of the project alone.
    (($#)) || orphans=(--remove-orphans)
    if ((${#same_apps[@]})); then
      sbox_compose up -d "${orphans[@]}" --no-deps "${same_apps[@]}"
      orphans=()
    fi
    if ((${#same_stopped[@]})); then
      sbox_compose up --no-start "${orphans[@]}" --no-deps "${same_stopped[@]}"
      orphans=()
    fi
    # Neither: only the orphans. --no-recreate keeps an app whose backup
    # failed on its old image, --no-start keeps stopped apps stopped.
    ((${#orphans[@]} == 0)) || sbox_compose up --no-start "${orphans[@]}" --no-recreate
  fi
  # SABnzbd's nginx location follows its version (5.2.0 needs another one,
  # sbox_sabnzbd_nginx_src): switched right after a new image, both ways.
  # Otherwise (no new image this run, but maybe updated by hand before) only
  # a location the user did not edit. In a subshell: a failing nginx -t
  # (die) must not end the update of the other apps.
  if ! sbox_dry_run && sbox_marker_installed sabnzbd; then
    if [[ " ${new_apps[*]} " == *" sabnzbd "* ]]; then
      (sbox_sabnzbd_nginx_sync) >&2 || warn "SABnzbd's nginx location could not be switched for its new version (see above). Try again: sudo sbox update sabnzbd"
    elif (($# == 0)) || [[ " $* " == *" sabnzbd "* ]]; then
      (sbox_sabnzbd_nginx_sync --if-unmodified) >&2 || warn "SABnzbd's nginx location could not be switched for its version (see above). Try again: sudo sbox update sabnzbd"
    fi
  fi
  if ((${#new_apps[@]})); then
    if sbox_dry_run; then
      log "Would update Docker apps: ${new_apps[*]}."
    elif [[ "${SBOX_UPDATE_NO_BACKUP:-0}" == 1 ]]; then
      sbox_note "Updated Docker apps: ${new_apps[*]} (--no-backup: skipped config backups)."
    else
      sbox_note "Updated Docker apps: ${new_apps[*]}. Their settings from before are in ~/backup/docker/<app>-before-update.7z."
    fi
  else
    log "No Docker app has a new image."
  fi
  ((${#left_stopped[@]} == 0)) || log "Stopped before the update, left stopped: ${left_stopped[*]} (start them from the dashboard, or in ~/docker: docker compose start ${left_stopped[*]})."
  ((${#held_apps[@]} == 0)) || sbox_note "Not updated (backup failed): ${held_apps[*]}."
}

