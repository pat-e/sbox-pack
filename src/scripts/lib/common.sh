# shellcheck shell=bash
# Shared library for every sbox-pack script that runs on the server.
# install.sh sources this only after the core tree is on disk. scripts/sbox,
# scripts/bootstrap.sh and the per-app installers source it from the installed
# copy (${SBOX_ROOT:-/opt/sbox-pack}/scripts/lib/common.sh), never from the
# caller's current directory.
# Sourcing defines functions only. It does not install packages or write config.
#
# Table of contents. This file is the entry point and holds the core: messages,
# host checks, config, file tracking, users/passwords/prompts, the app
# registry and markers, release fetch, sbox update, packages, systemd and
# templates, GitHub/rclone helpers and sbox_finish. The topic libraries next
# to it are loaded from the bottom of this file:
#   docker.sh     Compose profiles, Docker apps, app logins/SSO, IPv6/BBR,
#                 Docker networks, image check/backup/update
#   web.sh        Authelia and its OIDC clients, nginx, vsftpd, rTorrent door
#   security.sh   sshd drop-in, nftables firewall, fail2ban
#   dashboard.sh  sbox-dash config/sudoers, step_by_step_guide, rollback_steps
#   hostname.sh   sbox hostname status and rename
#   backup.sh     sbox backup and sbox restore (Docker app folders, ~/website)

[[ -n "${SBOX_COMMON_LOADED:-}" ]] && return 0
SBOX_COMMON_LOADED=1

set -Eeuo pipefail

# GitHub's API, only for third-party programs released there (rclone).
# sbox-pack's own releases come with plain git (sbox_release_tree).
SBOX_GITHUB_API="${SBOX_GITHUB_API:-https://api.github.com}"
# The local copy of the repository (git, root only) and the releases taken
# from it. The repository URL can point at any git server (Forgejo, Gitea,
# GitLab, a bare repository): SBOX_GIT_URL in /etc/sbox-pack/sbox.conf
# (sbox_git_url). install.sh uses the same two paths.
SBOX_GIT_CACHE="${SBOX_GIT_CACHE:-/var/cache/sbox-pack/git}"
SBOX_RELEASE_CACHE="${SBOX_RELEASE_CACHE:-/var/cache/sbox-pack/releases}"
SBOX_CONF="${SBOX_CONF:-/etc/sbox-pack/sbox.conf}"
SBOX_STATE="${SBOX_STATE:-/var/lib/sbox-pack}"
SBOX_MARKERS="${SBOX_MARKERS:-/var/lib/sbox-pack/installed}"
# Written when an install run starts, removed when its sbox_finish succeeded:
# what is left of an interrupted or failed install (see sbox_install_pending_*).
SBOX_INSTALL_PENDING="${SBOX_INSTALL_PENDING:-${SBOX_STATE}/install-pending}"
SBOX_LOG="${SBOX_LOG:-/var/log/sbox-pack/install.log}"
# Where the master password waits during install.sh (tmpfs). Tests point it
# at a scratch directory.
SBOX_RUN_DIR="${SBOX_RUN_DIR:-/run}"

# Minimum length for a password typed into whiptail. Empty is refused as well.
SBOX_PASSWORD_MIN=8

# Seconds apt waits for the dpkg lock instead of failing at once. On a freshly
# booted image apt-daily or unattended-upgrades often holds it for a while.
SBOX_APT_LOCK_TIMEOUT="${SBOX_APT_LOCK_TIMEOUT:-300}"

# Keys an answers file may set. install.sh carries the same list as
# ANSWERS_KEYS, because it parses the file before this library is on disk;
# a test keeps the two equal.
SBOX_ANSWER_KEYS="SBOX_REF SBOX_MASTER SBOX_APPS SBOX_IMPORT SBOX_HOSTNAME SBOX_SSH_PORT SBOX_SSH_CONFIRM SBOX_FW_CONFIRM SBOX_LE_HOSTNAME SBOX_LE_EMAIL SBOX_LE_STAGING SBOX_F2B_IGNORE SBOX_WG_ENDPOINT SBOX_WG_PORT SBOX_WG_SUBNET SBOX_WG_WAN SBOX_TZ SBOX_DOCKER_IPV6 SBOX_REBOOT"

# ---------------------------------------------------------------------------
# Messages. Human text goes to stderr so stdout stays available for data
# (app ids, the master username). The log file receives the same line once
# the installer has created it.
# ---------------------------------------------------------------------------

# A number of seconds as "42 s", "2 min 05 s" or "1 h 03 min" (the runtime
# line of sbox commands and of the first install).
sbox_duration() {
  local s=$1
  if ((s < 60)); then
    printf '%d s\n' "${s}"
  elif ((s < 3600)); then
    printf '%d min %02d s\n' $((s / 60)) $((s % 60))
  else
    printf '%d h %02d min\n' $((s / 3600)) $((s % 3600 / 60))
  fi
}

log() {
  printf '%s\n' "$*" >&2
  if [[ -n "${SBOX_LOG:-}" && -w "${SBOX_LOG}" ]]; then
    printf '%s %s\n' "$(date -Is)" "$*" >>"${SBOX_LOG}" || true
  fi
}

# Errors and warnings stand out in a terminal: an empty line before and
# after, errors bold red, warnings yellow. Only when stderr is a terminal,
# so logs, pipes and tests get the plain line; NO_COLOR (no-color.org) or
# TERM=dumb drops the colour, the empty lines stay.
_sbox_shout() {
  local colour=$1 text=$2
  if [[ -t 2 ]]; then
    if [[ -z "${NO_COLOR:-}" && "${TERM:-dumb}" != dumb ]]; then
      printf '\n\033[%sm%s\033[0m\n\n' "${colour}" "${text}" >&2
    else
      printf '\n%s\n\n' "${text}" >&2
    fi
  else
    printf '%s\n' "${text}" >&2
  fi
}

warn() {
  _sbox_shout '33' "sbox-pack: warning: $*"
  if [[ -n "${SBOX_LOG:-}" && -w "${SBOX_LOG}" ]]; then
    printf '%s warning: %s\n' "$(date -Is)" "$*" >>"${SBOX_LOG}" || true
  fi
}

die() {
  _sbox_shout '1;31' "sbox-pack: $*"
  if [[ -n "${SBOX_LOG:-}" && -w "${SBOX_LOG}" ]]; then
    printf '%s error: %s\n' "$(date -Is)" "$*" >>"${SBOX_LOG}" || true
  fi
  exit 1
}

# Notes: lines the user has to act on or will look up later (an app's
# address, where its first password is, a client setting, the next step).
# sbox_note prints them like log and also appends them to the master user's
# ~/install_log.txt, because the install output scrolls past too fast to
# read. A note never contains a secret, only where to find one.
# sbox_notes_begin writes a dated heading for each run (install, sbox
# install, sbox update). The file is written as the master user (runuser),
# so a link planted in the home cannot make root write anywhere else.
SBOX_NOTES_NAME="install_log.txt"

sbox_notes_file() {
  local user home
  user=$(sbox_conf_get SBOX_MASTER 2>/dev/null) || return 1
  sbox_username_valid "${user}" || return 1
  home=$(getent passwd "${user}" | cut -d: -f6)
  [[ -n "${home}" && -d "${home}" ]] || return 1
  printf '%s/%s\n' "${home}" "${SBOX_NOTES_NAME}"
}

# Lines on stdin, appended to the notes file. Quietly does nothing when it
# cannot (no master user yet, not root, --dry-run): notes are a convenience.
_sbox_notes_write() {
  local f user
  if [[ "$(id -u)" -ne 0 ]] || sbox_dry_run || ! f=$(sbox_notes_file); then
    cat >/dev/null
    return 0
  fi
  user=$(sbox_conf_get SBOX_MASTER)
  # $1 is expanded by that inner sh, not here.
  # shellcheck disable=SC2016
  runuser -u "${user}" -- sh -c 'umask 077; cat >>"$1"' sh "${f}" 2>/dev/null || true
}

sbox_notes_begin() {
  local title=$1 f
  f=$(sbox_notes_file 2>/dev/null) || f=""
  {
    if [[ -n "${f}" && ! -e "${f}" ]]; then
      printf '%s\n' "sbox-pack notes: addresses, first logins and next steps from each install run." \
        "The full log (root only): sudo less /var/log/sbox-pack/install.log"
    fi
    printf '\n== %s · %s (%s) ==\n' "$(date '+%Y-%m-%d %H:%M')" "${title}" "$(sbox_installed_tag)"
  } | _sbox_notes_write
}

sbox_note() {
  log "$*"
  printf -- '- %s\n' "$*" | _sbox_notes_write
}

usage_error() {
  printf 'sbox-pack: %s\n' "$*" >&2
  exit 2
}

sbox_dry_run() {
  [[ "${SBOX_DRY_RUN:-0}" == 1 ]]
}

sbox_noninteractive() {
  [[ "${SBOX_NONINTERACTIVE:-0}" == 1 ]]
}

# Run a command, or print it and return when --dry-run is set.
# Environment assignments go through `env`, because this wrapper execs argv.
sbox_run() {
  log "+ $*"
  if sbox_dry_run; then
    return 0
  fi
  "$@"
}

sbox_require_root() {
  local what=${1:-this command}
  if [[ "$(id -u)" -ne 0 ]]; then
    usage_error "${what} changes the system and needs root. Run it with sudo."
  fi
}

sbox_root() {
  if [[ -n "${SBOX_ROOT:-}" ]]; then
    printf '%s\n' "${SBOX_ROOT}"
  else
    printf '%s\n' /opt/sbox-pack
  fi
}

sbox_trim() {
  local s=$1
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "${s}"
}

# Trim leading and trailing whitespace of the named variable in place (no subshell).
_sbox_trim_var() {
  local -n _sbox_tv=$1
  _sbox_tv="${_sbox_tv#"${_sbox_tv%%[![:space:]]*}"}"
  _sbox_tv="${_sbox_tv%"${_sbox_tv##*[![:space:]]}"}"
}

# ---------------------------------------------------------------------------
# Host checks. install.sh calls these before it writes anything.
# ---------------------------------------------------------------------------

sbox_read_os() {
  local file=${1:-/etc/os-release}
  SBOX_OS_ID=""
  SBOX_OS_VERSION_ID=""
  SBOX_OS_CODENAME=""
  [[ -r "${file}" ]] || die "cannot read ${file}. sbox-pack installs only on Debian 13."
  local line key val
  while IFS= read -r line || [[ -n "${line}" ]]; do
    [[ "${line}" =~ ^[[:space:]]*# ]] && continue
    [[ "${line}" == *=* ]] || continue
    key=${line%%=*}
    val=${line#*=}
    val=${val#\"}
    val=${val%\"}
    case "${key}" in
      ID) SBOX_OS_ID=${val} ;;
      VERSION_ID) SBOX_OS_VERSION_ID=${val} ;;
      VERSION_CODENAME) SBOX_OS_CODENAME=${val} ;;
    esac
  done <"${file}"
}

sbox_assert_supported_os() {
  sbox_read_os
  if [[ "${SBOX_OS_ID}" != debian || "${SBOX_OS_VERSION_ID}" != 13 ]]; then
    die "This machine is ${SBOX_OS_ID:-unknown} ${SBOX_OS_VERSION_ID:-unknown}. sbox-pack installs only on a fresh Debian 13. Nothing was changed."
  fi
  if [[ -n "${SBOX_OS_CODENAME}" && "${SBOX_OS_CODENAME}" != trixie ]]; then
    die "Debian 13 reports codename ${SBOX_OS_CODENAME}, not trixie. Refusing to continue."
  fi
}

sbox_assert_amd64() {
  local arch
  arch=$(dpkg --print-architecture 2>/dev/null || true)
  if [[ -z "${arch}" ]]; then
    case "$(uname -m)" in
      x86_64) arch=amd64 ;;
      *) arch=$(uname -m) ;;
    esac
  fi
  if [[ "${arch}" != amd64 ]]; then
    die "This machine is ${arch}. sbox-pack installs only on amd64. Nothing was changed."
  fi
}

# Another panel means this is not a fresh image. We stop so we cannot
# overwrite its nginx, its users or its packages.
sbox_assert_clean_machine() {
  local -a hits=()
  local lock
  [[ -d /etc/swizzin ]] && hits+=("/etc/swizzin")
  [[ -d /opt/swizzin ]] && hits+=("/opt/swizzin")
  [[ -e /usr/local/bin/swizzin ]] && hits+=("/usr/local/bin/swizzin")
  if [[ -d /install ]]; then
    shopt -s nullglob
    for lock in /install/.*.lock; do
      hits+=("${lock}")
      break
    done
    shopt -u nullglob
  fi
  [[ -d /root/QuickBox || -d /root/quickbox ]] && hits+=("/root/QuickBox")
  [[ -e /etc/quickbox || -e /etc/QuickBox ]] && hits+=("/etc/quickbox")
  if ((${#hits[@]} > 0)); then
    printf 'sbox-pack: found an existing installer or panel:\n' >&2
    printf '  %s\n' "${hits[@]}" >&2
    die "sbox-pack does not remove or migrate existing software. Nothing was changed."
  fi
  if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet nginx 2>/dev/null; then
    local site base foreign=0
    shopt -s nullglob
    local -a sites=(/etc/nginx/sites-enabled/*)
    shopt -u nullglob
    if ((${#sites[@]} == 0)); then
      foreign=1
    fi
    for site in "${sites[@]}"; do
      base=$(basename "${site}")
      if [[ "${base}" != sbox.conf ]]; then
        foreign=1
        hits+=("${site}")
      fi
    done
    if ((foreign)); then
      printf 'sbox-pack: nginx is already running:\n' >&2
      if ((${#hits[@]} > 0)); then
        printf '  %s\n' "${hits[@]}" >&2
      else
        printf '  (no site file under sites-enabled)\n' >&2
      fi
      die "sbox-pack will not take over an existing web server. Nothing was changed."
    fi
  fi
}

# The first Debian archive URI in Debian's own apt sources (deb822
# debian.sources or the one-line sources.list). Other .sources files are
# third-party repositories: download.docker.com/linux/debian or
# packages.microsoft.com/debian would match "debian" but are no Debian mirror.
# debian-security is skipped: it has no dists/trixie, only
# dists/trixie-security, so probing it would report a working mirror as down.
# Pass a directory to read a test copy instead of /etc/apt.
sbox_debian_mirror_uri() {
  local etc=${1:-/etc/apt} f line uri
  shopt -s nullglob
  local -a files=("${etc}/sources.list.d/debian.sources" "${etc}/sources.list")
  shopt -u nullglob
  for f in "${files[@]+"${files[@]}"}"; do
    [[ -f "${f}" ]] || continue
    while IFS= read -r line || [[ -n "${line}" ]]; do
      uri=""
      if [[ "${line}" =~ ^[[:space:]]*URIs:[[:space:]]*(https?://[^[:space:]]+) ]]; then
        uri=${BASH_REMATCH[1]}
      elif [[ "${line}" =~ ^deb[[:space:]]+ ]] && [[ "${line}" =~ (https?://[^[:space:]]+) ]]; then
        # The one-line form may carry [options] before the URI.
        uri=${BASH_REMATCH[1]}
      fi
      [[ -n "${uri}" ]] || continue
      [[ "${uri}" == *debian* ]] || continue
      [[ "${uri}" != *debian-security* && "${uri}" != *security.debian.org* ]] || continue
      printf '%s\n' "${uri%/}"
      return 0
    done <"${f}"
  done
  printf '%s\n' "https://deb.debian.org/debian"
}

# The Debian mirror. Stage 1 has already fetched and checked the release
# with git, so the git server needs no check here. A minimal image may not
# have curl yet: bootstrap installs it, and apt-get update is the mirror
# check until then.
sbox_assert_network() {
  if ! command -v curl >/dev/null 2>&1; then
    warn "curl is not installed yet. Bootstrap installs it; apt-get update checks the mirror."
    return 0
  fi
  local mirror
  mirror=$(sbox_debian_mirror_uri)
  log "Checking the Debian mirror (${mirror})."
  if ! curl -fsSL --connect-timeout 15 --max-time 30 -o /dev/null "${mirror}/dists/trixie/Release"; then
    die "Cannot reach the Debian mirror at ${mirror}. Nothing was changed."
  fi
}

# A release tag looks like v1.2.3, with an optional -rc.1 or +test suffix.
# Branch names (main, develop, feature/x) are refused so a half-finished
# branch cannot be what a server installs.
sbox_ref_valid() {
  local ref=$1
  [[ "${ref}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+([.+-][A-Za-z0-9.]+)?$ ]]
}

# ---------------------------------------------------------------------------
# Config file. /etc/sbox-pack/sbox.conf is KEY=VALUE and is world-readable,
# so this refuses to store anything that looks like a secret.
# ---------------------------------------------------------------------------

sbox_conf_get() {
  local key=$1 file=${2:-${SBOX_CONF}}
  [[ -f "${file}" ]] || return 1
  local line k v
  while IFS= read -r line || [[ -n "${line}" ]]; do
    [[ "${line}" =~ ^[[:space:]]*# ]] && continue
    [[ "${line}" == *=* ]] || continue
    k=${line%%=*}
    v=${line#*=}
    if [[ "${k}" == "${key}" ]]; then
      printf '%s' "${v}"
      return 0
    fi
  done <"${file}"
  return 1
}

sbox_conf_set() {
  local key=$1 value=$2 file=${3:-${SBOX_CONF}}
  [[ "${key}" =~ ^[A-Z][A-Z0-9_]*$ ]] || die "refusing config key ${key}"
  case "${key}" in
    *PASSWORD* | *SECRET* | *TOKEN* | *PRIVATE*)
      die "refusing to store ${key} in ${file}"
      ;;
  esac
  if [[ "${value}" == *$'\n'* ]]; then
    die "config values must be a single line"
  fi
  if sbox_dry_run; then
    log "Would set ${key} in ${file}."
    return 0
  fi
  # Root rewrites files in the master user's home (~/docker/.env). A symlink
  # there could point the rewrite at any file on the system.
  [[ ! -L "${file}" ]] || die "refusing to rewrite ${file}: it is a symlink"
  local dir tmp line k found=0
  dir=$(dirname "${file}")
  # Only create the directory. install -d on an existing one would also
  # reset its mode.
  [[ -d "${dir}" ]] || install -d -m 0755 "${dir}"
  tmp=$(mktemp "${dir}/.tmp.XXXXXX")
  if [[ ! -f "${file}" && "${file}" == "${SBOX_CONF}" ]]; then
    printf '%s\n' "# sbox-pack settings. No passwords." >"${tmp}"
  else
    : >"${tmp}"
    if [[ -f "${file}" ]]; then
    while IFS= read -r line || [[ -n "${line}" ]]; do
      if [[ "${line}" =~ ^([A-Z][A-Z0-9_]*)= ]]; then
        k=${BASH_REMATCH[1]}
        if [[ "${k}" == "${key}" ]]; then
          printf '%s=%s\n' "${key}" "${value}" >>"${tmp}"
          found=1
          continue
        fi
      fi
      printf '%s\n' "${line}" >>"${tmp}"
    done <"${file}"
    fi
  fi
  if ((found == 0)); then
    printf '%s=%s\n' "${key}" "${value}" >>"${tmp}"
  fi
  if [[ -f "${file}" ]]; then
    # The replacement keeps the old file's mode and owner. mktemp made it
    # 0600 and, under sudo, root-owned; ~/docker/.env must stay the master
    # user's file.
    chmod --reference="${file}" "${tmp}"
    if [[ "$(id -u)" -eq 0 ]]; then
      chown --reference="${file}" "${tmp}"
    fi
  else
    chmod 0644 "${tmp}"
  fi
  mv -f "${tmp}" "${file}"
}

# sbox_conf_unset <key> [file]: drop the KEY= line(s), rewritten like
# sbox_conf_set does it (atomic, same mode and owner, never through a link).
sbox_conf_unset() {
  local key=$1 file=${2:-${SBOX_CONF}}
  [[ "${key}" =~ ^[A-Z][A-Z0-9_]*$ ]] || die "refusing config key ${key}"
  if sbox_dry_run; then
    log "Would remove ${key} from ${file}."
    return 0
  fi
  [[ ! -L "${file}" ]] || die "refusing to rewrite ${file}: it is a symlink"
  [[ -f "${file}" ]] || return 0
  local tmp line found=0
  tmp=$(mktemp "$(dirname "${file}")/.tmp.XXXXXX")
  while IFS= read -r line || [[ -n "${line}" ]]; do
    if [[ "${line}" == "${key}="* ]]; then
      found=1
      continue
    fi
    printf '%s\n' "${line}" >>"${tmp}"
  done <"${file}"
  if ((found == 0)); then
    rm -f -- "${tmp}"
    return 0
  fi
  chmod --reference="${file}" "${tmp}"
  if [[ "$(id -u)" -eq 0 ]]; then
    chown --reference="${file}" "${tmp}"
  fi
  mv -f "${tmp}" "${file}"
}

master_user() {
  local name
  if ! name=$(sbox_conf_get SBOX_MASTER); then
    die "no master user in ${SBOX_CONF}. Run install.sh first."
  fi
  sbox_username_valid "${name}" || die "master user name in ${SBOX_CONF} is not valid"
  printf '%s\n' "${name}"
}

sbox_installed_tag() {
  local f
  f="$(sbox_root)/VERSION"
  if [[ -f "${f}" ]]; then
    local tag
    tag=$(head -n 1 "${f}" | tr -d '[:space:]')
    if [[ -n "${tag}" ]]; then
      printf '%s\n' "${tag}"
      return 0
    fi
  fi
  printf '%s\n' local
}

# ---------------------------------------------------------------------------
# Files. sbox-pack installs whole files and keeps no .bak copies next to
# them. Where a file replaces one of Debian's, Debian's original settings
# stay in it as comment lines right above sbox-pack's ("#setting=value").
#
# Hand edits are not lost silently: /var/lib/sbox-pack/files.sha256 records
# the checksum of every file sbox-pack installed. Before it replaces such a
# file, a file that no longer matches (edited by hand) is copied to the
# master user's ~/backup/<date>/<full path> and a notice says how to compare.
# Then the file is overwritten.
# ---------------------------------------------------------------------------

SBOX_FILES_DB="${SBOX_FILES_DB:-/var/lib/sbox-pack/files.sha256}"

# Files that are scratch copies, not installed configuration: the staging
# folder, and renders a caller marks with SBOX_FILE_TRACK=0.
_sbox_file_tracked() {
  [[ "${SBOX_FILE_TRACK:-1}" != 0 ]] || return 1
  case "$1" in
    "${SBOX_PENDING:-/etc/sbox-pack/pending}"/*) return 1 ;;
  esac
  return 0
}

# The recorded checksum of a file, or failure when sbox-pack never installed it.
_sbox_file_recorded() {
  [[ -f "${SBOX_FILES_DB}" ]] || return 1
  awk -v p="$1" '$2 == p { print $1; found = 1 } END { exit !found }' "${SBOX_FILES_DB}"
}

# Record the checksum of a file sbox-pack just installed.
sbox_file_record() {
  local f=$1 sum tmp
  _sbox_file_tracked "${f}" || return 0
  sbox_dry_run && return 0
  [[ -f "${f}" ]] || return 0
  sum=$(sha256sum -- "${f}" | cut -d' ' -f1)
  install -d -m 0755 "$(dirname "${SBOX_FILES_DB}")"
  tmp=$(mktemp "${SBOX_FILES_DB}.XXXXXX")
  if [[ -f "${SBOX_FILES_DB}" ]]; then
    awk -v p="${f}" '$2 != p' "${SBOX_FILES_DB}" >"${tmp}"
  fi
  printf '%s  %s\n' "${sum}" "${f}" >>"${tmp}"
  chmod 0644 "${tmp}"
  mv -f -- "${tmp}" "${SBOX_FILES_DB}"
}

# Forget a file (it was removed, or handed back to its Debian package).
sbox_file_forget() {
  local f=$1 tmp
  [[ -f "${SBOX_FILES_DB}" ]] || return 0
  sbox_dry_run && return 0
  tmp=$(mktemp "${SBOX_FILES_DB}.XXXXXX")
  awk -v p="${f}" '$2 != p' "${SBOX_FILES_DB}" >"${tmp}"
  chmod 0644 "${tmp}"
  mv -f -- "${tmp}" "${SBOX_FILES_DB}"
}

# Call before replacing a file: copies a hand-edited version to ~/backup.
sbox_keep_edits() {
  local f=$1 rec cur user="" home=/root group=root day dest
  [[ -f "${f}" ]] || return 0
  _sbox_file_tracked "${f}" || return 0
  rec=$(_sbox_file_recorded "${f}") || return 0
  cur=$(sha256sum -- "${f}" | cut -d' ' -f1)
  [[ "${cur}" != "${rec}" ]] || return 0
  if user=$(master_user 2>/dev/null) && [[ -n "${user}" ]] && home=$(getent passwd "${user}" | cut -d: -f6) && [[ -d "${home}" ]]; then
    group=$(id -gn "${user}")
  else
    user=root home=/root group=root
  fi
  day=$(date +%Y-%m-%d)
  local d="${SBOX_EDITS_DIR:-${home}/backup}"
  dest="${d}/${day}${f}"
  [[ ! -e "${dest}" ]] || dest="${dest}.$(date +%H%M%S)"
  if sbox_dry_run; then
    log "Would copy your edited ${f} to ${dest} before replacing it."
    return 0
  fi
  # The backup tree belongs to the master user and only they can read it:
  # a config file may hold something private. Write as the master user so a
  # symlink inside ~/backup cannot trick root into overwriting or chowning
  # arbitrary paths.
  [[ ! -L "${d}" ]] || die "refusing ${d}: it is a symlink"
  if [[ "${user}" == root ]]; then
    local sub="${d}/${day}" part parts=()
    install -d -m 0700 -o root -g root "${d}" "${sub}"
    IFS=/ read -ra parts <<<"$(dirname -- "${f#/}")"
    for part in "${parts[@]}"; do
      [[ -n "${part}" && "${part}" != . ]] || continue
      sub="${sub}/${part}"
      [[ ! -L "${sub}" ]] || die "refusing ${sub}: it is a symlink"
      install -d -m 0700 -o root -g root "${sub}"
    done
    [[ ! -L "${dest}" ]] || die "refusing ${dest}: it is a symlink"
    install -m 0600 -o root -g root "${f}" "${dest}"
  else
    # shellcheck disable=SC2016 # $1/$2 are expanded by the inner sh as the master user
    runuser -u "${user}" -- sh -c '
      set -eu
      umask 077
      mkdir -p -- "$1" "$(dirname -- "$2")"
      chmod 0700 -- "$1"
      cat >"$2"
    ' sh "${d}" "${dest}" <"${f}"
  fi
  warn "You had changed ${f}. sbox-pack replaces it with its version; yours is saved as ${dest}. Compare: diff -u ${dest} ${f}"
}

# Hand a file back to its Debian package: the package's own version is
# installed again (dpkg restores a missing conffile with --force-confmiss;
# other package files come back with --reinstall anyway).
sbox_restore_debian_file() {
  local f=$1 pkg=$2
  sbox_keep_edits "${f}"
  sbox_run rm -f -- "${f}"
  sbox_file_forget "${f}"
  sbox_run env DEBIAN_FRONTEND=noninteractive apt-get install --reinstall -y \
    -o "DPkg::Lock::Timeout=${SBOX_APT_LOCK_TIMEOUT}" -o Dpkg::Options::=--force-confmiss "${pkg}"
  log "Debian's ${f} is back (package ${pkg})."
}

# A command in /usr/local/sbin that runs a script of the installed tree: a
# link into /opt/sbox-pack, like sbox and sbox-compose, so sbox update and
# sbox rollback switch it with the tree. (sbox-alert and sbox-f2b-ignore
# were copies until v0.1.24 and stayed at the version of the first install:
# v0.1.12's fix for mdadm's DeviceDisappeared at boot never reached a server
# installed with v0.1.11. Migration 0024 turns the copies into links.)
sbox_link_tool() {
  local name=$1 dest="/usr/local/sbin/$1" target
  target="$(sbox_root)/scripts/${name}"
  [[ -f "${target}" ]] || die "not in this tree: ${target}"
  if [[ -L "${dest}" && "$(readlink -- "${dest}")" == "${target}" ]]; then
    log "Unchanged: ${dest} -> ${target}"
    return 0
  fi
  # A copy someone edited goes to ~/backup first, as for any installed file.
  [[ -L "${dest}" ]] || sbox_keep_edits "${dest}"
  if sbox_dry_run; then
    log "Would link ${dest} to ${target}."
    return 0
  fi
  install -d -m 0755 /usr/local/sbin
  ln -sfn -- "${target}" "${dest}"
  sbox_file_forget "${dest}"
  log "Linked ${dest} -> ${target}."
}

# Install a whole file from the repo. Callers pass a template path. This
# replaces the destination; it does not edit the old file in place.
sbox_install_file() {
  local src=$1 dest=$2 mode=${3:-0644}
  [[ -f "${src}" ]] || die "template not found: ${src}"
  # A scratch copy in the staging folder is not a change yet: the step that
  # applies it (sbox_finish) says what happened, so it is written silently.
  local say=log
  case "${dest}" in "${SBOX_PENDING:-/etc/sbox-pack/pending}"/*) say=: ;; esac
  if [[ -f "${dest}" ]] && cmp -s "${src}" "${dest}"; then
    "${say}" "Unchanged: ${dest}"
    _sbox_file_recorded "${dest}" >/dev/null || sbox_file_record "${dest}"
    return 0
  fi
  sbox_keep_edits "${dest}"
  if sbox_dry_run; then
    "${say}" "Would install ${src} to ${dest}."
    return 0
  fi
  install -D -m "${mode}" -o root -g root "${src}" "${dest}"
  sbox_file_record "${dest}"
  "${say}" "Installed ${dest}."
}

sbox_prepare_log() {
  if sbox_dry_run; then
    log "Would create /var/log/sbox-pack/install.log."
    return 0
  fi
  if getent group adm >/dev/null 2>&1; then
    install -d -m 0750 -o root -g adm /var/log/sbox-pack
  else
    install -d -m 0750 -o root -g root /var/log/sbox-pack
  fi
  touch /var/log/sbox-pack/install.log
  chmod 0640 /var/log/sbox-pack/install.log
  SBOX_LOG=/var/log/sbox-pack/install.log
}

# ---------------------------------------------------------------------------
# Usernames. The master user and FTP-only users share this check.
# ---------------------------------------------------------------------------

sbox_username_valid() {
  [[ "$1" =~ ^[a-z][a-z0-9_-]{0,31}$ ]]
}

# Names that must not become the master user even when the account does not
# exist yet. sboxdash, ftponly and ftp are accounts this project creates later.
sbox_username_reserved() {
  case "$1" in
    root | daemon | bin | sys | sync | games | man | lp | mail | news | uucp | proxy | \
      www-data | backup | list | irc | gnats | nobody | _apt | sshd | sboxdash | ftp | \
      ftponly | docker | sudo | admin | operator | sbox | sbox-pack | messagebus | \
      polkitd | uuidd | systemd-network | systemd-resolve | systemd-timesync | vnstat)
      return 0
      ;;
  esac
  return 1
}

sbox_validate_new_username() {
  local name=$1
  if ! sbox_username_valid "${name}"; then
    die "invalid username ${name}. Use a lowercase letter first, then lowercase letters, digits, _ or -, at most 32 characters."
  fi
  if sbox_username_reserved "${name}"; then
    die "username ${name} is reserved."
  fi
  if getent passwd "${name}" >/dev/null 2>&1; then
    die "user ${name} already exists."
  fi
  if getent group "${name}" >/dev/null 2>&1; then
    die "group ${name} already exists. If an earlier attempt stopped halfway, remove that empty group and run this again."
  fi
}

# An account that already exists can become the master user when it is a
# normal login account: the first user the Debian installer insists on, or
# one a provider image created. Prints why not (one line), or nothing.
# Accepted: uid 1000-59999 (Debian's range for people), a login shell from
# /etc/shells, a home directory it owns, not an FTP-only account.
sbox_master_adopt_problem() {
  local name=$1 uid home shell
  IFS=: read -r _ _ uid _ _ home shell < <(getent passwd "${name}") || {
    printf 'User %s does not exist.\n' "${name}"
    return 0
  }
  if ! sbox_username_valid "${name}" || sbox_username_reserved "${name}"; then
    printf 'The name %s is reserved or not a valid master name.\n' "${name}"
  elif ((uid < 1000 || uid > 59999)); then
    printf 'User %s is a system account (uid %s), not a login user.\n' "${name}" "${uid}"
  elif [[ "${shell}" == */nologin || "${shell}" == */false ]] || ! grep -qxF -- "${shell}" /etc/shells 2>/dev/null; then
    printf 'User %s has no login shell (%s).\n' "${name}" "${shell}"
  elif id -nG "${name}" 2>/dev/null | tr ' ' '\n' | grep -qx ftponly; then
    printf 'User %s is an FTP-only account.\n' "${name}"
  elif [[ ! -d "${home}" || "$(stat -c %U -- "${home}")" != "${name}" ]]; then
    printf 'User %s has no home directory of its own (%s).\n' "${name}" "${home}"
  fi
}

# The master name from an answers file: a new name, or an existing login
# account to take over (with a notice).
sbox_validate_master_name() {
  local name=$1 problem
  if getent passwd "${name}" >/dev/null 2>&1; then
    problem=$(sbox_master_adopt_problem "${name}")
    [[ -z "${problem}" ]] || die "${problem}"
    log "User ${name} already exists. It becomes the master user; its login password is set to the master password."
    return 0
  fi
  sbox_validate_new_username "${name}"
}

# Create the master login, or take over an existing login account (see
# sbox_master_adopt_problem). Debian's %sudo rule asks for a password; this
# function does not write a sudoers file and does not grant NOPASSWD.
# The second argument is the name of a variable that holds the password. It
# becomes the login password in both cases, because the master password is
# also the web login (htpasswd) and the two must be the same.
sbox_create_master_user() {
  local user=$1 adopt=0 problem
  local -n _pw=$2
  if getent passwd "${user}" >/dev/null 2>&1; then
    problem=$(sbox_master_adopt_problem "${user}")
    [[ -z "${problem}" ]] || die "${problem}"
    adopt=1
  else
    sbox_validate_new_username "${user}"
  fi
  if ! getent group sudo >/dev/null 2>&1; then
    die "the sudo group does not exist. Install the sudo package first. sbox-pack will not write a sudoers file."
  fi
  if ! grep -Eq '^[[:space:]]*%sudo[[:space:]]+ALL=\(ALL(:ALL)?\)[[:space:]]+ALL[[:space:]]*$' /etc/sudoers; then
    die "Debian's %sudo rule was not found in /etc/sudoers. sbox-pack will not write a sudoers file for the master user."
  fi
  if grep -Eq '^[[:space:]]*%sudo[[:space:]]+ALL=\(ALL(:ALL)?\)[[:space:]]+NOPASSWD:' /etc/sudoers; then
    die "sudo is already configured with NOPASSWD for %sudo. sbox-pack will not change existing sudo rules."
  fi
  local tag host
  tag=$(sbox_installed_tag)
  host=${SBOX_HOSTNAME:-}
  if [[ -z "${host}" ]]; then
    host=$(hostname -f 2>/dev/null || hostname)
  fi
  if sbox_dry_run; then
    if [[ "${adopt}" == 1 ]]; then
      log "Would use the existing user ${user} as master user, set its password and add it to group sudo (the password prompt stays)."
    else
      log "Would create master user ${user} and add it to group sudo (the password prompt stays)."
    fi
    log "Would write ${SBOX_CONF}."
    return 0
  fi
  if [[ "${adopt}" == 1 ]]; then
    log "Using the existing user ${user} as master user. Its home, files and SSH keys stay as they are."
  elif ! getent passwd 1000 >/dev/null 2>&1 && ! getent group 1000 >/dev/null 2>&1; then
    groupadd --gid 1000 "${user}"
    useradd --uid 1000 --gid "${user}" --create-home --shell /bin/bash "${user}"
  else
    log "uid or gid 1000 is already in use. useradd will pick the next free ids."
    useradd --create-home --shell /bin/bash --user-group "${user}"
  fi
  # printf is a shell builtin, so the password is not a separate process argument.
  printf '%s:%s\n' "${user}" "${_pw}" | chpasswd || die "setting the password for ${user} failed. If the account was created, remove it before retrying."
  usermod -aG sudo "${user}"
  sbox_conf_set SBOX_MASTER "${user}"
  sbox_conf_set SBOX_HOSTNAME "${host}"
  sbox_conf_set SBOX_TAG "${tag}"
  # The repository this install came from (install.sh's SBOX_REPO_URL);
  # sbox update fetches from there.
  sbox_git_url_remember
  if [[ "${adopt}" == 1 ]]; then
    log "${user} is the master user now, in group sudo, with the master password. sudo will ask for it."
  else
    log "Created master user ${user} in group sudo. sudo will ask for the password."
  fi
}

# ---------------------------------------------------------------------------
# Passwords. Never passed as arguments, never logged, never written to
# sbox.conf or an answers file.
#
# install.sh reads the master password once. sbox_hold_password then parks
# it in a 0600 file inside its own 0700 directory under /run (tmpfs) and sets
# SBOX_PASSWORD_HELD=1. From then on ask_password returns that copy, which is
# how an app installer (the nginx app, for htpasswd) gets the same password
# without asking again. Stage 2's EXIT trap removes the file and directory.
# ---------------------------------------------------------------------------

sbox_password_reject_env() {
  if [[ -n "${SBOX_MASTER_PASSWORD:-}" ]]; then
    unset SBOX_MASTER_PASSWORD
    die "SBOX_MASTER_PASSWORD must not be set. Use SBOX_MASTER_PASSWORD_FILE (mode 0600) or type the password into the prompt."
  fi
}

# Read a one-line password file into the variable named by $2. The file must
# not be readable by group or others.
_sbox_password_from_file() {
  local f=$1
  local -n _pf=$2
  local mode perm
  mode=$(stat -c '%a' -- "${f}")
  perm=$((8#${mode}))
  if ((perm & 0077)); then
    die "SBOX_MASTER_PASSWORD_FILE must be mode 0600 or stricter (${f} is ${mode})."
  fi
  local -a lines=()
  mapfile -t lines <"${f}"
  if ((${#lines[@]} != 1)); then
    lines=()
    die "SBOX_MASTER_PASSWORD_FILE must contain exactly one line."
  fi
  _pf=${lines[0]%$'\r'}
  lines=()
}

# The master password, into the variable named by $1. In order: the copy
# install.sh already holds; stdin (--password-stdin); SBOX_MASTER_PASSWORD_FILE
# in non-interactive mode; otherwise the whiptail dialog, typed twice ($2:
# its label, default "Master user password").
ask_password() {
  local -n _out=$1
  local label=${2:-Master user password}
  local xtrace=0
  case $- in
    *x*)
      xtrace=1
      set +x
      ;;
  esac
  sbox_password_reject_env
  if [[ "${SBOX_PASSWORD_HELD:-0}" == 1 && -n "${SBOX_MASTER_PASSWORD_FILE:-}" ]]; then
    _sbox_password_from_file "${SBOX_MASTER_PASSWORD_FILE}" _out
  elif [[ "${SBOX_PASSWORD_STDIN:-0}" == 1 ]]; then
    if [[ -n "${SBOX_MASTER_PASSWORD_FILE:-}" ]]; then
      die "use either --password-stdin or SBOX_MASTER_PASSWORD_FILE, not both."
    fi
    local line=""
    # A last line without a newline still counts.
    IFS= read -r line || [[ -n "${line}" ]] || die "could not read the password from stdin."
    _out=${line%$'\r'}
    line=""
  elif sbox_noninteractive; then
    local f=${SBOX_MASTER_PASSWORD_FILE:-}
    [[ -n "${f}" && -f "${f}" ]] || die "non-interactive mode needs SBOX_MASTER_PASSWORD_FILE, a root-only file with the password on one line. It is not read from the answers file or the command line."
    _sbox_password_from_file "${f}" _out
  else
    local first="" second=""
    first=$(whiptail --title "sbox-pack" --passwordbox "${label} (at least ${SBOX_PASSWORD_MIN} characters)" 10 72 3>&1 1>&2 2>&3) || die "cancelled"
    second=$(whiptail --title "sbox-pack" --passwordbox "Repeat: ${label}" 10 72 3>&1 1>&2 2>&3) || die "cancelled"
    if [[ -z "${first}" || ${#first} -lt ${SBOX_PASSWORD_MIN} ]]; then
      unset first second
      die "password is empty or shorter than ${SBOX_PASSWORD_MIN} characters."
    fi
    if [[ "${first}" != "${second}" ]]; then
      unset first second
      die "the two passwords do not match."
    fi
    _out=${first}
    unset first second
  fi
  if [[ -z "${_out}" || ${#_out} -lt ${SBOX_PASSWORD_MIN} ]]; then
    _out=""
    die "password is empty or shorter than ${SBOX_PASSWORD_MIN} characters."
  fi
  if ((xtrace)); then
    set -x
  fi
}

# Park the password for child install scripts; the caller then clears its
# own variable. The file lives in a fresh 0700 directory, not in
# /run/sbox-pack: that directory holds the status files the dashboard user
# reads, and its mode must not depend on whether an install is running.
# Once held, stdin is no longer a password source (it has been read).
sbox_hold_password() {
  local -n _hold=$1
  if sbox_dry_run || [[ "${SBOX_PASSWORD_HELD:-0}" == 1 ]]; then
    return 0
  fi
  local dir
  dir=$(mktemp -d "${SBOX_RUN_DIR}/sbox-pack-pw.XXXXXX")
  (
    umask 077
    printf '%s\n' "${_hold}" >"${dir}/master"
  )
  SBOX_PW_FILE=${dir}/master
  export SBOX_MASTER_PASSWORD_FILE=${SBOX_PW_FILE}
  export SBOX_PASSWORD_HELD=1
  unset SBOX_PASSWORD_STDIN
}

sbox_shred_password_file() {
  local f=${1:-${SBOX_PW_FILE:-}} dir
  [[ -n "${f}" ]] || return 0
  if [[ -f "${f}" ]]; then
    shred -u -- "${f}" 2>/dev/null || rm -f -- "${f}"
  fi
  dir=$(dirname "${f}")
  if [[ "${dir}" == "${SBOX_RUN_DIR}"/sbox-pack-pw.* && -d "${dir}" ]]; then
    rmdir -- "${dir}" 2>/dev/null || true
  fi
  if [[ "${SBOX_PW_FILE:-}" == "${f}" ]]; then
    unset SBOX_PW_FILE SBOX_PASSWORD_HELD SBOX_MASTER_PASSWORD_FILE
  fi
}

# ---------------------------------------------------------------------------
# Prompts. whiptail reads the terminal; the result is captured on fd 3 so
# the caller's stdout is not mixed with the dialog.
# ---------------------------------------------------------------------------

ask() {
  local -n _out=$1
  local prompt=$2
  local default=${3:-}
  if sbox_noninteractive; then
    die "missing answer: ${prompt}. Non-interactive mode needs it in the environment or the answers file."
  fi
  local reply
  reply=$(whiptail --title "sbox-pack" --inputbox "${prompt}" 12 72 "${default}" 3>&1 1>&2 2>&3) || die "cancelled"
  _out=${reply}
}

# $2: box height for a longer text (default 12 rows).
ask_yesno() {
  local prompt=$1 height=${2:-12}
  if sbox_noninteractive; then
    die "missing yes/no answer: ${prompt}"
  fi
  whiptail --title "sbox-pack" --yesno "${prompt}" "${height}" 72
}

# A message the user has to see before the next dialog. whiptail draws on
# stdout, which callers may capture, so it is pointed at the terminal (stderr).
sbox_msgbox() {
  local text=$1
  if sbox_noninteractive || ! command -v whiptail >/dev/null 2>&1; then
    warn "${text}"
    return 0
  fi
  whiptail --title "sbox-pack" --msgbox "${text}" 12 72 >&2
}

# Rows of the controlling terminal, 24 when unknown. Read from /dev/tty
# because stdout is usually a pipe when a dialog runs.
_sbox_term_rows() {
  local size rows=0
  if size=$(stty size </dev/tty 2>/dev/null) && [[ "${size}" =~ ^([0-9]+)[[:space:]] ]]; then
    rows=${BASH_REMATCH[1]}
  fi
  if ((rows < 12)); then
    rows=24
  fi
  printf '%s\n' "${rows}"
}

# ---------------------------------------------------------------------------
# App registry.
# ---------------------------------------------------------------------------

sbox_apps_load() {
  [[ "${SBOX_APPS_LOADED:-0}" == 1 ]] && return 0
  local file
  file="$(sbox_root)/scripts/apps.conf"
  [[ -f "${file}" ]] || die "app registry not found: ${file}"
  SBOX_APP_ORDER=()
  unset SBOX_APP_LABEL SBOX_APP_TYPE SBOX_APP_NEEDS SBOX_APP_DEFAULT SBOX_APP_TUI SBOX_APP_FILES || true
  declare -gA SBOX_APP_LABEL=()
  declare -gA SBOX_APP_TYPE=()
  declare -gA SBOX_APP_NEEDS=()
  declare -gA SBOX_APP_DEFAULT=()
  declare -gA SBOX_APP_TUI=()
  declare -gA SBOX_APP_FILES=()
  local line lineno=0 id label type needs default tui files
  while IFS= read -r line || [[ -n "${line}" ]]; do
    lineno=$((lineno + 1))
    [[ "${line}" =~ ^[[:space:]]*# ]] && continue
    [[ -z "${line//[[:space:]]/}" ]] && continue
    id=""
    label=""
    type=""
    needs=""
    default=""
    tui=""
    files=""
    IFS='|' read -r id label type needs default tui files <<<"${line}"
    _sbox_trim_var id
    _sbox_trim_var label
    _sbox_trim_var type
    _sbox_trim_var needs
    _sbox_trim_var default
    _sbox_trim_var tui
    _sbox_trim_var files
    [[ "${id}" =~ ^[a-z][a-z0-9-]*$ ]] || die "${file}:${lineno}: bad app id"
    [[ -n "${label}" ]] || die "${file}:${lineno}: missing label"
    [[ "${type}" == bare || "${type}" == docker ]] || die "${file}:${lineno}: type must be bare or docker"
    [[ "${default}" == on || "${default}" == off ]] || die "${file}:${lineno}: default must be on or off"
    [[ "${tui}" == yes || "${tui}" == no ]] || die "${file}:${lineno}: tui must be yes or no"
    if [[ -n "${SBOX_APP_TYPE[${id}]+x}" ]]; then
      die "${file}:${lineno}: duplicate app ${id}"
    fi
    SBOX_APP_ORDER+=("${id}")
    SBOX_APP_LABEL[${id}]=${label}
    SBOX_APP_TYPE[${id}]=${type}
    SBOX_APP_NEEDS[${id}]=${needs}
    SBOX_APP_DEFAULT[${id}]=${default}
    SBOX_APP_TUI[${id}]=${tui}
    SBOX_APP_FILES[${id}]=${files}
  done <"${file}"
  local app need
  for app in "${SBOX_APP_ORDER[@]}"; do
    needs=${SBOX_APP_NEEDS[${app}]}
    [[ "${needs}" == "-" || -z "${needs}" ]] && continue
    local -a need_ids=()
    IFS=',' read -r -a need_ids <<<"${needs}"
    for need in "${need_ids[@]}"; do
      _sbox_trim_var need
      [[ -n "${need}" ]] || continue
      [[ -n "${SBOX_APP_TYPE[${need}]+x}" ]] || die "app ${app} needs unknown app ${need}"
    done
  done
  SBOX_APPS_LOADED=1
}

sbox_app_known() {
  sbox_apps_load
  [[ -n "${SBOX_APP_TYPE[${1}]+x}" ]]
}

sbox_app_field() {
  local id=$1 field=$2
  sbox_apps_load
  sbox_app_known "${id}" || die "unknown app: ${id}"
  case "${field}" in
    label) printf '%s\n' "${SBOX_APP_LABEL[${id}]}" ;;
    type) printf '%s\n' "${SBOX_APP_TYPE[${id}]}" ;;
    needs) printf '%s\n' "${SBOX_APP_NEEDS[${id}]}" ;;
    default) printf '%s\n' "${SBOX_APP_DEFAULT[${id}]}" ;;
    tui) printf '%s\n' "${SBOX_APP_TUI[${id}]}" ;;
    files) printf '%s\n' "${SBOX_APP_FILES[${id}]}" ;;
    *) die "unknown app field ${field}" ;;
  esac
}

# Print one needed app id per line. "-" and empty mean no needs.
sbox_app_needs() {
  local id=$1 raw
  sbox_apps_load
  sbox_app_known "${id}" || die "unknown app: ${id}"
  raw=${SBOX_APP_NEEDS[${id}]}
  [[ "${raw}" == "-" || -z "${raw}" ]] && return 0
  local -a parts=()
  local part
  IFS=',' read -r -a parts <<<"${raw}"
  for part in "${parts[@]}"; do
    _sbox_trim_var part
    [[ -n "${part}" ]] || continue
    printf '%s\n' "${part}"
  done
}

sbox_app_files() {
  local id=$1 raw
  sbox_apps_load
  sbox_app_known "${id}" || die "unknown app: ${id}"
  raw=${SBOX_APP_FILES[${id}]}
  [[ "${raw}" == "-" || -z "${raw}" ]] && return 0
  local -a parts=()
  local part
  IFS=',' read -r -a parts <<<"${raw}"
  for part in "${parts[@]}"; do
    _sbox_trim_var part
    [[ -n "${part}" ]] || continue
    sbox_assert_relpath "${part}"
    printf '%s\n' "${part}"
  done
}

sbox_assert_relpath() {
  local rel=$1
  # @ is allowed for systemd template units (rtorrent@.service).
  [[ "${rel}" =~ ^[A-Za-z0-9._@/-]+$ ]] || die "refusing path ${rel}"
  [[ "${rel}" == /* ]] && die "refusing absolute path ${rel}"
  if [[ "${rel}" == .. || "${rel}" == ../* || "${rel}" == */.. || "${rel}" == */../* ]]; then
    die "refusing path ${rel}"
  fi
}

# Selected ids plus everything they need, plus base. Earlier registry lines
# win the tie-break, and a dependency is always printed before the app that
# needs it.
sbox_apps_resolve() {
  sbox_apps_load
  local -A want=()
  local id
  _sbox_want base want
  for id in "$@"; do
    sbox_app_known "${id}" || die "unknown app: ${id}"
    _sbox_want "${id}" want
  done
  # seen and stack are nameref targets of _sbox_visit. Their names are the use.
  # shellcheck disable=SC2034
  local -A seen=() stack=()
  local -a result=()
  for id in "${SBOX_APP_ORDER[@]}"; do
    [[ -n "${want[${id}]+x}" ]] || continue
    _sbox_visit "${id}" seen stack result want
  done
  if ((${#result[@]})); then
    printf '%s\n' "${result[@]}"
  fi
}

_sbox_want() {
  local id=$1
  local -n _want=$2
  [[ -n "${_want[${id}]+x}" ]] && return 0
  sbox_app_known "${id}" || die "unknown app: ${id}"
  # ${id} is an associative-array key. Without the $, the key would be the literal "id".
  # shellcheck disable=SC2004
  _want[${id}]=1
  local need
  while IFS= read -r need; do
    [[ -z "${need}" ]] && continue
    # Pass the caller's array name. Passing the local nameref would loop it.
    _sbox_want "${need}" "$2"
  done < <(sbox_app_needs "${id}")
}

_sbox_visit() {
  local id=$1
  local -n _seen=$2
  local -n _stack=$3
  local -n _result=$4
  local -n _keep=$5
  [[ -n "${_seen[${id}]+x}" ]] && return 0
  if [[ -n "${_stack[${id}]+x}" ]]; then
    die "dependency cycle involving ${id}"
  fi
  # ${id} is an associative-array key, not an arithmetic expression.
  # shellcheck disable=SC2004
  _stack[${id}]=1
  local need
  while IFS= read -r need; do
    [[ -z "${need}" ]] && continue
    [[ -n "${_keep[${need}]+x}" ]] || die "internal: ${need} was not collected for ${id}"
    _sbox_visit "${need}" "$2" "$3" "$4" "$5"
  done < <(sbox_app_needs "${id}")
  unset "_stack[${id}]"
  # ${id} is an associative-array key, not an arithmetic expression.
  # shellcheck disable=SC2004
  _seen[${id}]=1
  _result+=("${id}")
}

sbox_split_apps() {
  local raw=$1
  raw=${raw//,/ }
  local -a ids=()
  local id
  read -r -a ids <<<"${raw}"
  for id in "${ids[@]}"; do
    [[ -n "${id}" ]] || continue
    sbox_app_known "${id}" || die "unknown app: ${id}"
    printf '%s\n' "${id}"
  done
}

# mode is "first" (registry defaults) or "manage" (only installed apps ticked).
ask_checklist() {
  local mode=${1:-first}
  command -v whiptail >/dev/null 2>&1 || die "whiptail is not installed. install.sh installs it during bootstrap, before the checklist."
  sbox_apps_load
  local -a args=()
  local id label state count=0
  for id in "${SBOX_APP_ORDER[@]}"; do
    [[ "${SBOX_APP_TUI[${id}]}" == yes ]] || continue
    label=${SBOX_APP_LABEL[${id}]}
    if [[ "${mode}" == manage ]]; then
      if sbox_marker_installed "${id}"; then
        state=on
      else
        state=off
      fi
    else
      if sbox_marker_installed "${id}"; then
        state=on
      else
        state=${SBOX_APP_DEFAULT[${id}]}
      fi
    fi
    args+=("${id}" "${label}" "${state}")
    count=$((count + 1))
  done
  ((count > 0)) || die "the app registry has no checklist entries"
  # Fit the terminal (a provider's web console is often 80x25). whiptail
  # scrolls the list when it has more rows than fit.
  local rows height list_height
  rows=$(_sbox_term_rows)
  height=$((count + 8))
  if ((height > rows - 1)); then
    height=$((rows - 1))
  fi
  list_height=$((height - 8))
  if ((list_height < 3)); then
    list_height=3
  fi
  local raw
  raw=$(whiptail --title "sbox-pack" --checklist "Space toggles an app. Enter confirms." "${height}" 78 "${list_height}" "${args[@]}" 3>&1 1>&2 2>&3) || die "cancelled"
  local token rest=${raw}
  while [[ "${rest}" =~ \"([a-z][a-z0-9-]*)\" ]]; do
    token=${BASH_REMATCH[1]}
    sbox_app_known "${token}" || die "unexpected checklist entry ${token}"
    printf '%s\n' "${token}"
    rest=${rest#*"\"${token}\""}
  done
}

# ---------------------------------------------------------------------------
# Markers. Written only after a successful install, removed only after a
# successful remove. The content is the tag and the date, never a secret.
# ---------------------------------------------------------------------------

sbox_marker_file() {
  printf '%s/%s\n' "${SBOX_MARKERS}" "$1"
}

sbox_marker_installed() {
  [[ -f "${SBOX_MARKERS}/$1" ]]
}

sbox_marker_write() {
  local app=$1
  local tag
  tag=$(sbox_installed_tag)
  sbox_app_known "${app}" || die "unknown app: ${app}"
  if sbox_dry_run; then
    log "Would mark ${app} installed."
    return 0
  fi
  install -d -m 0755 "${SBOX_MARKERS}"
  local tmp
  tmp=$(mktemp "${SBOX_MARKERS}/.tmp.XXXXXX")
  printf 'tag=%s\ndate=%s\n' "${tag}" "$(date -Is)" >"${tmp}"
  chmod 0644 "${tmp}"
  mv -f "${tmp}" "$(sbox_marker_file "${app}")"
  log "Marked ${app} installed."
}

sbox_marker_remove() {
  local f
  f=$(sbox_marker_file "$1")
  if sbox_dry_run; then
    log "Would remove marker ${f}."
    return 0
  fi
  rm -f -- "${f}"
}

sbox_markers_list() {
  [[ -d "${SBOX_MARKERS}" ]] || return 0
  local f base
  for f in "${SBOX_MARKERS}"/*; do
    [[ -f "${f}" ]] || continue
    base=${f##*/}
    [[ "${base}" == .* ]] && continue
    printf '%s\n' "${base}"
  done
}

# ---------------------------------------------------------------------------
# Fetch. A release install takes an app's files from the installed tag
# (the checked git export, sbox_release_tree) and checks each against that
# tag's SHA256SUMS. A --local tree (VERSION is "local") already holds every
# file of the checkout and is not checked: it is by definition not a
# release, and the checkout has no SHA256SUMS.
# ---------------------------------------------------------------------------

sbox_tree_is_local() {
  [[ "$(sbox_installed_tag)" == local || "${SBOX_LOCAL:-0}" == 1 ]]
}

# The git repository releases come from: SBOX_GIT_URL from the environment
# (install.sh hands its SBOX_REPO_URL over this way; tests), then the
# SBOX_GIT_URL line in /etc/sbox-pack/sbox.conf (changing that one line
# moves a server to another git server), then the URL the installed release
# was made for (its REPOSITORY file, written by release.sh from install.sh's
# SBOX_REPO_URL). sbox-pack itself names no server anywhere else.
sbox_git_url() {
  local url=${SBOX_GIT_URL:-} file
  [[ -n "${url}" ]] || url=$(sbox_conf_get SBOX_GIT_URL 2>/dev/null || true)
  if [[ -z "${url}" ]]; then
    file="$(sbox_root)/REPOSITORY"
    [[ -f "${file}" ]] && url=$(head -n 1 "${file}" | tr -d '[:space:]')
  fi
  [[ -n "${url}" ]] || die "no git repository is known for sbox-pack releases. Add SBOX_GIT_URL=<URL of the repository> to ${SBOX_CONF}."
  printf '%s\n' "${url}"
}

# A server installed before the repository URL was saved (up to v0.1.33)
# gets it written once (migration 0027, sbox update, stage 2), so the
# sbox.conf line is the one place that names the server.
sbox_git_url_remember() {
  local url
  sbox_conf_get SBOX_GIT_URL >/dev/null 2>&1 && return 0
  url=$(sbox_git_url)
  if sbox_dry_run; then
    log "Would save SBOX_GIT_URL=${url} in ${SBOX_CONF}."
    return 0
  fi
  sbox_conf_set SBOX_GIT_URL "${url}"
  log "Saved SBOX_GIT_URL=${url} in ${SBOX_CONF}; sbox update fetches from there."
}

# Stop with what git said, the URL and the tag. No fallback to another
# server or another way of downloading: a release comes whole and checked
# from the configured repository, or not at all.
# $1 = what failed, $2 = URL, $3 = tag, $4 = git's output (a file, removed),
# $5 = fetch (git could not get the tag) or check (the tag came but is not
# a whole, unchanged release).
_sbox_git_fail() {
  local what=$1 url=$2 tag=$3 out=${4:-} kind=${5:-fetch}
  {
    printf 'sbox-pack: %s\n' "${what}"
    printf '  repository: %s (SBOX_GIT_URL in %s)\n' "${url}" "${SBOX_CONF}"
    printf '  tag:        %s\n' "${tag}"
    if [[ -n "${out}" && -s "${out}" ]]; then
      printf '  git said:\n'
      sed 's/^/    /' "${out}"
    fi
  } >&2
  [[ -z "${out}" ]] || rm -f -- "${out}"
  if [[ "${kind}" == check ]]; then
    die "This repository's copy of ${tag} is not a whole, unchanged sbox-pack release. Nothing was changed."
  fi
  die "Nothing was changed. Check that the repository is reachable and carries the release tags."
}

# Release files come from a local git copy so any git server works and
# updates transfer only changes. Tag $1 is fetched into /var/cache/sbox-pack/git
# (shallow, or full on a dumb HTTP server) and exported to
# /var/cache/sbox-pack/releases/<tag>. The export is accepted only when all
# checks pass (matching install.sh's export_checked_tree):
#   - the tag was fetched as refs/tags/<tag>, without links or submodules;
#   - its install.sh is pinned to the tag, and the hash of its SHA256SUMS
#     equals that pin;
#   - every file matches SHA256SUMS, and nothing but install.sh and
#     SHA256SUMS is left unlisted;
#   - VERSION names the tag.
# Callers still check each file they take. Prints the directory; any
# failure stops with the URL, the tag and the reason (no fallback).
sbox_release_tree() {
  local tag=$1 dir tmp tree url out bad="" actual pin_ref pin_sums
  sbox_ref_valid "${tag}" || die "not a release tag: ${tag}"
  dir="${SBOX_RELEASE_CACHE}/${tag}"
  if [[ -f "${dir}/.complete" ]]; then
    printf '%s\n' "${dir}"
    return 0
  fi
  if [[ "$(id -u)" -ne 0 && ! -w "$(dirname "${SBOX_RELEASE_CACHE}")" ]]; then
    die "the files of ${tag} are not in ${SBOX_RELEASE_CACHE} yet; fetching them needs root (sudo)."
  fi
  if ! command -v git >/dev/null 2>&1; then
    sbox_dry_run && die "git is not installed, and a dry run installs no packages. Run: sudo apt-get install git"
    pkg_install git >&2
  fi
  url=$(sbox_git_url)
  local -a git=(git --git-dir="${SBOX_GIT_CACHE}")
  install -d -m 0700 "$(dirname "${SBOX_RELEASE_CACHE}")" "${SBOX_RELEASE_CACHE}"
  if [[ ! -f "${SBOX_GIT_CACHE}/HEAD" ]]; then
    git init --quiet --bare "${SBOX_GIT_CACHE}" >/dev/null
    chmod 0700 "${SBOX_GIT_CACHE}"
  fi
  out=$(mktemp)
  log "Fetching ${tag} with git (${url})."
  if ! GIT_TERMINAL_PROMPT=0 "${git[@]}" fetch --quiet --depth 1 --no-tags "${url}" "+refs/tags/${tag}:refs/tags/${tag}" 2>"${out}" &&
    ! GIT_TERMINAL_PROMPT=0 "${git[@]}" fetch --quiet --no-tags "${url}" "+refs/tags/${tag}:refs/tags/${tag}" 2>>"${out}"; then
    _sbox_git_fail "git could not fetch the release tag ${tag}." "${url}" "${tag}" "${out}"
  fi
  rm -f -- "${out}"
  "${git[@]}" rev-parse --quiet --verify "refs/tags/${tag}^{commit}" >/dev/null ||
    _sbox_git_fail "the fetched tag ${tag} is not in the local copy." "${url}" "${tag}"
  if "${git[@]}" ls-tree -r "refs/tags/${tag}" | awk '$1 == "120000" || $1 == "160000" { found = 1 } END { exit !found }'; then
    _sbox_git_fail "${tag} contains a symbolic link or a submodule; sbox-pack releases have neither." "${url}" "${tag}" "" check
  fi
  rm -rf -- "${dir}"
  tmp=$(mktemp -d "${SBOX_RELEASE_CACHE}/.new.XXXXXX")
  tree="${tmp}/tree"
  mkdir "${tree}"
  if ! "${git[@]}" archive "refs/tags/${tag}" | tar -x -C "${tree}" --no-same-owner --no-same-permissions; then
    rm -rf -- "${tmp}"
    _sbox_git_fail "git archive of ${tag} failed." "${url}" "${tag}"
  fi
  if [[ ! -f "${tree}/SHA256SUMS" || ! -f "${tree}/install.sh" ]]; then
    bad="${tag} has no SHA256SUMS or no install.sh at its top; it is not an sbox-pack release."
  else
    actual=$(sha256sum "${tree}/SHA256SUMS" | awk '{ print $1 }')
    pin_ref=$(sed -n 's/^SBOX_REF_PINNED="\(.*\)"$/\1/p' "${tree}/install.sh")
    pin_sums=$(sed -n 's/^SBOX_SUMS_PINNED="\(.*\)"$/\1/p' "${tree}/install.sh")
    if [[ "${pin_ref}" != "${tag}" || ! "${pin_sums}" =~ ^[0-9a-fA-F]{64}$ ]]; then
      bad="the install.sh of ${tag} is not pinned to ${tag} (it says '${pin_ref}')."
    elif [[ "${actual,,}" != "${pin_sums,,}" ]]; then
      bad="SHA256SUMS of ${tag} does not match the pin in its install.sh."
    elif ! (cd "${tree}" && sha256sum --quiet --strict -c SHA256SUMS) >"${tmp}/check" 2>&1; then
      bad="files of ${tag} do not match its SHA256SUMS: $(head -n 5 "${tmp}/check" | tr '\n' ' ')"
    else
      (cd "${tree}" && find . -type f ! -path ./install.sh ! -path ./SHA256SUMS -printf '%P\n' | sort) >"${tmp}/files"
      awk '{ p = $2; sub(/^\*/, "", p); print p }' "${tree}/SHA256SUMS" | sort >"${tmp}/listed"
      if ! cmp -s "${tmp}/files" "${tmp}/listed"; then
        bad="${tag} holds files SHA256SUMS does not list (or lacks listed ones): $(comm -3 "${tmp}/files" "${tmp}/listed" | head -n 5 | tr -s '\t\n' '  ')"
      elif [[ "$(head -n 1 "${tree}/VERSION" 2>/dev/null | tr -d '[:space:]')" != "${tag}" ]]; then
        bad="VERSION of ${tag} does not say ${tag}."
      fi
    fi
  fi
  if [[ -n "${bad}" ]]; then
    rm -rf -- "${tmp}"
    _sbox_git_fail "${bad}" "${url}" "${tag}" "" check
  fi
  touch "${tree}/.complete"
  mv -- "${tree}" "${dir}"
  rm -rf -- "${tmp}"
  printf '%s\n' "${dir}"
}

# Keep the exported trees (and the git tags) of the installed and the
# previous release only.
sbox_release_cache_prune() {
  local keep_a keep_b d t announced=0 pruned=0
  [[ -d "${SBOX_RELEASE_CACHE}" ]] || return 0
  keep_a=$(sbox_installed_tag)
  keep_b=$(head -n 1 "$(sbox_root).prev/VERSION" 2>/dev/null | tr -d '[:space:]' || true)
  for d in "${SBOX_RELEASE_CACHE}"/v* "${SBOX_RELEASE_CACHE}"/.new.*; do
    [[ -e "${d}" ]] || continue
    case "$(basename "${d}")" in
      "${keep_a}" | "${keep_b}") ;;
      *)
        ((announced)) || log "Cleaning up old release cache..."
        announced=1
        rm -rf -- "${d}"
        ;;
    esac
  done
  if [[ -f "${SBOX_GIT_CACHE}/HEAD" ]] && command -v git >/dev/null 2>&1; then
    while IFS= read -r t; do
      [[ "${t}" == "${keep_a}" || "${t}" == "${keep_b}" ]] && continue
      ((announced)) || log "Cleaning up old release cache..."
      announced=1
      if git --git-dir="${SBOX_GIT_CACHE}" tag -d "${t}" >/dev/null 2>&1; then
        pruned=1
      fi
    done < <(git --git-dir="${SBOX_GIT_CACHE}" tag -l)
    # Only deleting a tag can make cached Git objects unreachable.
    if ((pruned)); then
      git --git-dir="${SBOX_GIT_CACHE}" gc --quiet --prune=now >/dev/null 2>&1 || true
    fi
  fi
}

# File $3 (relative path) of release $1 into $2, from the checked export.
# Not checked here: callers check it against SHA256SUMS.
_sbox_release_file() {
  local tag=$1 dest=$2 rel=$3 cache
  # Only a missing folder is created: install -d also resets the mode of an
  # existing one, and dest may be a mktemp file, whose folder is /tmp
  # (rc.18 to rc.26 left /tmp at 0755 that way, so apt's _apt user could
  # no longer write there).
  [[ -d "$(dirname "${dest}")" ]] || install -d -m 0755 "$(dirname "${dest}")"
  cache=$(sbox_release_tree "${tag}") || exit 1
  [[ -f "${cache}/${rel}" && ! -L "${cache}/${rel}" ]] || die "release ${tag} has no file ${rel}."
  cp -- "${cache}/${rel}" "${dest}"
}

sbox_fetch() {
  local rel=$1
  sbox_assert_relpath "${rel}"
  local dest root tag
  root=$(sbox_root)
  dest="${root}/${rel}"
  tag=$(sbox_installed_tag)
  if sbox_tree_is_local; then
    [[ -f "${dest}" ]] || die "the local tree is missing ${rel}. From the checkout run: sudo ./install.sh --local"
    return 0
  fi
  sbox_ref_valid "${tag}" || die "installed VERSION is not a release tag: ${tag}"
  local tmp
  tmp=$(mktemp)
  _sbox_release_file "${tag}" "${tmp}" "${rel}" || {
    rm -f "${tmp}"
    exit 1
  }
  if ! sbox_verify_sha256 "${rel}" "${tmp}" "${root}/SHA256SUMS"; then
    rm -f -- "${tmp}"
    exit 1
  fi
  if sbox_dry_run; then
    rm -f "${tmp}"
    log "Would install ${rel}."
    return 0
  fi
  install -D -m "$(sbox_file_mode "${rel}")" -o root -g root "${tmp}" "${dest}"
  rm -f "${tmp}"
}

# Programs in the tree are 0755, everything else 0644.
_sbox_file_is_exec() {
  case "$1" in
    *.sh | scripts/sbox | scripts/sbox-* | letsencrypt/sbox-deploy | nftables/sbox-nft-apply) return 0 ;;
    *) return 1 ;;
  esac
}

sbox_file_mode() {
  if _sbox_file_is_exec "$1"; then
    printf '0755\n'
  else
    printf '0644\n'
  fi
}

sbox_verify_sha256() {
  local rel=$1 file=$2 sums=$3
  [[ -f "${sums}" ]] || die "SHA256SUMS is missing, so ${rel} cannot be checked"
  local expected actual
  expected=$(awk -v path="${rel}" '$2 == path { print $1; exit }' "${sums}")
  [[ -n "${expected}" ]] || die "SHA256SUMS has no entry for ${rel}"
  [[ "${expected}" =~ ^[0-9a-fA-F]{64}$ ]] || die "SHA256SUMS entry for ${rel} is not a sha256 hex digest"
  actual=$(sha256sum "${file}" | awk '{ print $1 }')
  if [[ "${actual,,}" != "${expected,,}" ]]; then
    die "checksum mismatch for ${rel}"
  fi
}

# Read newline-separated stdout into the named array.
# A process substitution would hide a failing producer, so a cancelled
# checklist or an unknown app could look like an empty selection.
sbox_capture_lines() {
  local -n _dest=$1
  shift
  local raw status
  # exit, not set -e: callers inside `if` would otherwise ignore a failure
  # and treat a cancelled checklist as an empty selection.
  raw=$("$@") && status=0 || status=$?
  if ((status != 0)); then
    exit "${status}"
  fi
  _dest=()
  if [[ -n "${raw}" ]]; then
    mapfile -t _dest <<< "${raw}"
  fi
}

sbox_fetch_app() {
  local app=$1
  local -a files=()
  local rel
  sbox_capture_lines files sbox_app_files "${app}"
  for rel in "${files[@]+"${files[@]}"}"; do
    [[ -n "${rel}" ]] || continue
    sbox_fetch "${rel}"
  done
}

# True when the installed release's SHA256SUMS lists rel. A release carries
# only the apps whose scripts existed when it was tagged.
sbox_release_lists() {
  local rel=$1 sums
  sums="$(sbox_root)/SHA256SUMS"
  [[ -f "${sums}" ]] || return 1
  awk -v path="${rel}" '$2 == path { found = 1 } END { exit !found }' "${sums}"
}

# True when this tree (local) or this release (tag) has an install script
# for the app.
sbox_app_available() {
  local rel="scripts/install/$1.sh"
  if [[ -f "$(sbox_root)/${rel}" ]]; then
    return 0
  fi
  if sbox_tree_is_local; then
    return 1
  fi
  sbox_release_lists "${rel}"
}

# Install the given apps and everything they need, including base.
# An app without an install script in this tree or release is skipped when
# SBOX_SKIP_MISSING=1 (the first run, where the checklist may tick apps that
# are not written yet) and always for base, which must not be marked
# installed before it exists. Otherwise it is an error: `sbox install <app>`
# asked for that app.
# SBOX_REINSTALL=1 runs again only the apps named here, not the installed
# apps they need: `sbox install syncthing --reinstall` must not run base
# (SSH port question), nginx or docker again.
sbox_install_apps() {
  local -a order=()
  local app script named=" $* "
  sbox_capture_lines order sbox_apps_resolve "$@"
  for app in "${order[@]}"; do
    if sbox_marker_installed "${app}" && { [[ "${SBOX_REINSTALL:-0}" != 1 ]] || [[ "${named}" != *" ${app} "* ]]; }; then
      log "${app} is already installed."
      continue
    fi
    script="$(sbox_root)/scripts/install/${app}.sh"
    if ! sbox_app_available "${app}"; then
      if [[ "${app}" == base || "${SBOX_SKIP_MISSING:-0}" == 1 ]]; then
        if [[ "${app}" == base ]]; then
          warn "The base app (sshd drop-in, RAID/SMART alerts, health timer) has no install script in this tree yet. SSH stays as the provider image left it."
        else
          warn "Skipping ${app}: scripts/install/${app}.sh is not in this tree yet. No marker will be written."
        fi
        continue
      fi
      die "missing ${script}. That app is not part of this tree or release yet."
    fi
    # Once per app: a release install downloads (on --reinstall, refreshes)
    # its files; a local tree only checks that they are all present.
    sbox_fetch_app "${app}"
    log "Installing ${app}."
    if sbox_dry_run; then
      continue
    fi
    bash "${script}"
    sbox_marker_write "${app}"
  done
}

# ---------------------------------------------------------------------------
# An install run that did not finish: /var/lib/sbox-pack/install-pending
# (0644, root-owned, no secrets, so `sbox list` can read it). Written before
# the apps are installed (install-stage2.sh for the first install, `sbox
# install` and the checklist later), removed after sbox_finish succeeded.
# Line 1 is "# mode=first" (the first install: `sbox resume` also prints the
# summary and offers the reboot) or "# mode=install"; then one app ID per
# line, resolved with what each app needs. `sbox resume` installs the apps
# whose marker is still missing and runs sbox_finish again.
# ---------------------------------------------------------------------------

sbox_install_pending_exists() {
  [[ -f "${SBOX_INSTALL_PENDING}" ]]
}

sbox_install_pending_is_first() {
  [[ -f "${SBOX_INSTALL_PENDING}" ]] || return 1
  grep -qxF '# mode=first' "${SBOX_INSTALL_PENDING}"
}

# The known app IDs in the file, in file order.
sbox_install_pending_apps() {
  local line
  [[ -f "${SBOX_INSTALL_PENDING}" ]] || return 0
  while IFS= read -r line || [[ -n "${line}" ]]; do
    line=${line//[[:space:]]/}
    [[ -n "${line}" && "${line}" != '#'* ]] || continue
    sbox_app_known "${line}" || continue
    printf '%s\n' "${line}"
  done <"${SBOX_INSTALL_PENDING}"
}

# The apps of the file that are not installed yet.
sbox_install_pending_remaining() {
  local id
  while IFS= read -r id; do
    sbox_marker_installed "${id}" || printf '%s\n' "${id}"
  done < <(sbox_install_pending_apps)
}

# sbox_install_pending_write <first|install> [app...]. An existing file is
# merged: mode=first stays, the apps are the union (a second run on top of an
# unfinished first install must not lose the first install's list).
sbox_install_pending_write() {
  local mode=${1:-}
  shift || true
  case "${mode}" in
    first | install) ;;
    *) die "sbox_install_pending_write: mode must be first or install, not '${mode}'" ;;
  esac
  local -a ids=("$@") merged=()
  local id tmp
  if sbox_install_pending_exists; then
    if sbox_install_pending_is_first; then
      mode=first
    fi
    while IFS= read -r id; do
      ids+=("${id}")
    done < <(sbox_install_pending_apps)
  fi
  sbox_capture_lines merged sbox_apps_resolve "${ids[@]+"${ids[@]}"}"
  install -d -m 0755 "$(dirname "${SBOX_INSTALL_PENDING}")"
  tmp=$(mktemp "${SBOX_INSTALL_PENDING}.XXXXXX")
  {
    printf '# mode=%s\n' "${mode}"
    printf '%s\n' "${merged[@]}"
  } >"${tmp}"
  chmod 0644 "${tmp}"
  mv -f -- "${tmp}" "${SBOX_INSTALL_PENDING}"
}

sbox_install_pending_clear() {
  rm -f -- "${SBOX_INSTALL_PENDING}"
}

# For `sbox install` and the checklist after sbox_finish: clear the file only
# when every app in it is installed. A new install on top of an unfinished
# first install must not make `sbox resume` forget that run's other apps.
sbox_install_pending_clear_if_done() {
  local -a left=()
  sbox_capture_lines left sbox_install_pending_remaining
  if ((${#left[@]} == 0)); then
    sbox_install_pending_clear
  fi
}

# sbox_finish stages the sshd drop-in and the firewall rules in
# /etc/sbox-pack/pending and applies them last. Without systemd (test
# containers) they stay staged on purpose, so callers combine this with
# sbox_systemd_running.
sbox_has_staged_finish() {
  [[ -e "${SBOX_PENDING}/sshd-10-sbox.conf" || -e "${SBOX_PENDING}/nftables.conf" ]]
}

# Offer a reboot at the end so every service starts with its final settings
# (and any new kernel, plus the docker group taking effect). Asked directly on
# the terminal so the summary above stays visible. Unattended: SBOX_REBOOT=yes.
sbox_offer_reboot() {
  local user=$1 answer="" port
  if sbox_dry_run; then
    log "Would ask: Reboot now? [Y/n]"
    return 0
  fi
  if sbox_noninteractive; then
    if [[ "${SBOX_REBOOT:-no}" != yes ]]; then
      log "Not rebooting (SBOX_REBOOT=yes in the answers file would). A reboot is a good idea: sudo reboot"
      return 0
    fi
  else
    [[ -t 0 ]] || return 0
    read -r -p "Last question: reboot now? [Y/n] " answer || answer=n
    if [[ -n "${answer}" && "${answer}" != [yY]* ]]; then
      log "Not rebooting. Later: sudo reboot"
      return 0
    fi
  fi
  if ! sbox_systemd_running; then
    log "systemd is not running here; not rebooting."
    return 0
  fi
  port=$(sbox_conf_get SBOX_SSH_PORT 2>/dev/null || true)
  log "Rebooting now. Log in again in a minute or two as ${user}${port:+ (SSH port ${port})}; the notes are in ~${user}/${SBOX_NOTES_NAME}."
  systemctl reboot
}

sbox_app_is_needed_by() {
  local target=$1 other=$2
  local need
  while IFS= read -r need; do
    [[ "${need}" == "${target}" ]] && return 0
  done < <(sbox_app_needs "${other}")
  return 1
}

sbox_remove_app() {
  local app=$1
  local purge=${2:-0}
  sbox_require_root "sbox remove"
  [[ "${app}" != base ]] || die "refusing to remove base"
  sbox_app_known "${app}" || die "unknown app: ${app}"
  local other
  while IFS= read -r other; do
    [[ -n "${other}" ]] || continue
    if sbox_app_is_needed_by "${app}" "${other}"; then
      die "${other} needs ${app}. Remove ${other} first."
    fi
  done < <(sbox_markers_list)
  if ! sbox_marker_installed "${app}"; then
    log "${app} is not installed."
    return 0
  fi
  if [[ "${purge}" == 1 ]]; then
    if sbox_noninteractive; then
      [[ "${SBOX_PURGE_CONFIRM:-}" == yes ]] || die "refusing --purge without SBOX_PURGE_CONFIRM=yes. Config and data would be deleted."
    else
      ask_yesno "Delete config and data for ${app} as well? This cannot be undone." || die "cancelled"
    fi
  fi
  local script
  script="$(sbox_root)/scripts/remove/${app}.sh"
  [[ -f "${script}" ]] || die "missing ${script}"
  log "Removing ${app}."
  if sbox_dry_run; then
    log "Would remove the ${app} marker."
    return 0
  fi
  if [[ "${purge}" == 1 ]]; then
    bash "${script}" --purge
  else
    bash "${script}"
  fi
  sbox_marker_remove "${app}"
  if [[ "${purge}" == 1 ]]; then
    log "Removed ${app} (--purge)."
  else
    # The remove script has already said what stays; this says how to get
    # the app back.
    log "Removed ${app}. sudo sbox install ${app} brings it back as it was."
  fi
}

sbox_link_manager() {
  local target
  target="$(sbox_root)/scripts/sbox"
  [[ -f "${target}" ]] || die "manager script not found: ${target}"
  if sbox_dry_run; then
    log "Would link /usr/local/sbin/sbox to ${target}."
    return 0
  fi
  install -d -m 0755 /usr/local/sbin
  ln -sfn "${target}" /usr/local/sbin/sbox
  log "Linked /usr/local/sbin/sbox."
}

# ---------------------------------------------------------------------------
# Packages. Every install and upgrade goes through these wrappers, so the
# non-interactive frontend and the lock timeout are set in one place.
# ---------------------------------------------------------------------------

pkg_install() {
  (( $# > 0 )) || die "pkg_install needs at least one package name"
  log "Installing packages: $*"
  local extra=()
  # Only for an explicitly requested older version (sbox update <app> --version).
  [[ "${SBOX_APT_ALLOW_DOWNGRADE:-0}" != 1 ]] || extra+=(--allow-downgrades)
  sbox_run env DEBIAN_FRONTEND=noninteractive \
    apt-get install -y -o "DPkg::Lock::Timeout=${SBOX_APT_LOCK_TIMEOUT}" "${extra[@]+"${extra[@]}"}" "$@"
}

# Extra arguments go to apt-get update (sbox update passes --error-on=any).
sbox_pkg_update() {
  log "Updating package lists."
  sbox_run env DEBIAN_FRONTEND=noninteractive \
    apt-get update -o "DPkg::Lock::Timeout=${SBOX_APT_LOCK_TIMEOUT}" "$@"
}

# Download a repository key and install only the key with the expected
# fingerprint. The download is imported into a throwaway keyring and that one
# key (with its subkeys) is exported again, so extra keys in the download can
# never become keys apt trusts. bootstrap.sh (eza, PowerShell) and the docker
# app use it.
sbox_install_keyring() {
  local url=$1 dest=$2 expected=$3
  log "Key ${dest} (fingerprint ${expected})."
  if sbox_dry_run; then
    log "Would download ${url} and install ${dest}."
    return 0
  fi
  local work
  work=$(mktemp -d)
  install -d -m 0700 "${work}/gnupg"
  if ! curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 15 --max-time 60 -o "${work}/key.asc" "${url}"; then
    rm -rf "${work}"
    die "download failed: ${url}"
  fi
  if ! gpg --batch --quiet --no-autostart --homedir "${work}/gnupg" --import "${work}/key.asc" 2>/dev/null; then
    rm -rf "${work}"
    die "could not read an OpenPGP key from ${url}. Nothing was installed."
  fi
  gpg --batch --quiet --no-autostart --homedir "${work}/gnupg" --export "${expected}" >"${work}/key.gpg" 2>/dev/null || true
  if [[ ! -s "${work}/key.gpg" ]]; then
    rm -rf "${work}"
    die "${url} does not contain the key ${expected}. Nothing was installed."
  fi
  install -d -m 0755 /etc/apt/keyrings
  if [[ -f "${dest}" ]] && cmp -s "${work}/key.gpg" "${dest}"; then
    log "Unchanged: ${dest}"
    rm -rf "${work}"
    return 0
  fi
  install -m 0644 -o root -g root "${work}/key.gpg" "${dest}"
  rm -rf "${work}"
  log "Installed ${dest}."
}

# A block in the master user's ~/.bashrc, between two marker lines, for an
# app's shell settings (the cli-tools app's ll alias). The block is replaced
# on every install run (a new release may change it) and taken out on
# remove; the rest of the file is the user's and stays as it is. Written as
# the master user (runuser), like the notes file.
# sbox_bashrc_block <name> <template>   set it; an empty template removes it
sbox_bashrc_block() {
  local name=$1 template=${2:-} user begin end
  [[ "${name}" =~ ^[a-z][a-z0-9-]*$ ]] || die "bad bashrc block name ${name}"
  user=$(master_user)
  begin="# >>> sbox-pack ${name} (managed: sudo sbox install/remove ${name} rewrite this block) >>>"
  end="# <<< sbox-pack ${name} <<<"
  if sbox_dry_run; then
    log "Would $([[ -n "${template}" ]] && printf 'set' || printf 'remove') the ${name} block in ~${user}/.bashrc."
    return 0
  fi
  [[ -z "${template}" || -f "${template}" ]] || die "template not found: ${template}"
  local home
  home=$(sbox_master_home)
  # runuser keeps root's HOME, so the path is passed in.
  # shellcheck disable=SC2016 # expanded by the inner sh, as the master user
  runuser -u "${user}" -- sh -c '
    set -eu
    f="$4/.bashrc"; begin=$1; end=$2; template=$3
    tmp=$(mktemp "$f.sbox.XXXXXX")
    if [ -f "$f" ]; then
      awk -v b="$begin" -v e="$end" '\''$0 == b { skip = 1; next } $0 == e { skip = 0; next } !skip'\'' "$f" >"$tmp"
      chmod --reference="$f" "$tmp"
    else
      chmod 0644 "$tmp"
    fi
    if [ -n "$template" ]; then
      { printf "%s\n" "$begin"; cat "$template"; printf "%s\n" "$end"; } >>"$tmp"
    fi
    mv -f "$tmp" "$f"
  ' sh "${begin}" "${end}" "${template}" "${home}"
}

# ---------------------------------------------------------------------------
# IPv6 for the containers. The Compose network is IPv4-only unless the
# compose file says enable_ipv6 (sbox-compose writes it when
# SBOX_DOCKER_IPV6=yes). Docker then gives the network a private (ULA) /64,
# translates the containers' IPv6 traffic to the server's address (NAT66),
# as it does for IPv4, and publishes the public ports on IPv6 with the same
# kind of rules (docs/apps/ports.md). SBOX_DOCKER_IPV6 in sbox.conf holds
# the decision, made once by sbox_docker_ipv6_decide, so a short IPv6 outage
# never flips the network. Changing it by hand takes effect with the next
# `sudo sbox update` (update-docker.sh: sbox_docker_network_sync).
# ---------------------------------------------------------------------------

# /etc/sbox-pack/alerts.conf: the disk space levels for the dashboard's
# alerts (DISK_WARN_FREE, DISK_CRITICAL_FREE; read by sbox-health every
# minute). Installed once from the template by the base app and migration
# 0019, then it is the user's: never overwritten, so not tracked by
# sbox_install_file either.
sbox_alerts_conf() {
  local dst="${SBOX_ALERTS_CONF:-/etc/sbox-pack/alerts.conf}"
  if [[ -e "${dst}" ]]; then
    log "Disk space alerts: ${dst} is yours, left as it is."
    return 0
  fi
  if sbox_dry_run; then
    log "[dry-run] would install ${dst} (disk space alerts: warning below 10 % free, critical below 5 %)."
    return 0
  fi
  install -D -m 0644 "${SBOX_ROOT}/health/alerts.conf" "${dst}"
  sbox_note "Disk space alerts: a warning below 10 % free and a critical alert below 5 %. On big disks an amount fits better, for example DISK_WARN_FREE=1TiB and DISK_CRITICAL_FREE=300GiB in ${dst} (sudo nano ${dst}); the dashboard follows within a minute."
}

# The IPv4 address and the interface this server reaches the internet with:
# those of the default route Linux actually uses (lowest metric). With several
# network cards the first "scope global" address, or the first default route,
# can belong to a port without DHCP: dhcpcd gives such a port a 169.254.x.x
# stand-in and a default route with a metric near 1000000, which is never used.
# `ip route get` only looks the route up; nothing is sent to 1.1.1.1.
sbox_primary_ipv4() {
  local ip
  ip=$(ip -4 route get 1.1.1.1 2>/dev/null |
    awk '{ for (i = 1; i < NF; i++) if ($i == "src") { print $(i + 1); exit } }') || true
  if [[ ! "${ip}" =~ ^[0-9]+(\.[0-9]+){3}$ ]]; then
    ip=$(ip -4 -o addr show scope global 2>/dev/null |
      awk '{ split($4, a, "/"); if (a[1] !~ /^169\.254\./) { print a[1]; exit } }') || true
  fi
  printf '%s\n' "${ip}"
}

# The interface of the IPv4 default route with the lowest metric
# (/proc/net/route, or the file given: field 2 destination, field 7 metric);
# empty without one.
sbox_default_iface() {
  awk 'NR > 1 && $2 == "00000000" && (dev == "" || $7 + 0 < best) { dev = $1; best = $7 + 0 }
       END { if (dev != "") print dev }' "${1:-/proc/net/route}" 2>/dev/null || true
}

# ---------------------------------------------------------------------------
# Read-only facts about this server's hardware, for settings sized to it
# (qBittorrent's first-run settings and ~/recommendations.txt).
# ---------------------------------------------------------------------------

# hdd, hdd-raid or ssd: what stores PATH (or its nearest existing parent).
# hdd-raid when two or more rotational disks are under it (MD RAID over several
# hard disks), hdd when any backing device is rotational, and also when that
# cannot be told (overlay, network or virtual filesystem, unreadable): the
# careful answer. SBOX_STORAGE_TYPE=hdd|hdd-raid|ssd overrides.
sbox_path_storage_type() {
  local path=$1 dev rows="" sys
  case "${SBOX_STORAGE_TYPE:-}" in
    hdd | hdd-raid | ssd)
      printf '%s\n' "${SBOX_STORAGE_TYPE}"
      return 0
      ;;
  esac
  while [[ ! -e "${path}" && "${path}" == */* && "${path}" != / ]]; do
    path=${path%/*}
    path=${path:-/}
  done
  dev=$(df --output=source -- "${path}" 2>/dev/null | tail -n 1) || dev=""
  if [[ "${dev}" == /dev/* ]]; then
    # -s lists the device and everything under it (RAID members, LVM, dm).
    # Rows are "ROTA TYPE"; only TYPE disk rows count as spindles.
    rows=$(lsblk -sno ROTA,TYPE "${dev}" 2>/dev/null) || rows=""
    if [[ -z "${rows}" ]]; then
      # A partition has no queue/ of its own; its disk's directory is above.
      sys="/sys/class/block/$(basename -- "$(readlink -f -- "${dev}")")"
      [[ -r "${sys}/queue/rotational" ]] || sys="${sys}/.."
      # Only the rotational flag, no TYPE: never reported as hdd-raid.
      { read -r rows <"${sys}/queue/rotational"; } 2>/dev/null || rows=""
    fi
  fi
  awk '$1 == "1" { hdd = 1; if ($2 == "disk") disks++ }
       $1 == "0" { ssd = 1 }
       END { print (disks >= 2 ? "hdd-raid" : hdd ? "hdd" : ssd ? "ssd" : "hdd") }' <<<"${rows}"
}

# Link speed in Mbit/s of the default route's interface; 1000 when there is
# none or it reports none (virtual NIC, container: -1 or unreadable).
# SBOX_LINK_SPEED_MBPS overrides.
sbox_link_speed_mbps() {
  local dev speed=""
  if [[ "${SBOX_LINK_SPEED_MBPS:-}" =~ ^[1-9][0-9]*$ ]]; then
    printf '%s\n' "${SBOX_LINK_SPEED_MBPS}"
    return 0
  fi
  dev=$(sbox_default_iface)
  if [[ -n "${dev}" ]]; then
    { read -r speed <"${SBOX_SYS_NET:-/sys/class/net}/${dev}/speed"; } 2>/dev/null || speed=""
  fi
  [[ "${speed}" =~ ^[1-9][0-9]*$ ]] || speed=1000
  printf '%s\n' "${speed}"
}

# RAM in MiB (MemTotal); 8192 when it cannot be read.
sbox_mem_total_mib() {
  local kb=""
  kb=$(awk '$1 == "MemTotal:" { print $2; exit }' "${SBOX_PROC_MEMINFO:-/proc/meminfo}" 2>/dev/null) || kb=""
  if [[ "${kb}" =~ ^[1-9][0-9]*$ ]]; then
    printf '%s\n' "$((kb / 1024))"
  else
    printf '8192\n'
  fi
}

# Kernel drivetemp module for SATA drive temperatures in lm-sensors (`sensors`)
# and glances (cli-tools app, migration 0040; see cli-tools/drivetemp.conf).
# Only installs the modules-load.d drop-in when the running kernel ships
# drivetemp: a container or minimal kernel without it would otherwise fail
# systemd-modules-load.service at boot.
SBOX_DRIVETEMP_CONF=/etc/modules-load.d/sbox-drivetemp.conf

sbox_drivetemp() {
  if sbox_dry_run; then
    sbox_install_file "$(sbox_root)/cli-tools/drivetemp.conf" "${SBOX_DRIVETEMP_CONF}" 0644
    return 0
  fi
  if ! command -v modprobe >/dev/null 2>&1 || ! modprobe -n -q drivetemp 2>/dev/null; then
    log "drivetemp kernel module is not available here (container or kernel without it); skipped."
    return 0
  fi
  sbox_install_file "$(sbox_root)/cli-tools/drivetemp.conf" "${SBOX_DRIVETEMP_CONF}" 0644
  if ! modprobe drivetemp 2>/dev/null; then
    warn "could not load drivetemp right now; ${SBOX_DRIVETEMP_CONF} will try again at the next boot."
  fi
}

# One pair of matching quotes around a value is dropped, so KEY="a b" and
# KEY=a b mean the same. A trailing CR from a Windows editor is dropped too.
sbox_unquote_value() {
  local v=$1
  v=${v%$'\r'}
  if ((${#v} >= 2)); then
    case "${v}" in
      \"*\" | \'*\') v=${v:1:${#v}-2} ;;
    esac
  fi
  printf '%s' "${v}"
}

# Answers files are KEY=VALUE. They are not sourced, so a line cannot run a
# command. Passwords are rejected here on purpose. The line itself is not
# echoed in errors: it might hold a value the user did not mean to show.
sbox_load_answers() {
  local file=$1
  [[ -f "${file}" ]] || die "answers file not found: ${file}"
  local line key val
  while IFS= read -r line || [[ -n "${line}" ]]; do
    [[ "${line}" =~ ^[[:space:]]*# ]] && continue
    [[ -z "${line//[[:space:]]/}" ]] && continue
    if [[ ! "${line}" =~ ^([A-Z][A-Z0-9_]*)=(.*)$ ]]; then
      die "bad line in ${file}: ${line%%=*}"
    fi
    key=${BASH_REMATCH[1]}
    val=$(sbox_unquote_value "${BASH_REMATCH[2]}")
    case "${key}" in
      *PASSWORD* | *SECRET* | *TOKEN* | *PRIVATE*)
        die "the answers file must not contain ${key}. Pass the master password via SBOX_MASTER_PASSWORD_FILE."
        ;;
    esac
    case " ${SBOX_ANSWER_KEYS} " in
      *" ${key} "*) ;;
      *) die "unknown key in ${file}: ${key}" ;;
    esac
    printf -v "${key}" '%s' "${val}"
    export "${key?}"
  done <"${file}"
}

# ---------------------------------------------------------------------------
# sbox update: follow the release tags of sbox-pack itself.
#
# 1. sbox_update_target picks the release: the newest final vX.Y.Z; a box
#    that runs a pre-release (vX.Y.Z-rc.N) also takes newer pre-releases.
# 2. sbox_stage_release downloads that release into a staging directory and
#    checks it exactly like install.sh: the tag's install.sh carries the
#    hash of the tag's SHA256SUMS, and every file is checked against that.
#    Downloaded: the core files (the tag's own CORE_FILES list), the files of
#    every installed app (the tag's own apps.conf), the files of the current
#    tree that the tag still has (fetched later, e.g. Let's Encrypt), and
#    the tag's migrations.
# 3. sbox_commit_tree swaps it in; the current tree becomes
#    /opt/sbox-pack.prev for `sbox rollback`.
# 4. The NEW sbox then finishes (sbox update --continue): migrations,
#    packages, update hooks, containers, the usual refresh.
# ---------------------------------------------------------------------------

# A sort key that puts vX.Y.Z-rc.N before vX.Y.Z (sort -V alone does not).
sbox_tag_key() {
  local t=${1#v} core
  core=${t%%[-+]*}
  if [[ "${t}" == "${core}" ]]; then
    printf '%s.1\n' "${core}"
  else
    printf '%s.0.%s\n' "${core}" "${t:${#core}+1}"
  fi
}

# True when tag $1 is a newer release than tag $2.
sbox_tag_newer() {
  [[ "$1" != "$2" ]] || return 1
  local a b
  a=$(sbox_tag_key "$1")
  b=$(sbox_tag_key "$2")
  [[ "$(printf '%s\n%s\n' "${b}" "${a}" | sort -V | tail -n 1)" == "${a}" && "${a}" != "${b}" ]]
}

sbox_tag_is_final() {
  [[ "$1" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]
}

# Tag names of the release repository, one per line (git ls-remote, any git
# server). A failure stops with the URL and git's message.
sbox_release_tags() {
  local url refs out
  url=$(sbox_git_url)
  command -v git >/dev/null 2>&1 || pkg_install git >&2
  out=$(mktemp)
  refs=$(GIT_TERMINAL_PROMPT=0 git ls-remote --tags --refs "${url}" 2>"${out}") ||
    _sbox_git_fail "git could not list the release tags." "${url}" "(newest)" "${out}"
  rm -f -- "${out}"
  sed -n 's#^[0-9a-f]*[[:space:]]*refs/tags/##p' <<<"${refs}"
}

# The release to update to from installed tag $1, given tag names on stdin;
# prints $1 itself when nothing newer qualifies.
sbox_update_target() {
  local installed=$1 t best=$1
  while IFS= read -r t; do
    sbox_ref_valid "${t}" || continue
    if ! sbox_tag_is_final "${t}" && sbox_tag_is_final "${installed}"; then
      continue
    fi
    if sbox_tag_newer "${t}" "${best}"; then
      best=${t}
    fi
  done
  printf '%s\n' "${best}"
}

# Download release $1 into the new directory $2 (see the steps above).
sbox_stage_release() {
  local tag=$1 stage=$2 cache pin_ref pin_sums actual app files
  local meta="${stage}.meta"
  install -d -m 0700 "${meta}"
  # The whole tag, fetched and checked once (stops on any mismatch).
  cache=$(sbox_release_tree "${tag}") || exit 1
  [[ -f "${cache}/install.sh" && ! -L "${cache}/install.sh" ]] || die "release ${tag} has no file install.sh."
  cp -- "${cache}/install.sh" "${meta}/install.sh"
  pin_ref=$(sed -n 's/^SBOX_REF_PINNED="\(.*\)"$/\1/p' "${meta}/install.sh")
  pin_sums=$(sed -n 's/^SBOX_SUMS_PINNED="\(.*\)"$/\1/p' "${meta}/install.sh")
  [[ "${pin_ref}" == "${tag}" ]] || die "the install.sh of ${tag} is pinned to '${pin_ref}', not ${tag}. Nothing was changed."
  [[ "${pin_sums}" =~ ^[0-9a-fA-F]{64}$ ]] || die "the install.sh of ${tag} carries no SHA256SUMS pin. Nothing was changed."
  [[ -f "${cache}/SHA256SUMS" && ! -L "${cache}/SHA256SUMS" ]] || die "release ${tag} has no file SHA256SUMS."
  cp -- "${cache}/SHA256SUMS" "${stage}/SHA256SUMS"
  actual=$(sha256sum "${stage}/SHA256SUMS" | awk '{ print $1 }')
  [[ "${actual,,}" == "${pin_sums,,}" ]] || die "SHA256SUMS of ${tag} does not match the pin in its install.sh. Nothing was changed."
  chmod 0644 "${stage}/SHA256SUMS"
  # The tag's own core list; its apps.conf then names the apps' files.
  awk '/^CORE_FILES=\(/ { f = 1; next } f && /^\)/ { exit } f { print $1 }' "${meta}/install.sh" >"${meta}/core"
  grep -qx 'scripts/apps.conf' "${meta}/core" || die "the install.sh of ${tag} lists no core files. Nothing was changed."
  _sbox_stage_batch "${tag}" "${cache}" "${stage}" "${meta}/core"
  : >"${meta}/want"
  for app in $(sbox_markers_list); do
    files=$(awk -F'|' -v id="${app}" '$1 == id { print $7; exit }' "${stage}/scripts/apps.conf")
    [[ -n "${files}" ]] || die "${tag} no longer has the app ${app}, which is installed here. Nothing was changed."
    [[ "${files}" == "-" ]] || tr ',' '\n' <<<"${files}" >>"${meta}/want"
  done
  # Files the current tree fetched later on (Let's Encrypt, ...), when the
  # new release still has them; dropped ones go.
  (cd "$(sbox_root)" && find . -type f ! -name SHA256SUMS ! -name VERSION -printf '%P\n') |
    awk 'NR == FNR { ok[$2] = 1; next } ($0 in ok) { print }' "${stage}/SHA256SUMS" - >>"${meta}/want"
  awk '$2 ~ /^scripts\/migrations\// { print $2 }' "${stage}/SHA256SUMS" >>"${meta}/want"
  sed 's/^[[:space:]]*//; s/[[:space:]]*$//' "${meta}/want" | grep -v '^$' | sort -u | grep -vxF -f "${meta}/core" >"${meta}/files" || true
  _sbox_stage_batch "${tag}" "${cache}" "${stage}" "${meta}/files"
  [[ "$(head -n 1 "${stage}/VERSION" | tr -d '[:space:]')" == "${tag}" ]] || die "VERSION of ${tag} does not say ${tag}. Nothing was changed."
  log "Checked $(($(wc -l <"${meta}/core") + $(wc -l <"${meta}/files"))) files of ${tag} against its SHA256SUMS."
  rm -rf -- "${meta}"
}

# Stage and verify a newline-separated list of relative paths ($4) from the
# checked release directory ($2) into $3, checking every file in one batch
# against $3/SHA256SUMS instead of spawning awk/cp/sha256sum per file.
_sbox_stage_batch() {
  local tag=$1 cache=$2 stage=$3 list=$4 rel mode
  local sums="${stage}.meta/batch.sums"
  [[ -s "${list}" ]] || return 0
  while IFS= read -r rel; do
    sbox_assert_relpath "${rel}"
    [[ -f "${cache}/${rel}" && ! -L "${cache}/${rel}" ]] || die "release ${tag} has no file ${rel}."
  done <"${list}"
  awk '
    NR == FNR {
      sums[$2] = $1
      next
    }
    {
      if (!($0 in sums)) {
        printf "sbox-pack: error: SHA256SUMS has no entry for %s\n", $0 > "/dev/stderr"
        exit 1
      }
      if (sums[$0] !~ /^[0-9a-fA-F]{64}$/) {
        printf "sbox-pack: error: SHA256SUMS entry for %s is not a sha256 hex digest\n", $0 > "/dev/stderr"
        exit 1
      }
      printf "%s  %s\n", sums[$0], $0
    }
  ' "${stage}/SHA256SUMS" "${list}" >"${sums}" || exit 1
  while IFS= read -r rel; do
    if _sbox_file_is_exec "${rel}"; then
      mode=0755
    else
      mode=0644
    fi
    install -D -m "${mode}" -o root -g root "${cache}/${rel}" "${stage}/${rel}"
  done <"${list}"
  (cd "${stage}" && sha256sum --quiet --strict -c "${sums}") ||
    die "checksum mismatch while staging ${tag}"
  rm -f -- "${sums}"
}

# Swap the staged tree in; the current one becomes /opt/sbox-pack.prev.
sbox_commit_tree() {
  local stage=$1 root
  root=$(sbox_root)
  rm -rf -- "${root}.prev"
  mv -- "${root}" "${root}.prev"
  if ! mv -- "${stage}" "${root}"; then
    mv -- "${root}.prev" "${root}" || true
    die "could not move the new tree into ${root}. The previous one is back."
  fi
  ln -sfn "${root}/scripts/sbox" /usr/local/sbin/sbox
}

# Run each migration of this tree that the previous release did not have
# (its SHA256SUMS does not list it), once. Markers keep a rerun after an
# interruption from running one twice. Every migration queued for a run gets a
# <name>.pending marker before any migration runs (and a failed one becomes
# <name>.failed): the next `sbox update` is a same-version run whose "previous"
# SHA256SUMS already lists them all, and the markers make that run retry the
# failed migration and finish every migration that was queued after it.
sbox_run_migrations() {
  local prev_sums=$1 f name dir="${SBOX_STATE}/migrations"
  shopt -s nullglob
  local -a all=("$(sbox_root)"/scripts/migrations/[0-9][0-9][0-9][0-9]-*.sh)
  shopt -u nullglob
  local -a todo=()
  local -A prev_migs=()
  if [[ -f "${prev_sums}" ]]; then
    while IFS= read -r name; do
      [[ -n "${name}" ]] && prev_migs[${name}]=1
    done < <(awk '$2 ~ /^scripts\/migrations\// { sub(/^scripts\/migrations\//, "", $2); print $2 }' "${prev_sums}")
  fi
  for f in "${all[@]+"${all[@]}"}"; do
    name=${f##*/}
    [[ -f "${dir}/${name}" ]] && continue
    if [[ ! -f "${dir}/${name}.failed" && ! -f "${dir}/${name}.pending" && -n "${prev_migs[${name}]+x}" ]]; then
      continue
    fi
    todo+=("${f}")
  done
  ((${#todo[@]})) || return 0
  if ! sbox_dry_run; then
    install -d -m 0755 "${dir}"
    for f in "${todo[@]}"; do
      name=$(basename "${f}")
      if [[ ! -f "${dir}/${name}.failed" && ! -f "${dir}/${name}.pending" ]]; then
        printf 'tag=%s\ndate=%s\n' "$(sbox_installed_tag)" "$(date -Is)" >"${dir}/${name}.pending"
      fi
    done
  fi
  for f in "${todo[@]}"; do
    name=$(basename "${f}")
    log "Migration ${name}."
    if sbox_dry_run; then
      continue
    fi
    if ! bash "${f}"; then
      printf 'tag=%s\ndate=%s\n' "$(sbox_installed_tag)" "$(date -Is)" >"${dir}/${name}.failed"
      rm -f -- "${dir}/${name}.pending"
      die "migration ${name} failed. Fix the cause and run sudo sbox update again; it runs again then, finished migrations do not."
    fi
    printf 'tag=%s\ndate=%s\n' "$(sbox_installed_tag)" "$(date -Is)" >"${dir}/${name}"
    rm -f -- "${dir}/${name}.failed" "${dir}/${name}.pending"
    if [[ -n "${SBOX_ROLLBACK_MIGRATIONS:-}" ]]; then
      printf '%s\n' "${name}" >>"${SBOX_ROLLBACK_MIGRATIONS}"
    fi
  done
}

# The update itself, from installed tag $1 to release $2 (may be the same:
# then only packages and containers). Run by `sbox update`, and by a newer
# release's install.sh on a server that already has an older sbox-pack
# (its own sbox may predate this function). Ends by handing over to the NEW
# tree's sbox (update --continue) for migrations, packages and containers.
# One update at a time; the lock is held until this process (and what it
# execs or starts) ends. Exclusive, while sbox-container takes the same lock
# shared: container actions run side by side, but never during an update, and
# an update does not start while one of them is still running.
sbox_update_lock() {
  local run_dir="${SBOX_RUN_STATE:-/run/sbox-pack}"
  install -d -m 0755 "${run_dir}"
  exec 9>>"${run_dir}/update.lock"
  flock -n 9 || die "another sbox update or container action is running."
}

sbox_update_run() {
  local tag=$1 target=$2 root
  root=$(sbox_root)
  sbox_update_lock
  sbox_git_url_remember
  if [[ "${target}" == "${tag}" ]]; then
    log "sbox-pack ${tag} is the newest release. Updating packages and containers."
    sbox_dry_run || sbox_notes_begin "sbox update (packages and containers)"
    # The current SHA256SUMS lists every migration this tree has: none runs.
    sbox_update_rest "${root}/SHA256SUMS"
    sbox_update_done "packages and containers are"
    return 0
  fi
  if sbox_dry_run; then
    log "Would update sbox-pack ${tag} -> ${target} (checked download, ${tag} kept for sbox rollback), run its migrations, upgrade packages, run update hooks and refresh the Docker apps."
    return 0
  fi
  log "Updating sbox-pack ${tag} -> ${target}."
  SBOX_UPDATE_STAGE=$(mktemp -d "${root}.staging.XXXXXX")
  chmod 0755 "${SBOX_UPDATE_STAGE}"
  trap '[[ -z "${SBOX_UPDATE_STAGE:-}" ]] || rm -rf -- "${SBOX_UPDATE_STAGE}" "${SBOX_UPDATE_STAGE}.meta"' EXIT
  sbox_stage_release "${target}" "${SBOX_UPDATE_STAGE}"
  sbox_commit_tree "${SBOX_UPDATE_STAGE}"
  SBOX_UPDATE_STAGE=""
  # After the swap, so the heading names the new version.
  sbox_notes_begin "sbox update ${tag} -> ${target}"
  sbox_note "sbox-pack updated from ${tag} to ${target}. Back to ${tag}: sudo sbox rollback"
  # The rest runs with the new release's code.
  exec bash "${root}/scripts/sbox" update --continue
}

# The last line of sbox update; $1 names what was updated.
sbox_update_done() {
  if [[ "${SBOX_APT_STALE:-0}" == 1 ]]; then
    warn "sbox update done ($1), but Debian's package lists were NOT refreshed, so packages may be out of date. Run sudo apt-get update to see why."
    sbox_note "sbox update: Debian's package lists could not be refreshed; packages may be out of date (sudo apt-get update shows why)."
  else
    log "sbox update done: $1 up to date."
  fi
}

# Everything after the self-update: run by the new tree.
sbox_update_rest() {
  local prev_sums=$1 app hook docker_rc=0 root from_tag="" to_tag="" rb_dir="" has_pending_mig=0
  root=$(sbox_root)
  shopt -s nullglob
  local -a pending_migs=("${SBOX_STATE}/migrations/"*.failed "${SBOX_STATE}/migrations/"*.pending)
  shopt -u nullglob
  if ((${#pending_migs[@]})); then
    has_pending_mig=1
  fi
  if { [[ "${prev_sums}" == "${root}.prev/SHA256SUMS" ]] || ((has_pending_mig)); } && [[ -f "${root}.prev/VERSION" ]] && ! sbox_dry_run; then
    from_tag=$(<"${root}.prev/VERSION")
    to_tag=$(sbox_installed_tag)
    rb_dir=$(mktemp -d /run/sbox-pack-rb.XXXXXX)
    chmod 0700 "${rb_dir}"
    export SBOX_ROLLBACK_MIGRATIONS="${rb_dir}/migrations"
    export SBOX_ROLLBACK_EXTRA="${rb_dir}/extra"
    : >"${SBOX_ROLLBACK_MIGRATIONS}"
    : >"${SBOX_ROLLBACK_EXTRA}"
  fi
  sbox_run_migrations "${prev_sums}"
  # apt-get update only warns when a package list cannot be refreshed and
  # then uses the old one, so the upgrade would find nothing new while
  # sbox update said "up to date". --error-on=any makes that visible.
  SBOX_APT_STALE=0
  if ! sbox_pkg_update --error-on=any; then
    SBOX_APT_STALE=1
    warn "not every package list could be refreshed (see apt's messages above), so Debian updates may be missing. The rest of the update goes on."
  fi
  log "Upgrading Debian packages (config files you or sbox-pack changed are kept)."
  sbox_run env DEBIAN_FRONTEND=noninteractive apt-get full-upgrade -y \
    -o "DPkg::Lock::Timeout=${SBOX_APT_LOCK_TIMEOUT}" \
    -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold
  for app in $(sbox_markers_list); do
    hook="$(sbox_root)/scripts/update/${app}.sh"
    if [[ -f "${hook}" ]]; then
      log "Update hook of ${app}."
      bash "${hook}" || warn "the update hook of ${app} failed; the rest of the update goes on. Retry: sudo sbox update ${app}"
    fi
  done
  # A failed Docker step (an image server refusing downloads, say) must not
  # skip the rest: firewall, notes, dashboard. The run still ends with an
  # error, so sbox update does not say "up to date".
  if sbox_marker_installed docker; then
    bash "$(sbox_root)/scripts/update-docker.sh" || docker_rc=$?
  fi
  sbox_finish
  if [[ -n "${rb_dir}" ]]; then
    sbox_rollback_write "${from_tag}" "${to_tag}" "${SBOX_ROLLBACK_MIGRATIONS}" "${SBOX_ROLLBACK_EXTRA}"
    rm -rf -- "${rb_dir}"
    unset SBOX_ROLLBACK_MIGRATIONS SBOX_ROLLBACK_EXTRA
  fi
  sbox_release_cache_prune
  # The dashboard runs from the tree, so a new release needs a restart.
  if [[ "${prev_sums}" == "${root}.prev/SHA256SUMS" ]] &&
    sbox_marker_installed dashboard && sbox_systemd_running && ! sbox_dry_run; then
    log "Restarting dashboard..."
    systemctl try-restart sbox-dash.service || warn "could not restart sbox-dash.service"
  fi
  ((docker_rc == 0)) || die "the Docker apps were not all updated (see the messages above); everything else is done. Run sudo sbox update again later."
}

# ---------------------------------------------------------------------------
# systemd and templates.
# ---------------------------------------------------------------------------

# True on a booted systemd host. The test containers have no systemd; there,
# service steps are skipped with a message instead of failing. Stub tests
# (test-hostname.sh) point SBOX_SYSTEMD_DIR at a folder they create or not.
sbox_systemd_running() {
  [[ -d "${SBOX_SYSTEMD_DIR:-/run/systemd/system}" ]]
}

# systemctl, or a logged skip without systemd. --dry-run only prints it.
sbox_systemctl() {
  if ! sbox_systemd_running; then
    log "systemd is not running here; skipped: systemctl $*"
    return 0
  fi
  sbox_run systemctl "$@"
}

# Render a template: every @KEY@ becomes its value, then the result is
# installed like a shipped file (hand edits to ~/backup, mode, root:root). A
# value may not contain a newline or "@", and a placeholder without a value
# is an error, so a half-rendered file never reaches the system.
sbox_render_template() {
  local src=$1 dest=$2 mode=$3
  shift 3
  [[ -f "${src}" ]] || die "template not found: ${src}"
  local content pair key value rep tmp
  content=$(<"${src}")
  for pair in "$@"; do
    key=${pair%%=*}
    value=${pair#*=}
    [[ "${key}" =~ ^[A-Z][A-Z0-9_]*$ ]] || die "bad template key: ${key}"
    [[ "${value}" != *$'\n'* && "${value}" != *@* ]] || die "bad template value for ${key}"
    rep=${value}
    if shopt -q patsub_replacement 2>/dev/null; then
      # Bash 5.2+ treats & and \ specially in ${var//pat/rep}; escape them.
      rep=${rep//\\/\\\\}
      rep=${rep//&/\\&}
    fi
    content=${content//@${key}@/${rep}}
  done
  if [[ "${content}" =~ @[A-Z][A-Z0-9_]*@ ]]; then
    die "${src}: placeholder ${BASH_REMATCH[0]} has no value"
  fi
  tmp=$(mktemp)
  printf '%s\n' "${content}" >"${tmp}"
  if ! sbox_install_file "${tmp}" "${dest}" "${mode}"; then
    rm -f -- "${tmp}"
    return 1
  fi
  rm -f -- "${tmp}"
}

# Steps that must come last in an install run. install-stage2.sh, `sbox
# install` and the `sbox` checklist call this after every app script ran.
sbox_finish() {
  # The firewall first: it opens both the current and the staged SSH port.
  sbox_firewall_refresh
  sbox_ssh_apply_pending
  # After a kept or undone SSH change only one SSH port is still needed.
  case "${SBOX_SSH_RESULT}" in
    kept | reverted) sbox_firewall_refresh ;;
  esac
  sbox_fail2ban_refresh
  sbox_rtorrent_passwd_refresh
  sbox_dash_refresh
  sbox_guide_write
  sbox_recommendations_write
}

# ---------------------------------------------------------------------------
# GitHub releases, for apps that follow their creators' newest release instead
# of Debian's package (rclone). Trust: the SHA-256 digest GitHub lists for a
# release asset (API field "digest"), compared before the file is used; the
# download URL must be the release's own; tags must look like vX.Y.Z.
# ---------------------------------------------------------------------------

sbox_github_tag_ok() {
  [[ "$1" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]
}

_sbox_github_api() {
  curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 15 --max-time 60 \
    -H 'Accept: application/vnd.github+json' -H 'X-GitHub-Api-Version: 2022-11-28' \
    "${SBOX_GITHUB_API}/$1"
}

# The newest release tag of owner/repo (GitHub's "latest": no drafts, no
# pre-releases).
sbox_github_latest_tag() {
  local repo=$1 json tag
  json=$(_sbox_github_api "repos/${repo}/releases/latest") || die "could not ask GitHub for the latest release of ${repo}."
  tag=$(python3 -I -c 'import json, sys; print(json.load(sys.stdin)["tag_name"])' <<<"${json}") ||
    die "GitHub's answer for ${repo} has no tag_name."
  sbox_github_tag_ok "${tag}" || die "the latest release of ${repo} is '${tag}', which does not look like vX.Y.Z."
  printf '%s\n' "${tag}"
}

# Download asset $3 of release $2 of owner/repo $1 into $4, checked against
# the digest GitHub lists for it.
sbox_github_fetch_asset() {
  local repo=$1 tag=$2 name=$3 dest=$4 json want got url
  json=$(_sbox_github_api "repos/${repo}/releases/tags/${tag}") || die "could not read the release ${tag} of ${repo}."
  read -r want url < <(NAME="${name}" python3 -I -c '
import json, os, sys
for a in json.load(sys.stdin).get("assets", []):
    if a.get("name") == os.environ["NAME"]:
        print(a.get("digest") or "-", a.get("browser_download_url") or "-")
        break
' <<<"${json}") || true
  [[ -n "${want:-}" && "${want}" == sha256:* ]] || die "release ${tag} of ${repo} has no ${name} with a sha256 digest."
  [[ "${url}" == "https://github.com/${repo}/releases/download/${tag}/${name}" ]] || die "unexpected download URL for ${name}: ${url}"
  log "Downloading ${name} (${repo} ${tag})."
  curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 15 --max-time 600 -o "${dest}" "${url}" || die "download failed: ${url}"
  got="sha256:$(sha256sum "${dest}" | awk '{ print $1 }')"
  [[ "${got}" == "${want}" ]] || die "${name} does not match GitHub's digest (${want}, got ${got})."
  log "${name}: ${got} matches GitHub's digest."
}

# ---------------------------------------------------------------------------
# rclone (rclone app): the official .deb from github.com/rclone/rclone.
# Debian 13 ships 1.60 (2022); cloud providers' APIs move faster than that.
# ---------------------------------------------------------------------------

# The installed rclone version as a tag (v1.76.0), or "".
sbox_rclone_installed() {
  local v
  v=$(dpkg-query -W -f '${Version}' rclone 2>/dev/null || true)
  [[ -z "${v}" ]] || printf 'v%s\n' "${v%%[-+]*}"
}

# Download and install rclone release $1 (vX.Y.Z) for this architecture.
sbox_rclone_install_tag() {
  local tag=$1 arch work deb
  sbox_github_tag_ok "${tag}" || die "not a release tag: ${tag}"
  arch=$(dpkg --print-architecture)
  case "${arch}" in
    amd64 | arm64) ;;
    *) die "rclone publishes .deb files for amd64 and arm64, not ${arch}." ;;
  esac
  deb="rclone-${tag}-linux-${arch}.deb"
  if sbox_dry_run; then
    log "Would download ${deb} from github.com/rclone/rclone, check its digest and install it."
    return 0
  fi
  work=$(mktemp -d)
  sbox_github_fetch_asset rclone/rclone "${tag}" "${deb}" "${work}/${deb}"
  chmod 0644 "${work}/${deb}"
  chmod 0755 "${work}"
  # apt-get installs a local file when given a path; it resolves its
  # dependencies and records the package like any other.
  pkg_install "${work}/${deb}"
  rm -rf -- "${work}"
  log "rclone $(sbox_rclone_installed) installed."
}

# Topic libraries. Found next to this file (BASH_SOURCE), not via SBOX_ROOT, so
# tests that source a copy of common.sh from a scratch tree still get them.
_sbox_lib_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=scripts/lib/docker.sh
source "${_sbox_lib_dir}/docker.sh"
# shellcheck source=scripts/lib/web.sh
source "${_sbox_lib_dir}/web.sh"
# shellcheck source=scripts/lib/security.sh
source "${_sbox_lib_dir}/security.sh"
# shellcheck source=scripts/lib/dashboard.sh
source "${_sbox_lib_dir}/dashboard.sh"
# shellcheck source=scripts/lib/hostname.sh
source "${_sbox_lib_dir}/hostname.sh"
# shellcheck source=scripts/lib/backup.sh
source "${_sbox_lib_dir}/backup.sh"
unset _sbox_lib_dir
