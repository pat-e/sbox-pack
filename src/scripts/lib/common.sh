# shellcheck shell=bash
# Shared library for every sbox-pack script that runs on the server.
# install.sh sources this only after the core tree is on disk. scripts/sbox,
# scripts/bootstrap.sh and the per-app installers source it from the installed
# copy (${SBOX_ROOT:-/opt/sbox-pack}/scripts/lib/common.sh), never from the
# caller's current directory.
# Sourcing defines functions only. It does not install packages or write config.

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
    id=$(sbox_trim "${id}")
    label=$(sbox_trim "${label}")
    type=$(sbox_trim "${type}")
    needs=$(sbox_trim "${needs}")
    default=$(sbox_trim "${default}")
    tui=$(sbox_trim "${tui}")
    files=$(sbox_trim "${files}")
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
      need=$(sbox_trim "${need}")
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
  local raw
  raw=$(sbox_app_field "$1" needs)
  [[ "${raw}" == "-" || -z "${raw}" ]] && return 0
  local -a parts=()
  local part
  IFS=',' read -r -a parts <<<"${raw}"
  for part in "${parts[@]}"; do
    part=$(sbox_trim "${part}")
    [[ -n "${part}" ]] || continue
    printf '%s\n' "${part}"
  done
}

sbox_app_files() {
  local raw
  raw=$(sbox_app_field "$1" files)
  [[ "${raw}" == "-" || -z "${raw}" ]] && return 0
  local -a parts=()
  local part
  IFS=',' read -r -a parts <<<"${raw}"
  for part in "${parts[@]}"; do
    part=$(sbox_trim "${part}")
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
    [[ "$(sbox_app_field "${id}" tui)" == yes ]] || continue
    label=$(sbox_app_field "${id}" label)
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
        state=$(sbox_app_field "${id}" default)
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
  local f
  f=$(sbox_marker_file "$1")
  [[ -f "${f}" ]]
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
    base=$(basename "${f}")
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
sbox_file_mode() {
  case "$1" in
    *.sh | scripts/sbox | scripts/sbox-* | letsencrypt/sbox-deploy | nftables/sbox-nft-apply) printf '0755\n' ;;
    *) printf '0644\n' ;;
  esac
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
    part=$(sbox_trim "${part}")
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
    part=$(sbox_trim "${part}")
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
# Apps that require their own auth use the master user and password: qui,
# Jellyfin and qBittorrent (for internal clients). Only password hashes are
# stored; passwords travel on stdin. Per-app helpers live in
# scripts/lib/applogin.py (run as master user).
# ---------------------------------------------------------------------------

SBOX_LOGIN_APPS="jellyfin prowlarr qbittorrent qui sftpgo sonarr syncthing"
# The apps whose setup needs the master password (a login of their own).
SBOX_LOGIN_PW_APPS="jellyfin qbittorrent qui"
# The apps that trust the web login (SFTPGo through OpenID Connect).
SBOX_SSO_APPS="prowlarr qbittorrent sftpgo sonarr syncthing"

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
# only when a change is due. sbox_app_login does it in its own stop window.
sbox_qbt_save_path() {
  local conf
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
  sbox_compose stop qbittorrent
  _sbox_applogin qbittorrent-savepath "${conf}" "$(sbox_master_home)/torrents/qbittorrent"
  sbox_compose start qbittorrent
  log "qBittorrent's default save path is $(sbox_master_home)/torrents/qbittorrent."
}

# Syncthing as sbox-pack sets it up (applogin.py syncthing-setup): no GUI
# login of its own (single sign-on). With "first" (sbox_syncthing_initial,
# once per marker file): also insecureAdminAccess (no "GUI has no password"
# warning: nginx's login sits in front) and new folders under ~/sync as a
# full path (Syncthing's "~" is /config in the container). Syncthing rewrites
# config.xml itself, so it is stopped first, and only when a change is due.
# Sets SBOX_SYNCTHING_CHANGED to 1 when it changed config.xml, else 0 (the
# callers word their message by it).
sbox_syncthing_setup() {
  local first=${1:-} conf home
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
  sbox_compose stop syncthing
  _sbox_applogin syncthing-setup "${conf}" "${home}" "${opts[@]}"
  sbox_compose start syncthing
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

# Socket buffers and fq (base app, migration 0026; see
# sysctl/61-sbox-net-buffers.conf). Applied via `sysctl --system` on systemd
# hosts so later user files still win; skipped in containers since net.core.*
# is global.
SBOX_NETBUF_CONF=/etc/sysctl.d/61-sbox-net-buffers.conf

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
  log "Socket buffers: net.core.rmem_max=${cur}, net.ipv4.tcp_rmem=$(sysctl -n net.ipv4.tcp_rmem 2>/dev/null | tr -s '[:space:]' ' '), net.core.default_qdisc=$(sysctl -n net.core.default_qdisc 2>/dev/null)."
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
  out=$(docker network ls --filter label=com.docker.compose.project=sbox --format '{{.Name}}' 2>/dev/null) || return 0
  [[ -z "${out}" ]] || sort <<<"${out}"
}

# The Compose networks follow SBOX_DOCKER_IPV6. Compose re-creates a network
# whose settings changed, but only together with every container on it, so
# this brings all enabled apps up once (each restarts); apps that were
# stopped are stopped again. qBittorrent's login bypass follows the IPv4
# gateway if it moved. No network yet: the first `up` creates it right.
sbox_docker_network_sync() {
  local want=false onoff=off have gw_old gw_new net differ=0
  local -a stopped=() nets=()
  if sbox_docker_ipv6; then
    want=true onoff=on
  fi
  sbox_capture_lines nets sbox_docker_networks
  for net in "${nets[@]}"; do
    have=$(docker network inspect "${net}" -f '{{.EnableIPv6}}' 2>/dev/null) || continue
    [[ "${have}" == "${want}" ]] || differ=1
  done
  ((differ)) || return 0
  if [[ -z "$(sbox_compose_profiles_get)" ]]; then
    log "No Docker app is enabled; the next one re-creates the networks with IPv6 ${onoff}."
    return 0
  fi
  log "The Docker networks switch IPv6 ${onoff}: every container restarts once."
  sbox_dry_run && return 0
  _sbox_compose_config_cache_clear
  gw_old=$(sbox_docker_gateway) || gw_old=""
  sbox_capture_lines stopped sbox_compose ps --all --status exited --services
  sbox_compose up -d
  ((${#stopped[@]} == 0)) || sbox_compose stop "${stopped[@]}"
  sbox_docker_networks_prune
  sbox_capture_lines nets sbox_docker_networks
  for net in "${nets[@]}"; do
    have=$(docker network inspect "${net}" -f '{{.EnableIPv6}}' 2>/dev/null) || have=""
    [[ "${have}" == "${want}" ]] || die "the Docker network ${net} did not switch IPv6 (EnableIPv6=${have:-?})."
  done
  gw_new=$(sbox_docker_gateway) || gw_new=""
  if [[ "${gw_old}" != "${gw_new}" ]] && sbox_marker_installed qbittorrent; then
    log "The network's IPv4 gateway moved (${gw_old:-?} -> ${gw_new:-?}); qBittorrent's bypass for nginx follows."
    sbox_app_sso qbittorrent
  fi
  sbox_note "Docker networks: IPv6 ${onoff}; every container was restarted once."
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
# (migration 0005 runs it). No-op for apps without single sign-on.
sbox_app_sso() {
  local app=$1 dir label gw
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
      _sbox_wait_file "${conf}" 120 || _sbox_container_wait_fail qbittorrent "qBittorrent did not create ${conf}."
      gw=$(sbox_docker_gateway) || die "could not read the Docker gateway of sbox_default."
      sbox_compose stop qbittorrent
      _sbox_applogin qbittorrent-bypass "${conf}" "${gw}/32"
      sbox_compose start qbittorrent
      ;;
  esac
  sbox_note "${label}: no second login; the web login is enough (single sign-on)."
}

# SFTPGo signs its users in through Authelia (OpenID Connect), so it needs no
# password of the master user. Authelia's side (the "sftpgo" client in
# /etc/authelia/configuration.yml: redirect URIs of the cookie host, secret as
# a PBKDF2 digest) is rendered by sbox_authelia_render_config. SFTPGo's side,
# which holds the plain client secret, lives in files of the master user's
# ~/docker/sftpgo, never in ~/docker/.env or docker-compose.yml:
#   oidc.env       0600; Compose's env_file (required: false in
#                  docker/compose.d/sftpgo.yml) for the OIDC settings and
#                  SSL_CERT_FILE; rewritten whole on every refresh
#   ca-bundle.pem  0644; the system CAs plus the certificate nginx serves for
#                  the web host. SFTPGo (Go) fetches
#                  https://<host>/authelia/.well-known/openid-configuration
#                  at start, so it must trust that certificate: Let's Encrypt
#                  through the system CAs, the self-signed placeholder through
#                  the appended file. SSL_CERT_FILE replaces Go's root set.
# The container reaches nginx through extra_hosts (<host>:host-gateway), so a
# Cloudflare proxy, a NAT without hairpinning or a ".local" name do not matter;
# SBOX_AUTHELIA_HOST in ~/docker/.env (a name, no secret) feeds that line.
# Refreshed by the sftpgo install, `sbox logins`, migration 0035 and the Let's
# Encrypt installer (new host name and certificate).

# sbox_sftpgo_oidc_refresh [web host]: (re)write oidc.env, ca-bundle.pem and
# SBOX_AUTHELIA_HOST for the host, and make sure Authelia knows the client for
# that host (rendering its configuration and restarting it when not). Does not
# touch the container: the caller recreates it. Returns 1 (and logs why) when
# Authelia is not installed, 0 otherwise.
sbox_sftpgo_oidc_refresh() {
  local host=${1:-$(sbox_web_host)} cookie_host user group dir secret bundle env tmp
  cookie_host=$(sbox_authelia_host "${host}")
  if sbox_dry_run; then
    log "Would write ~/docker/sftpgo/oidc.env (0600) and ca-bundle.pem for ${cookie_host} and set SBOX_AUTHELIA_HOST."
    return 0
  fi
  if [[ ! -f "${SBOX_AUTHELIA_CONF}" ]]; then
    log "Authelia is not installed yet; SFTPGo's OpenID Connect sign-in waits for it."
    return 1
  fi
  sbox_authelia_ensure_secrets
  if ! grep -qF "https://${cookie_host}/sftpgo/web/oidc/redirect" "${SBOX_AUTHELIA_CONF}"; then
    log "Teaching Authelia the SFTPGo client for ${cookie_host}."
    sbox_authelia_render_config "${host}"
    sbox_systemctl restart authelia.service
    sbox_systemd_running && _sbox_wait_url "http://127.0.0.1:9091/authelia/api/health" 30 || true
  fi
  user=$(master_user)
  group=$(id -gn "${user}")
  dir="$(sbox_docker_dir)/sftpgo"
  [[ -d "${dir}" && ! -L "${dir}" ]] || die "${dir} is missing; install the sftpgo app first."
  secret=$(_sbox_authelia_secret_get AUTHELIA_SFTPGO_CLIENT_SECRET)
  [[ -n "${secret}" ]] || die "${SBOX_AUTHELIA_SECRETS} has no AUTHELIA_SFTPGO_CLIENT_SECRET."
  env="${dir}/oidc.env"
  bundle="${dir}/ca-bundle.pem"
  [[ ! -L "${env}" && ! -L "${bundle}" ]] || die "refusing to write ${dir}: oidc.env or ca-bundle.pem is a symlink."
  tmp=$(mktemp "${dir}/.tmp.XXXXXX")
  (
    umask 077
    {
      printf '%s\n' "# sbox-pack: SFTPGo's OpenID Connect sign-in through Authelia (Compose env_file of the" \
        "# sftpgo service; 0600 because of the client secret). Rewritten by sudo sbox logins," \
        "# sudo sbox update and the Let's Encrypt installer: do not edit."
      printf 'SFTPGO_HTTPD__BINDINGS__0__OIDC__CLIENT_ID=sftpgo\n'
      printf 'SFTPGO_HTTPD__BINDINGS__0__OIDC__CLIENT_SECRET=%s\n' "${secret}"
      printf 'SFTPGO_HTTPD__BINDINGS__0__OIDC__CONFIG_URL=https://%s/authelia\n' "${cookie_host}"
      printf 'SFTPGO_HTTPD__BINDINGS__0__OIDC__REDIRECT_BASE_URL=https://%s\n' "${cookie_host}"
      printf 'SFTPGO_HTTPD__BINDINGS__0__OIDC__USERNAME_FIELD=preferred_username\n'
      printf 'SFTPGO_HTTPD__BINDINGS__0__OIDC__SCOPES=openid,profile,email\n'
      # Web client: the OpenID button only. The master user's password in
      # sftpgo.db is random and unknown, so the form could not log in anyway.
      printf 'SFTPGO_HTTPD__BINDINGS__0__ENABLED_LOGIN_METHODS=2\n'
      printf 'SSL_CERT_FILE=/var/lib/sftpgo/ca-bundle.pem\n'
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
    die "no CA certificates found for SFTPGo (/etc/ssl/certs/ca-certificates.crt)."
  }
  chmod 0644 "${tmp}"
  chown "${user}:${group}" "${tmp}"
  mv -f -- "${tmp}" "${bundle}"
  sbox_conf_set SBOX_AUTHELIA_HOST "${cookie_host}" "$(sbox_compose_env_file)"
}

# sbox_sftpgo_oidc_setup: the whole SFTPGo sign-in: the files above, the
# master user's record in sftpgo.db (new, or updated with the shares kept),
# the container recreated on the new settings, and a check that SFTPGo came
# up with the OpenID button. SFTPGo exits at start when Authelia's discovery
# document cannot be fetched, hence the check and the logs in the error.
sbox_sftpgo_oidc_setup() {
  local user dir url rc=0 page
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
  sbox_compose stop sftpgo
  _sbox_applogin sftpgo-loaddata "${dir}/.load.json" "${user}"
  sbox_compose run --rm --no-deps -T sftpgo sftpgo initprovider \
    --loaddata-from /var/lib/sftpgo/.load.json --loaddata-mode 0 --loaddata-clean >/dev/null 2>&1 || rc=$?
  rm -f -- "${dir}/.load.json"
  ((rc == 0)) || die "SFTPGo initprovider could not create the record of ${user}."
  sbox_compose up -d --force-recreate sftpgo
  if ! _sbox_wait_url "${url}/static/favicon.png" 120; then
    _sbox_container_wait_fail sftpgo "SFTPGo did not start with the OpenID settings (it needs https://$(sbox_authelia_host)/authelia reachable from the container; see: docker logs sftpgo)."
  fi
  page=$(curl -s --max-time 10 "${url}/web/client/login" || true)
  grep -qi 'oidc' <<<"${page}" || die "SFTPGo's login page has no OpenID button (see: docker logs sftpgo)."
  sbox_note "SFTPGo: sign in with \"Sign in with OpenID\" (Authelia; one click when you are signed in to Authelia already). The master user's SFTPGo password is random and unknown on purpose."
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
# (applogin.py sabnzbd-arr): its folders ~/Downloads/{incomplete,complete}
# and the watched folder ~/Downloads/import, where only they are still the
# image's defaults (under /config, which Sonarr cannot see), "sabnzbd" on its host_whitelist (it answers
# other containers only under a known name; an address is always fine, and
# nginx sends 127.0.0.1:65080), its default categories saved (a fresh SABnzbd
# keeps them in memory only, and Sonarr's Test then says "Category does not
# exist"), and the categories sonarr and prowlarr created when missing (with
# an order number, or SABnzbd never writes them to sabnzbd.ini). Run by the
# sabnzbd app and migrations 0015, 0017, 0018 and 0021.
sbox_sabnzbd_arr() {
  local dir home sub rc=0 wait=180 soft=0
  [[ "${1:-}" == --if-running ]] && soft=1 wait=30
  if sbox_dry_run; then
    log "Would make SABnzbd ready for Sonarr and Prowlarr (folders under ~/Downloads, host name sabnzbd, categories sonarr and prowlarr)."
    return 0
  fi
  dir=$(sbox_docker_dir)
  home=$(sbox_master_home)
  # The master's folders (SABnzbd would create them as well, but these
  # get the master's mode like the rest of ~/Downloads).
  sbox_master_dir "${home}/Downloads"
  for sub in incomplete complete import; do
    sbox_master_dir "${home}/Downloads/${sub}"
  done
  if _sbox_wait_url "http://127.0.0.1:65080/sabnzbd/api?mode=version" "${wait}" &&
    _sbox_wait_file "${dir}/sabnzbd/sabnzbd.ini" 30 "api_key = "; then
    _sbox_applogin sabnzbd-arr "http://127.0.0.1:65080/sabnzbd" "${dir}/sabnzbd/sabnzbd.ini" "${home}" || rc=$?
  else
    rc=1
  fi
  case "${rc}" in
    0) sbox_note "SABnzbd is ready for Sonarr and Prowlarr: folders ~/Downloads/incomplete and ~/Downloads/complete (Sonarr sees them at the same path), watched folder ~/Downloads/import (where it had its defaults), the name sabnzbd and the categories sonarr and prowlarr." ;;
    3) log "SABnzbd was ready for Sonarr and Prowlarr already (folders, name sabnzbd, categories sonarr and prowlarr)." ;;
    *)
      ((soft)) || _sbox_container_wait_fail sabnzbd "could not make SABnzbd ready for Sonarr and Prowlarr (is SABnzbd running?)."
      sbox_note "SABnzbd: not made ready for Sonarr and Prowlarr (SABnzbd not running); sudo sbox update does it while SABnzbd runs. By hand: Config > Folders, ${home}/Downloads/incomplete, ${home}/Downloads/complete and ${home}/Downloads/import; Config > Special > host_whitelist, add sabnzbd; Config > Categories, add sonarr and prowlarr."
      ;;
  esac
}

# SFTPGo: the OpenID Connect sign-in and the master user's record in
# sftpgo.db (sbox_sftpgo_oidc_setup, below; `sftpgo initprovider
# --loaddata-from ... --loaddata-clean`, no seed config file needed).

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
      # Saltbox's seeding settings, queueing off (applogin.py QBT_SEEDING).
      if [[ "${SBOX_QBT_NEW:-0}" == 1 ]]; then
        _sbox_applogin qbittorrent-seeding "${conf}"
        sbox_note "qBittorrent: seeding settings set (Torrent Queueing off, no limit on connections and upload slots, files preallocated). Change them in qBittorrent as you like; sbox-pack sets them only on a new install."
      fi
      sbox_compose start qbittorrent
      pw=""
      sbox_note "qBittorrent login for other apps (Sonarr, Prowlarr): ${user} with the master password. qui uses qBittorrent's API key instead (~/step_by_step_guide.txt)."
      sbox_app_sso qbittorrent
      return 0
      ;;
    qui)
      local out status=0
      sbox_compose stop qui
      out=$(printf '%s\n%s\n' "${pw}" "${pw}" | sbox_compose run --rm --no-deps -T qui create-user --config-dir /config --username "${user}" 2>&1) || status=$?
      if [[ "${out}" == *"already exists"* ]]; then
        status=0
        out=$(printf '%s\n%s\n' "${pw}" "${pw}" | sbox_compose run --rm --no-deps -T qui change-password --config-dir /config --username "${user}" 2>&1) || status=$?
        if [[ "${out}" == *"not found"* ]]; then
          warn "qui already has an account with another name (it allows only one). Its login was not changed; change it in qui."
          sbox_compose start qui
          pw=""
          return 0
        fi
      fi
      sbox_compose start qui
      ((status == 0)) || die "qui did not take the login: $(tail -n 1 <<<"${out}")"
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
# sbox_app_login, and Sonarr/Prowlarr download clients).
# download clients. An app that fails does not stop the others; the run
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
  local tag=$1 stage=$2 pin_ref pin_sums actual rel app files
  local meta="${stage}.meta"
  install -d -m 0700 "${meta}"
  # The whole tag, fetched and checked once (stops on any mismatch).
  sbox_release_tree "${tag}" >/dev/null || exit 1
  _sbox_release_file "${tag}" "${meta}/install.sh" install.sh
  pin_ref=$(sed -n 's/^SBOX_REF_PINNED="\(.*\)"$/\1/p' "${meta}/install.sh")
  pin_sums=$(sed -n 's/^SBOX_SUMS_PINNED="\(.*\)"$/\1/p' "${meta}/install.sh")
  [[ "${pin_ref}" == "${tag}" ]] || die "the install.sh of ${tag} is pinned to '${pin_ref}', not ${tag}. Nothing was changed."
  [[ "${pin_sums}" =~ ^[0-9a-fA-F]{64}$ ]] || die "the install.sh of ${tag} carries no SHA256SUMS pin. Nothing was changed."
  _sbox_release_file "${tag}" "${stage}/SHA256SUMS" SHA256SUMS
  actual=$(sha256sum "${stage}/SHA256SUMS" | awk '{ print $1 }')
  [[ "${actual,,}" == "${pin_sums,,}" ]] || die "SHA256SUMS of ${tag} does not match the pin in its install.sh. Nothing was changed."
  chmod 0644 "${stage}/SHA256SUMS"
  # The tag's own core list; its apps.conf then names the apps' files.
  awk '/^CORE_FILES=\(/ { f = 1; next } f && /^\)/ { exit } f { print $1 }' "${meta}/install.sh" >"${meta}/core"
  grep -qx 'scripts/apps.conf' "${meta}/core" || die "the install.sh of ${tag} lists no core files. Nothing was changed."
  while IFS= read -r rel; do
    sbox_assert_relpath "${rel}"
    _sbox_stage_file "${tag}" "${stage}" "${rel}"
  done <"${meta}/core"
  : >"${meta}/want"
  for app in $(sbox_markers_list); do
    files=$(awk -F'|' -v id="${app}" '$1 == id { print $7; exit }' "${stage}/scripts/apps.conf")
    [[ -n "${files}" ]] || die "${tag} no longer has the app ${app}, which is installed here. Nothing was changed."
    [[ "${files}" == "-" ]] || tr ',' '\n' <<<"${files}" >>"${meta}/want"
  done
  # Files the current tree fetched later on (Let's Encrypt, ...), when the
  # new release still has them; dropped ones go.
  (cd "$(sbox_root)" && find . -type f ! -name SHA256SUMS ! -name VERSION -printf '%P\n') |
    while IFS= read -r rel; do
      if awk -v p="${rel}" '$2 == p { found = 1 } END { exit !found }' "${stage}/SHA256SUMS"; then
        printf '%s\n' "${rel}"
      fi
    done >>"${meta}/want"
  awk '$2 ~ /^scripts\/migrations\// { print $2 }' "${stage}/SHA256SUMS" >>"${meta}/want"
  sed 's/^[[:space:]]*//; s/[[:space:]]*$//' "${meta}/want" | grep -v '^$' | sort -u | grep -vxF -f "${meta}/core" >"${meta}/files" || true
  while IFS= read -r rel; do
    sbox_assert_relpath "${rel}"
    _sbox_stage_file "${tag}" "${stage}" "${rel}"
  done <"${meta}/files"
  [[ "$(head -n 1 "${stage}/VERSION" | tr -d '[:space:]')" == "${tag}" ]] || die "VERSION of ${tag} does not say ${tag}. Nothing was changed."
  log "Checked $(($(wc -l <"${meta}/core") + $(wc -l <"${meta}/files"))) files of ${tag} against its SHA256SUMS."
  rm -rf -- "${meta}"
}

_sbox_stage_file() {
  local tag=$1 stage=$2 rel=$3 tmp
  tmp="${stage}.meta/dl"
  _sbox_release_file "${tag}" "${tmp}" "${rel}"
  sbox_verify_sha256 "${rel}" "${tmp}" "${stage}/SHA256SUMS"
  install -D -m "$(sbox_file_mode "${rel}")" -o root -g root "${tmp}" "${stage}/${rel}"
  rm -f -- "${tmp}"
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
  for f in "${all[@]+"${all[@]}"}"; do
    name=$(basename "${f}")
    [[ -f "${dir}/${name}" ]] && continue
    if [[ ! -f "${dir}/${name}.failed" && ! -f "${dir}/${name}.pending" && -f "${prev_sums}" ]] &&
      awk -v p="scripts/migrations/${name}" '$2 == p { found = 1 } END { exit !found }' "${prev_sums}"; then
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
# execs or starts) ends. sbox-container takes the same lock.
sbox_update_lock() {
  install -d -m 0755 /run/sbox-pack
  exec 9>/run/sbox-pack/update.lock
  flock -n 9 || die "another sbox update is running."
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
#      holds the app's keys). Targeted updates recreate a stopped app on
#      the new image without starting it.
#   4. docker compose up -d for the other apps only recreates a container
#      whose settings changed; untouched apps keep running.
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
  local -n _images=$1 _running=$2 _ids=$3
  shift 3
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
  while IFS='|' read -r app id state; do
    app=${app#/}
    _images["${app}"]=${id}
    _running["${app}"]=${state}
  done < <(docker inspect --type container -f '{{.Name}}|{{.Image}}|{{.State.Running}}' "${targets[@]}" 2>/dev/null || true)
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
  local -A cur_img=() cur_run=() image_ids=()
  printf 'Docker images (compared with the image servers; nothing is downloaded):\n'
  mapfile -t rows < <(sbox_docker_image_states "$@")
  _sbox_docker_inspect_apps cur_img cur_run image_ids "${rows[@]}"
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
  local app image cur new was_running row rows=()
  local -A cur_img=() cur_run=() image_ids=()
  local -a same_apps=() new_apps=() held_apps=()
  while read -r app image; do
    [[ -n "${app}" ]] || continue
    # sbox update <app>: only the apps named ($@).
    if (($#)) && [[ " $* " != *" ${app} "* ]]; then
      continue
    fi
    rows+=("${app} ${image}")
  done < <(_sbox_compose_images)
  _sbox_docker_inspect_apps cur_img cur_run image_ids "${rows[@]}"
  for row in "${rows[@]}"; do
    read -r app image <<<"${row}"
    cur=${cur_img[${app}]:-}
    new=${image_ids["${image}"]:-}
    was_running=${cur_run[${app}]:-}
    if [[ -z "${cur}" || -z "${new}" || "${cur}" == "${new}" ]]; then
      # sbox update <app> leaves an app the user stopped stopped (up -d
      # would start it); the whole update starts every enabled app.
      if (($#)) && [[ "${was_running}" == false ]]; then
        log "${app} is stopped and has no new image: left stopped."
        continue
      fi
      same_apps+=("${app}")
      continue
    fi
    log "${app}: new image (${image})."
    if sbox_dry_run; then
      log "Would stop ${app}, save ~/docker/${app} and recreate it on the new image."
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
    if (($#)) && [[ "${was_running}" == false ]]; then
      sbox_compose up --no-start --no-deps "${app}"
    else
      sbox_compose up -d "${app}"
    fi
    new_apps+=("${app}")
  done
  if ! sbox_dry_run; then
    # Fold orphan cleanup into the settings refresh on a full update.
    # A targeted update must leave the rest of the project alone.
    if (($#)); then
      ((${#same_apps[@]} == 0)) || sbox_compose up -d "${same_apps[@]}"
    elif ((${#same_apps[@]})); then
      sbox_compose up -d --remove-orphans "${same_apps[@]}"
    else
      # Don't switch an app whose backup failed to its new image.
      sbox_compose up -d --remove-orphans --no-recreate
    fi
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
  ((${#held_apps[@]} == 0)) || sbox_note "Not updated (backup failed): ${held_apps[*]}."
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

# ---------------------------------------------------------------------------
# SSH. The base app renders the sshd drop-in into SBOX_PENDING; sbox_finish
# applies it at the very end of an install run, so a dropped connection
# cannot cut the install short. A transient systemd timer
# (sbox-sshd-revert.timer) puts the previous state back after
# SBOX_SSH_REVERT_SECONDS unless the admin confirms that a new login works.
# Confirming is nothing more than stopping that timer.
# ---------------------------------------------------------------------------

SBOX_PENDING="${SBOX_PENDING:-/etc/sbox-pack/pending}"
SBOX_SSHD_DROPIN="${SBOX_SSHD_DROPIN:-/etc/ssh/sshd_config.d/10-sbox.conf}"
SBOX_SSH_REVERT_SECONDS="${SBOX_SSH_REVERT_SECONDS:-180}"
SBOX_SSH_REVERT_UNIT=sbox-sshd-revert
# What sbox_ssh_apply_pending did: none, unchanged, staged, kept, reverted.
SBOX_SSH_RESULT=none

# Ports other sbox-pack apps use by default (docs/apps/ports.md and local
# 127.0.0.1 app ports); sshd must not take one of them.
SBOX_RESERVED_PORTS="21 80 443 5800 5801 8080 8088 8089 8096 8191 8333 8384 8989 9000 9091 9696 10334 10767 19754 22000 42181 51000 61963 65080"

sbox_ssh_current_port() {
  local port
  port=$(sshd -T 2>/dev/null | awk '$1 == "port" { print $2; exit }') || true
  printf '%s\n' "${port:-22}"
}

sbox_ssh_port_valid() {
  local port=$1 p
  [[ "${port}" =~ ^[1-9][0-9]{0,4}$ ]] || return 1
  ((port <= 65535)) || return 1
  for p in ${SBOX_RESERVED_PORTS}; do
    [[ "${port}" != "${p}" ]] || return 1
  done
  # vsftpd's passive range.
  ((port < 40000 || port > 40100)) || return 1
  # webircchat's Passive DCC range.
  ((port < 50000 || port > 50020)) || return 1
  return 0
}

# The process name listening on a TCP port, empty when the port is free.
sbox_port_listener() {
  local port=$1 line
  line=$(ss -Hltnp "sport = :${port}" 2>/dev/null | head -n 1) || true
  [[ -n "${line}" ]] || return 0
  if [[ "${line}" =~ users:\(\(\"([^\"]+)\" ]]; then
    printf '%s\n' "${BASH_REMATCH[1]}"
  else
    printf '%s\n' unknown
  fi
}

_sbox_ssh_restore() {
  local target=$1 prev=$2
  if [[ -f "${prev}" ]]; then
    install -m 0644 -o root -g root "${prev}" "${target}"
  else
    rm -f -- "${target}"
  fi
}

# True when sshd answers with its banner on 127.0.0.1:port.
_sbox_ssh_banner() {
  local port=$1 banner=""
  # shellcheck disable=SC2016 # $1 is expanded by the inner bash
  banner=$(timeout 5 bash -c 'exec 3<>"/dev/tcp/127.0.0.1/$1" && IFS= read -r -t 4 line <&3 && printf "%s" "${line}"' _ "${port}" 2>/dev/null) || true
  [[ "${banner}" == SSH-2.0-* ]]
}

sbox_ssh_apply_pending() {
  local staged="${SBOX_PENDING}/sshd-10-sbox.conf" target=${SBOX_SSHD_DROPIN}
  local prev="${SBOX_PENDING}/sshd-10-sbox.conf.previous"
  [[ -f "${staged}" ]] || return 0
  if [[ -f "${target}" ]] && cmp -s "${staged}" "${target}"; then
    log "The sshd drop-in ${target} is already current."
    sbox_run rm -f -- "${staged}"
    SBOX_SSH_RESULT=unchanged
    return 0
  fi
  local master port
  master=$(master_user)
  port=$(awk '$1 == "Port" { print $2; exit }' "${staged}")
  sbox_ssh_port_valid "${port}" || die "the staged sshd drop-in ${staged} has no valid Port (${port:-none})."
  if ! sbox_systemd_running; then
    warn "systemd is not running here, so the SSH change stays staged in ${staged}."
    SBOX_SSH_RESULT=staged
    return 0
  fi
  if sbox_noninteractive && [[ "${SBOX_SSH_CONFIRM:-}" != yes ]]; then
    warn "The SSH change is not applied unattended. It stays staged in ${staged}. Set SBOX_SSH_CONFIRM=yes to apply it after the local checks, or run sudo sbox install base --reinstall in a terminal."
    SBOX_SSH_RESULT=staged
    return 0
  fi
  if systemctl is-active --quiet ssh.socket; then
    die "ssh.socket is active: sshd is socket-activated, and its port is set in the socket unit, not in sshd_config. sbox-pack only changes ssh.service. Nothing was changed."
  fi
  systemctl is-active --quiet ssh.service || die "ssh.service is not running, so there is no sshd to reload. Nothing was changed."
  # Once root cannot log in, the master user is the way in.
  if [[ "$(passwd -S "${master}" 2>/dev/null | awk '{ print $2 }')" != P ]]; then
    die "${master} has no usable password, so it could not log in after the change. Nothing was changed."
  fi
  if sbox_dry_run; then
    log "Would install ${target} (port ${port}, AllowUsers ${master}, no root login), reload ssh.service, and restore the old settings after ${SBOX_SSH_REVERT_SECONDS} s unless a new login is confirmed."
    return 0
  fi

  if [[ -f "${target}" ]]; then
    sbox_keep_edits "${target}"
    cp -p -- "${target}" "${prev}"
  else
    rm -f -- "${prev}"
  fi
  install -D -m 0644 -o root -g root "${staged}" "${target}"
  local err effective
  if ! err=$(sshd -t 2>&1); then
    _sbox_ssh_restore "${target}" "${prev}"
    die "sshd rejected the new settings, so the old ones are back. sshd said: ${err}"
  fi
  effective=$(sshd -T -C "user=${master},host=localhost,addr=127.0.0.1" 2>&1) || effective=""
  if ! grep -qx "port ${port}" <<<"${effective}" || ! grep -qx "permitrootlogin no" <<<"${effective}" ||
    ! grep -qx "allowusers ${master}" <<<"${effective}"; then
    _sbox_ssh_restore "${target}" "${prev}"
    die "another file under /etc/ssh overrides the sbox-pack drop-in (sshd -T does not show port ${port}, AllowUsers ${master} and PermitRootLogin no). The old settings are back."
  fi

  # Arm the revert before sshd sees the change. It restores the previous
  # drop-in (or removes ours), forgets the staged copy and reloads sshd.
  local restore
  if [[ -f "${prev}" ]]; then
    restore="install -m 0644 -o root -g root '${prev}' '${target}'"
  else
    restore="rm -f '${target}'"
  fi
  systemctl stop "${SBOX_SSH_REVERT_UNIT}.timer" "${SBOX_SSH_REVERT_UNIT}.service" >/dev/null 2>&1 || true
  systemctl reset-failed "${SBOX_SSH_REVERT_UNIT}.timer" "${SBOX_SSH_REVERT_UNIT}.service" >/dev/null 2>&1 || true
  if ! systemd-run --quiet --unit="${SBOX_SSH_REVERT_UNIT}" \
    --description="sbox-pack: undo the SSH change unless it was confirmed" \
    --on-active="${SBOX_SSH_REVERT_SECONDS}s" --timer-property=AccuracySec=1s \
    /bin/sh -c "${restore}; rm -f '${staged}'; systemctl reload-or-restart ssh.service"; then
    _sbox_ssh_restore "${target}" "${prev}"
    die "could not arm the automatic revert (systemd-run failed), so the SSH change was not made."
  fi
  log "Reloading sshd: port ${port}, only ${master} may log in, no root login. Your current session stays open."
  if ! systemctl reload ssh.service; then
    systemctl stop "${SBOX_SSH_REVERT_UNIT}.timer" >/dev/null 2>&1 || true
    systemctl start "${SBOX_SSH_REVERT_UNIT}.service" || true
    die "reloading ssh.service failed; the old settings were put back."
  fi

  local tries=0
  until [[ "$(sbox_port_listener "${port}")" == sshd ]] && _sbox_ssh_banner "${port}"; do
    tries=$((tries + 1))
    if ((tries >= 10)); then
      systemctl stop "${SBOX_SSH_REVERT_UNIT}.timer" >/dev/null 2>&1 || true
      systemctl start "${SBOX_SSH_REVERT_UNIT}.service" || true
      die "sshd does not answer on port ${port} after the reload; the old settings were put back."
    fi
    sleep 1
  done

  local keep=0 ip="" host=""
  ip=$(sbox_primary_ipv4)
  host=$(sbox_conf_get SBOX_HOSTNAME 2>/dev/null || hostname -f 2>/dev/null || hostname)
  if sbox_noninteractive; then
    log "sshd answers on port ${port}. SBOX_SSH_CONFIRM=yes: keeping the change without a dialog."
    keep=1
  else
    if whiptail --title "sbox-pack: confirm SSH" --yes-button "Keep" --no-button "Undo" --yesno \
      "The new SSH settings are active: port ${port}, only ${master} may log in, root login is off.

Keep this session open. In a NEW terminal, log in:

  ssh -p ${port} ${master}@${ip:-${host}}

Choose Keep only if that login worked. Undo, or no answer within ${SBOX_SSH_REVERT_SECONDS} seconds, puts the previous settings back." 18 76; then
      keep=1
    fi
  fi

  if ((keep)); then
    if ! systemctl is-active --quiet "${SBOX_SSH_REVERT_UNIT}.timer"; then
      warn "The automatic revert already ran, so the previous SSH settings are back. Run sudo sbox install base --reinstall to try again."
      SBOX_SSH_RESULT=reverted
      return 0
    fi
    systemctl stop "${SBOX_SSH_REVERT_UNIT}.timer"
    rm -f -- "${staged}" "${prev}"
    sbox_conf_set SBOX_SSH_PORT "${port}"
    log "Kept the SSH settings. Log in with: ssh -p ${port} ${master}@${ip:-${host}}"
    SBOX_SSH_RESULT=kept
    sbox_file_record "${target}"
  else
    systemctl stop "${SBOX_SSH_REVERT_UNIT}.timer" >/dev/null 2>&1 || true
    systemctl start "${SBOX_SSH_REVERT_UNIT}.service" || true
    warn "Undone: the previous SSH settings are back. Run sudo sbox install base --reinstall to try again."
    SBOX_SSH_RESULT=reverted
  fi
}

# For the end-of-run summary in install-stage2.sh.
sbox_ssh_result() {
  printf '%s\n' "${SBOX_SSH_RESULT}"
}

sbox_firewall_result() {
  printf '%s\n' "${SBOX_FW_RESULT}"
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
}

# ---------------------------------------------------------------------------
# ~/step_by_step_guide.txt: exact connection instructions for the installed
# apps (container names, ports, URL bases, commands to print API keys). Rewritten whole by every
# sbox_finish (install, sbox install/remove, sbox update), so it always fits
# the installed apps; ~/install_log.txt keeps the per-run notes. Like the
# notes, it never contains a secret, only the command that prints one.
# Values: docker/compose.d/<app>.yml (ports, *__URLBASE), docker/seed/
# (SABnzbd url_base, rTorrent's directory), nginx/apps/.
# ---------------------------------------------------------------------------
SBOX_GUIDE_NAME="step_by_step_guide.txt"

# The guide for the installed apps on stdout. $1 master user, $2 its home,
# $3 the web host.
sbox_guide_render() {
  local user=$1 home=$2 host=$3 n=0 a
  local -A has=()
  for a in prowlarr flaresolverr sonarr qbittorrent rtorrent sabnzbd qui; do
    if sbox_marker_installed "${a}"; then has[${a}]=1; fi
  done
  local clients=${has[qbittorrent]:-}${has[rtorrent]:-}${has[sabnzbd]:-}
  _step() {
    local h
    n=$((n + 1))
    h="Step ${n}. $*"
    printf '\n%s\n%s\n' "${h}" "${h//?/-}"
  }
  # The download clients as Sonarr and Prowlarr ask for them. $1 the
  # category field's label, $2 the torrent category, $3 SABnzbd's.
  _clients() {
    local label
    label=$(printf '%-18s' "$1:")
    if [[ -n "${has[qbittorrent]:-}" ]]; then
      cat <<EOF

qBittorrent
  Host:             qbittorrent
  Port:             10767
  Use SSL:          off
  Username:         ${user}
  Password:         your password
  ${label}${2}
EOF
    fi
    if [[ -n "${has[rtorrent]:-}" ]]; then
      cat <<EOF

rTorrent
  Host:             rtorrent
  Port:             8000
  Use SSL:          off
  Url Path:         RPC2
  Username:         ${user}
  Password:         your password
  ${label}${2}
EOF
    fi
    if [[ -n "${has[sabnzbd]:-}" ]]; then
      cat <<EOF

SABnzbd (first finish SABnzbd's own wizard: your Usenet server)
  Host:             sabnzbd
  Port:             8080
  Use SSL:          off
  API Key:          SABnzbd's key. Print it with
                      sed -n 's/^api_key = //p' ~/docker/sabnzbd/sabnzbd.ini
                    (or in SABnzbd: Config > General > Security > API Key)
  Username:         (empty: SABnzbd has no login of its own, the web login
  Password:          protects it)
  ${label}${3} (sbox-pack created this category in SABnzbd;
                    if it is missing there: SABnzbd > Config > Categories,
                    type ${3} in the empty first field, Add)
EOF
    fi
  }
  cat <<EOF
sbox-pack: connecting your apps, step by step
=============================================
For the apps installed on ${host} (sbox-pack $(sbox_installed_tag)).
sbox-pack writes this file anew after every sbox install, sbox remove and
sbox update, so it always matches the installed apps. Keep your own notes in
another file. Per-run notes (addresses, first logins): ~/install_log.txt

Good to know
- Inside Docker the apps reach each other by container name (sonarr,
  prowlarr, qbittorrent, ...), not through https://${host}/.
  Type the addresses below exactly as written.
- Every app sees your files under the same path as you do (${home}/...),
  so Sonarr needs no "Remote Path Mappings".
- "Your login" means the user ${user} and its password (the web login).
- API keys are secrets, so this file only gives the command that prints
  one. Run it in an SSH session as ${user}.
- Categories (labels in ruTorrent): Sonarr's downloads get tv-sonarr
  (torrents) or sonarr (SABnzbd), Prowlarr's get prowlarr. That keeps them
  apart from what you download by hand.
EOF
  if sbox_marker_installed nginx; then
    local auth_policy
    auth_policy=$(sbox_authelia_policy)
    if [[ "${auth_policy}" == two_factor ]]; then
      _step "Web login & 2FA (Authelia) (already enabled)"
      cat <<EOF
Web apps on https://${host}/ are protected by Authelia (username + password
+ TOTP 2FA). Portal: https://${host}/authelia/
  Status:             sudo sbox authelia status
  Rotate/replace TOTP: sudo sbox authelia totp
  Turn TOTP off (1FA): sudo sbox authelia totp-off
EOF
    else
      _step "Web login & 2FA (Authelia): enable TOTP"
      cat <<EOF
Web apps on https://${host}/ are protected by Authelia (currently username +
password only). To add TOTP 2FA (e.g. Bitwarden / Authenticator app), run:
  sudo sbox authelia totp
You can choose Terminal (QR code + key in SSH) or Browser enrollment, and
turn TOTP off again at any time with: sudo sbox authelia totp-off
EOF
    fi
  fi
  if sbox_marker_installed sftpgo && ! sbox_letsencrypt_installed "${host}"; then
    _step "SFTPGo: switch its sign-in to a real certificate"
    cat <<EOF
SFTPGo signs you in through Authelia ("Sign in with OpenID"). That works now,
because SFTPGo trusts this server's temporary self-signed certificate, but it
is meant for a real one. Once ${host} (or another public host name)
points to this server, run:
  sudo sbox install letsencrypt
It gets the certificate and switches SFTPGo, Authelia and nginx to the new
host name by itself; this step then disappears from the guide.
EOF
  fi
  if [[ -n "${has[prowlarr]:-}" ]]; then
    _step "Prowlarr: add your indexers"
    cat <<EOF
Open https://${host}/prowlarr/ > Indexers > Add Indexer.
Search for the indexer, fill in what it asks for (your account details at
that site), then Test and Save.
EOF
  fi
  if [[ -n "${has[prowlarr]:-}" && -n "${has[flaresolverr]:-}" ]]; then
    _step "Prowlarr: FlareSolverr (only for indexers behind Cloudflare)"
    cat <<EOF
In Prowlarr: Settings > Indexers > "+" under Indexer Proxies > FlareSolverr
  Name:             FlareSolverr
  Tags:             flaresolverr
  Host:             http://flaresolverr:8191/
  Request Timeout:  60 (the default)
Test, Save. Prowlarr uses FlareSolverr only for indexers with the same tag:
Indexers > click the indexer > Tags: flaresolverr > Save. Leave the tag off
indexers that work without it (FlareSolverr makes searches slower).
EOF
  fi
  if [[ -n "${has[prowlarr]:-}" && -n "${has[sonarr]:-}" ]]; then
    _step "Prowlarr: hand the indexers to Sonarr"
    cat <<EOF
In Prowlarr: Settings > Apps > "+" under Applications > Sonarr
  Name:             Sonarr
  Sync Level:       Full Sync
  Tags:             (empty: every indexer goes to Sonarr)
  Prowlarr Server:  http://prowlarr:9696/prowlarr
  Sonarr Server:    http://sonarr:8989/sonarr
  API Key:          Sonarr's key. Print it with
                      sed -n 's:.*<ApiKey>\\(.*\\)</ApiKey>.*:\\1:p' ~/docker/sonarr/config.xml
                    (or in Sonarr: Settings > General > Security > API Key)
Test, Save, then "Sync App Indexers" at the top of the page. Sonarr's
Settings > Indexers then lists them as "<name> (Prowlarr)". Change indexers
in Prowlarr only: with Full Sync it overwrites changes made in Sonarr.
EOF
  fi
  if [[ -n "${has[sonarr]:-}" && -n "${clients}" ]]; then
    _step "Sonarr: download clients"
    printf '%s\n' 'In Sonarr: Settings > Download Clients > "+" > pick the client, fill in,' \
      'Test, Save. Fields not listed here keep their defaults.'
    _clients Category tv-sonarr sonarr
  fi
  if [[ -n "${has[prowlarr]:-}" && -n "${clients}" ]]; then
    _step "Prowlarr: download clients (optional)"
    printf '%s\n' 'Only needed to grab a release straight from Prowlarr'"'"'s own search' \
      '(Sonarr uses its own download clients). In Prowlarr: Settings > Download' \
      'Clients > "+" > pick the client, fill in, Test, Save.'
    _clients "Default Category" prowlarr prowlarr
  fi
  if [[ -n "${has[sonarr]:-}" ]]; then
    _step "Sonarr: root folder (already done)"
    cat <<EOF
sbox-pack added ${home}/tv as Sonarr's root folder (Settings > Media
Management > Root Folders). Add a series and pick it; Sonarr moves finished
episodes there.
EOF
    _step "Sonarr: skip releases with program files (optional)"
    cat <<'EOF'
In Sonarr: Settings > Profiles > "+" under Release Profiles
  Name:             Bad extensions
  Must Not Contain: /\.(exe|iso|img|scr|lnk|com|bat|cmd|zipx)$/i
                    (press Enter after it, so it becomes a tag)
Save. Sonarr then rejects releases whose name ends in one of these
extensions: a TV episode never does, malware often pretends to.
EOF
  fi
  if [[ -n "${has[rtorrent]:-}" ]]; then
    _step "ruTorrent: browser add-on (Torrent to Web)"
    cat <<EOF
An add-only second door (https://${host}/rtorrent-add) is enabled for
browser add-ons that cannot complete Authelia 2FA. It uses a dedicated
random app token (never your master password) and can only add torrents:
  Credentials:  ~/${SBOX_RT_DOOR_FILE} (mode 0600, readable only by ${user})
  Status:       sudo sbox rtorrent add-door status
  New token:    sudo sbox rtorrent add-door rotate
  Disable:      sudo sbox rtorrent add-door off
EOF
  fi
  if [[ -n "${has[qui]:-}" && -n "${has[qbittorrent]:-}" ]]; then
    _step "qui: connect qBittorrent"
    cat <<EOF
qui logs in to qBittorrent with qBittorrent's API key (a new password then
does not affect it). Make the key once: https://${host}/qbittorrent/ >
Tools > Options > WebUI > API Key > the Generate icon. Print it with
  sed -n 's/^APIKey=//p' ~/docker/qbittorrent/qBittorrent/qBittorrent.conf
(Generating it again replaces the key: then put the new one into qui.)
Open https://${host}/qui/ > add an instance
  Name:             qBittorrent
  URL:              http://qbittorrent:10767
  Authentication:   API key
  API key:          the key (starts with qbt_)
EOF
  fi
  if ((n == 0)); then
    printf '\n%s\n' "Nothing to connect: none of the installed apps needs another one."
  fi
  unset -f _step _clients
}

# Writes the guide to the master's home, as the master user (like the notes:
# a planted link cannot make root write elsewhere), 0600, in one move.
sbox_guide_write() {
  local user home f new=0
  if [[ "$(id -u)" -ne 0 ]] || sbox_dry_run; then
    return 0
  fi
  user=$(sbox_conf_get SBOX_MASTER 2>/dev/null) || return 0
  sbox_username_valid "${user}" || return 0
  home=$(getent passwd "${user}" | cut -d: -f6)
  [[ -n "${home}" && -d "${home}" ]] || return 0
  f="${home}/${SBOX_GUIDE_NAME}"
  [[ -e "${f}" ]] || new=1
  # $1 is expanded by that inner sh, not here.
  # shellcheck disable=SC2016
  if sbox_guide_render "${user}" "${home}" "$(sbox_web_host)" |
    runuser -u "${user}" -- sh -c 'umask 077; cat >"$1.tmp" && mv -f "$1.tmp" "$1"' sh "${f}" 2>/dev/null; then
    if ((new)); then
      sbox_note "How to connect the apps to each other, with the exact values: ~/${SBOX_GUIDE_NAME} (kept up to date by sbox-pack)."
    fi
  else
    warn "could not write ~/${SBOX_GUIDE_NAME}"
  fi
}

# ---------------------------------------------------------------------------
# ~/rollback_steps.txt: rewritten on every sbox-pack version upgrade to hold
# the exact commands needed to return to the single previous version
# (/opt/sbox-pack.prev), including any manual steps to undo migrations that
# ran during that update.
# ---------------------------------------------------------------------------

SBOX_ROLLBACK_NAME="rollback_steps.txt"

# Called by a migration script during `sbox update` to record server-tailored
# rollback instructions (reads body from stdin, $1 is a short section title).
sbox_rollback_add() {
  local title=$1
  if [[ -z "${SBOX_ROLLBACK_EXTRA:-}" ]]; then
    # Drain stdin so a piped caller under `set -o pipefail` never gets SIGPIPE.
    cat >/dev/null
    return 0
  fi
  {
    printf '\n%s\n%s\n' "${title}" "${title//?/-}"
    cat
  } >>"${SBOX_ROLLBACK_EXTRA}"
}

# Render ~/rollback_steps.txt to stdout.
# $1 from_tag, $2 to_tag, $3 master user, $4 web host,
# $5 optional file listing migrations that ran, $6 optional file of extra steps.
sbox_rollback_render() {
  local from_tag=$1 to_tag=$2 user=$3 host=$4 mig_file=${5:-} extra_file=${6:-}
  local h m
  h="sbox-pack: rollback steps (${to_tag} -> ${from_tag})"
  printf '%s\n%s\n' "${h}" "${h//?/=}"
  cat <<EOF
Host:    ${host}
Updated: $(date '+%Y-%m-%d %H:%M %Z')
Current: ${to_tag}
Target:  ${from_tag} (kept in /opt/sbox-pack.prev)

This file is rewritten after every sbox-pack version upgrade and covers
rolling back ONLY the most recent update (${to_tag} -> ${from_tag}).
Same-version package/container updates leave this file untouched.

Step 1. Switch /opt/sbox-pack back to ${from_tag}
--------------------------------------------------
  sudo sbox rollback

This swaps /opt/sbox-pack with /opt/sbox-pack.prev (${from_tag}) and updates
the /usr/local/sbin/sbox symlinks.
EOF
  if [[ -n "${mig_file}" && -s "${mig_file}" ]]; then
    printf '\nStep 2. Migrations that ran during this update\n'
    printf '%s\n' '----------------------------------------------'
    printf 'The following migration(s) ran when updating to %s:\n' "${to_tag}"
    while IFS= read -r m; do
      [[ -n "${m}" ]] && printf '  - %s\n' "${m}"
    done <"${mig_file}"
    if [[ -n "${extra_file}" && -s "${extra_file}" ]]; then
      printf '\nsudo sbox rollback does not automatically undo config migrations.\n'
      printf 'Run the steps below AFTER Step 1 to restore %s behavior:\n' "${from_tag}"
      cat "${extra_file}"
    else
      printf '\nNo manual migration undo steps are required for this update.\n'
      printf 'If you want these migrations to run again on a future re-upgrade, remove\n'
      printf 'their markers under /var/lib/sbox-pack/migrations/.\n'
    fi
  else
    printf '\nStep 2. Migrations\n'
    printf '%s\n' '------------------'
    printf 'No config migrations ran during this update; Step 1 is sufficient for\n'
    printf 'sbox-pack itself.\n'
  fi
  cat <<EOF

Step 3. Packages & Docker containers (optional)
-----------------------------------------------
sudo sbox rollback does not downgrade Debian packages or Docker images.
- If a Docker app misbehaves after an image update, its pre-update config
  backup is in ~/backup/docker/<app>-before-update.7z (owned by ${user}),
  and you can pin an older image tag in ~/docker/docker-compose.override.yml.
EOF
}

# Write ~/rollback_steps.txt as the master user (0600, atomic), matching
# sbox_guide_write so a symlink in the home directory cannot redirect root.
sbox_rollback_write() {
  local from_tag=$1 to_tag=$2 mig_file=${3:-} extra_file=${4:-} user home f
  if [[ "$(id -u)" -ne 0 ]] || sbox_dry_run; then
    return 0
  fi
  user=$(sbox_conf_get SBOX_MASTER 2>/dev/null) || return 0
  sbox_username_valid "${user}" || return 0
  home=$(getent passwd "${user}" | cut -d: -f6)
  [[ -n "${home}" && -d "${home}" ]] || return 0
  f="${home}/${SBOX_ROLLBACK_NAME}"
  # shellcheck disable=SC2016
  if sbox_rollback_render "${from_tag}" "${to_tag}" "${user}" "$(sbox_web_host)" "${mig_file}" "${extra_file}" |
    runuser -u "${user}" -- sh -c 'umask 077; cat >"$1.tmp" && mv -f "$1.tmp" "$1"' sh "${f}" 2>/dev/null; then
    sbox_note "Rollback steps to return to ${from_tag}: ~/${SBOX_ROLLBACK_NAME}"
  else
    warn "could not write ~/${SBOX_ROLLBACK_NAME}"
  fi
}

# ---------------------------------------------------------------------------
# rtorrent app (a container with its own nginx). ruTorrent's browser UI on
# 127.0.0.1:8080 trusts host nginx + Authelia, so rutorrent.htpasswd is kept
# empty (0 bytes, which tells the container to drop its own Basic Auth prompt).
# XMLRPC (rtorrent:8000/RPC2) and WebDAV keep copies of the master's htpasswd
# file so Sonarr and Prowlarr still authenticate on the Compose network.
# ---------------------------------------------------------------------------

sbox_rtorrent_passwd_refresh() {
  sbox_marker_installed rtorrent || [[ "${SBOX_RT_INSTALLING:-0}" == 1 ]] || return 0
  local user group src dir f
  user=$(master_user)
  src="/etc/htpasswd.d/htpasswd.${user}"
  dir="$(sbox_docker_dir)/rtorrent/passwd"
  if sbox_dry_run; then
    log "Would keep ${dir}/rutorrent.htpasswd empty (Authelia guards /rutorrent/) and copy ${src} to ${dir}/{rpc,webdav}.htpasswd."
    return 0
  fi
  [[ -f "${src}" ]] || die "${src} is missing (the nginx app creates it)."
  group=$(id -gn "${user}")
  [[ -d "${dir}" ]] || sbox_master_dir "${dir}"
  [[ ! -L "${dir}/rutorrent.htpasswd" ]] || die "refusing to write ${dir}/rutorrent.htpasswd: it is a symlink"
  if [[ ! -f "${dir}/rutorrent.htpasswd" || -s "${dir}/rutorrent.htpasswd" ]]; then
    install -m 0600 -o "${user}" -g "${group}" /dev/null "${dir}/rutorrent.htpasswd"
  fi
  for f in rpc webdav; do
    if ! cmp -s "${src}" "${dir}/${f}.htpasswd"; then
      [[ ! -L "${dir}/${f}.htpasswd" ]] || die "refusing to write ${dir}/${f}.htpasswd: it is a symlink"
      install -m 0600 -o "${user}" -g "${group}" "${src}" "${dir}/${f}.htpasswd"
    fi
  done
}

# ---------------------------------------------------------------------------
# ruTorrent add-only door (/rtorrent-add/php/addtorrent.php) for browser
# add-ons like Torrent to Web. Uses a dedicated random bcrypt token in
# /etc/htpasswd.d/rtorrent-add (never the master password) and writes the
# connection details to ~/rtorrent-door.txt (0600, owned by the master user).
# Managed via `sudo sbox rtorrent add-door on|off|rotate|status`.
# ---------------------------------------------------------------------------

SBOX_RT_DOOR_CONF="${SBOX_RT_DOOR_CONF:-/etc/nginx/apps/rtorrent-add.conf}"
SBOX_RT_DOOR_HT="${SBOX_RT_DOOR_HT:-/etc/htpasswd.d/rtorrent-add}"
SBOX_RT_DOOR_FILE="rtorrent-door.txt"

sbox_rtorrent_add_door_write_txt() {
  local user=$1 home=$2 host=$3 token=$4 f
  f="${home}/${SBOX_RT_DOOR_FILE}"
  # shellcheck disable=SC2016
  cat <<EOF | runuser -u "${user}" -- sh -c 'umask 077; cat >"$1.tmp" && mv -f "$1.tmp" "$1"' sh "${f}"
sbox-pack: ruTorrent add-only door (for Torrent to Web)
=======================================================
This file holds a dedicated app token (mode 0600, readable only by ${user}).
It is NOT your master password and works ONLY on /rtorrent-add/php/addtorrent.php
to add torrents or magnet links (no torrent list, no delete, no settings).

Browser add-on settings (DASPRiD/Torrent-to-Web):
  Client:    ruTorrent
  URL:       https://${host}/rtorrent-add
  Username:  ${user}
  Password:  ${token}

Manage this door:
  Status:    sudo sbox rtorrent add-door status
  New token: sudo sbox rtorrent add-door rotate
  Disable:   sudo sbox rtorrent add-door off
EOF
}

sbox_rtorrent_add_door_on() {
  local mode=${1:-on} user home host token="" tmp root
  user=$(master_user)
  home=$(sbox_master_home)
  host=$(sbox_web_host)
  root=$(sbox_root)
  if sbox_dry_run; then
    log "Would enable ${SBOX_RT_DOOR_CONF} with a dedicated app token in ${SBOX_RT_DOOR_HT} and ~/${SBOX_RT_DOOR_FILE}."
    return 0
  fi
  install -d -m 0750 -o root -g www-data /etc/htpasswd.d
  # Ensure conf.d/sbox-rutorrent.conf (with the rate-limit zone) is up to date.
  sbox_install_file "${root}/nginx/conf.d/sbox-rutorrent.conf" /etc/nginx/conf.d/sbox-rutorrent.conf 0644
  if [[ "${mode}" == rotate || ! -f "${SBOX_RT_DOOR_HT}" || ! -f "${home}/${SBOX_RT_DOOR_FILE}" ]]; then
    token=$(openssl rand -base64 24 | tr -d '/+=')
    tmp=$(mktemp)
    printf '%s\n' "${token}" | htpasswd -i -B -c "${tmp}" "${user}" >/dev/null 2>&1 || {
      rm -f -- "${tmp}"
      token=""
      die "htpasswd could not write ${SBOX_RT_DOOR_HT}."
    }
    install -m 0640 -o root -g www-data "${tmp}" "${SBOX_RT_DOOR_HT}"
    rm -f -- "${tmp}"
    sbox_rtorrent_add_door_write_txt "${user}" "${home}" "${host}" "${token}"
    # Print to stdout (never via `log`) so the token stays out of install.log.
    if [[ "${mode}" == rotate || "${SBOX_RT_DOOR_SHOW:-0}" == 1 ]]; then
      printf '\nruTorrent add-only door (saved in ~/%s, mode 0600):\n' "${SBOX_RT_DOOR_FILE}"
      printf '  URL:       https://%s/rtorrent-add\n' "${host}"
      printf '  Username:  %s\n' "${user}"
      printf '  Password:  %s\n\n' "${token}"
    fi
    token=""
  fi
  sbox_install_file "${root}/nginx/apps/rtorrent-add.conf" "${SBOX_RT_DOOR_CONF}" 0644
  sbox_nginx_reload
  sbox_note "ruTorrent add-only door (for Torrent to Web): https://${host}/rtorrent-add (token in ~/${SBOX_RT_DOOR_FILE}, 0600). Rotate or disable: sudo sbox rtorrent add-door rotate|off"
}

sbox_rtorrent_add_door_off() {
  local user home f
  user=$(master_user)
  home=$(sbox_master_home)
  f="${home}/${SBOX_RT_DOOR_FILE}"
  if sbox_dry_run; then
    log "Would remove ${SBOX_RT_DOOR_CONF}, ${SBOX_RT_DOOR_HT} and ${f}."
    return 0
  fi
  local reload=0
  if [[ -f "${SBOX_RT_DOOR_CONF}" ]]; then
    rm -f -- "${SBOX_RT_DOOR_CONF}"
    reload=1
  fi
  rm -f -- "${SBOX_RT_DOOR_HT}"
  if [[ -e "${f}" || -L "${f}" ]]; then
    runuser -u "${user}" -- rm -f -- "${f}" 2>/dev/null || true
  fi
  if ((reload)); then
    sbox_nginx_reload
  fi
  log "ruTorrent add-only door disabled (/rtorrent-add/ removed, token deleted)."
}

sbox_rtorrent_add_door_status() {
  local user home host state="disabled" txt_state="absent"
  user=$(master_user)
  home=$(sbox_master_home)
  host=$(sbox_web_host)
  if [[ -f "${SBOX_RT_DOOR_CONF}" && -f "${SBOX_RT_DOOR_HT}" ]]; then
    state="enabled"
  fi
  if [[ -f "${home}/${SBOX_RT_DOOR_FILE}" ]]; then
    txt_state="present"
  fi
  printf 'ruTorrent add-only door: %s\n' "${state}"
  printf 'URL:                     https://%s/rtorrent-add\n' "${host}"
  printf 'Username:                %s\n' "${user}"
  printf 'Credentials file:        %s (%s)\n' "${home}/${SBOX_RT_DOOR_FILE}" "${txt_state}"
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

# ---------------------------------------------------------------------------
# Dashboard (dashboard app). /etc/sbox-dash/config.toml and
# /etc/sudoers.d/sbox-dash are generated from the installed apps, so the
# service buttons (and the sudo rule behind them) cover exactly the units
# that exist. sbox_finish re-renders both after every install/remove run.
# ---------------------------------------------------------------------------

SBOX_DASH_CONFIG="${SBOX_DASH_CONFIG:-/etc/sbox-dash/config.toml}"
SBOX_DASH_SUDOERS="${SBOX_DASH_SUDOERS:-/etc/sudoers.d/sbox-dash}"

# "unit|label|action action ..." for every whitelisted unit of an installed app.
sbox_dash_units() {
  local full="start stop restart enable disable"
  if sbox_marker_installed nginx; then
    printf '%s\n' "nginx.service|nginx|reload restart"
    printf '%s\n' "authelia.service|Authelia|restart"
  fi
  if sbox_marker_installed vsftpd; then
    printf '%s\n' "vsftpd.service|vsftpd (FTP)|${full}"
  fi
  if sbox_marker_installed fail2ban; then
    printf '%s\n' "fail2ban.service|fail2ban|${full}"
  fi
  if sbox_marker_installed wireguard; then
    printf '%s\n' "wg-quick@wg1000.service|WireGuard|${full}"
  fi
  printf '%s\n' "vnstat.service|vnStat|${full}"
}

# The dashboard's "Apps" links (like Swizzin's panel menu): one per installed
# app with a web UI, sorted by label. path|label|container; the path is the
# app's nginx location, the container name (empty for native apps) lets the
# dashboard show a running/stopped dot from docker-status.json.
sbox_dash_links() {
  local app path label container
  while IFS='|' read -r app path label container; do
    if sbox_marker_installed "${app}"; then
      printf '%s|%s|%s\n' "${path}" "${label}" "${container}"
    fi
  done <<'EOF' | sort -f -t'|' -k2,2
sftpgo|/sftpgo/|SFTPGo|sftpgo
filezilla|/ftp/|FileZilla|filezilla
jdownloader|/jdown/|JDownloader|jdownloader
jellyfin|/jellyfin/|Jellyfin|jellyfin
openspeedtest|/speedtest/|OpenSpeedTest|
prowlarr|/prowlarr/|Prowlarr|prowlarr
qbittorrent|/qbittorrent/|qBittorrent|qbittorrent
qui|/qui/|qui|qui
rtorrent|/rutorrent/|ruTorrent|rtorrent
sabnzbd|/sabnzbd/|SABnzbd|sabnzbd
sonarr|/sonarr/|Sonarr|sonarr
syncthing|/syncthing/|Syncthing|syncthing
webircchat|/irc/|webircchat|webircchat
website|/|Website|website
EOF
}

# The dashboard's container buttons (Containers page): every installed
# Docker app (service and container are named after the app), start, stop
# and restart. The dashboard runs them through sudo as
# "systemctl start sbox-container@<action>-<app>.service"; that root oneshot
# (scripts/sbox-container) checks the app again.
SBOX_CONTAINER_ACTIONS="start stop restart"
sbox_dash_containers() {
  local app
  if ! sbox_marker_installed dashboard && [[ "${SBOX_DASH_INSTALLING:-0}" != 1 ]]; then
    return 0
  fi
  while IFS= read -r app; do
    [[ "${app}" != docker && "$(sbox_app_field "${app}" type)" == docker ]] || continue
    printf '%s\n' "${app}"
  done < <(sbox_markers_list)
}

sbox_dash_render_config() {
  local dest=$1 unit label actions a list path container
  {
    printf '%s\n' "# /etc/sbox-dash/config.toml, generated by sbox-pack (sbox_dash_refresh in" \
      "# scripts/lib/common.sh) from the installed apps after every install/remove." \
      "# Do not edit: the next run rewrites it. Format: dashboard/config.example.toml." \
      "" "[server]" 'listen = "127.0.0.1"' "port = 8333" 'base_path = "/panel"' \
      "allowed_hosts = [\"$(sbox_web_host)\"]" "" "[paths]" \
      'page = "/opt/sbox-pack/dashboard/static/index.html"' "" "[network]" 'interface = ""' "" "[timers]" \
      'names = ["certbot.timer", "sbox-health.timer", "sbox-docker-status.timer", "apt-daily-upgrade.timer"]'
    while IFS='|' read -r unit label actions; do
      list=""
      for a in ${actions}; do
        list+="${list:+, }\"${a}\""
      done
      printf '\n[[units]]\nname = "%s"\nlabel = "%s"\nactions = [%s]\n' "${unit}" "${label}" "${list}"
    done < <(sbox_dash_units)
    while IFS='|' read -r path label container; do
      printf '\n[[links]]\nlabel = "%s"\npath = "%s"\ncontainer = "%s"\n' "${label}" "${path}" "${container}"
    done < <(sbox_dash_links)
    while IFS= read -r container; do
      list=""
      for a in ${SBOX_CONTAINER_ACTIONS}; do
        list+="${list:+, }\"${a}\""
      done
      printf '\n[[containers]]\nname = "%s"\nactions = [%s]\n' "${container}" "${list}"
    done < <(sbox_dash_containers)
  } >"${dest}"
}

# The sudo rule: one fully spelled-out command line per unit and action.
sbox_dash_render_sudoers() {
  local dest=$1 unit label actions a cmds=()
  while IFS='|' read -r unit label actions; do
    for a in ${actions}; do
      case "${a}" in
        enable | disable) cmds+=("/usr/bin/systemctl ${a} --now ${unit}") ;;
        *) cmds+=("/usr/bin/systemctl ${a} ${unit}") ;;
      esac
    done
  done < <(sbox_dash_units)
  local app
  while IFS= read -r app; do
    for a in ${SBOX_CONTAINER_ACTIONS}; do
      cmds+=("/usr/bin/systemctl start sbox-container@${a}-${app}.service")
    done
  done < <(sbox_dash_containers)
  {
    printf '%s\n' "# /etc/sudoers.d/sbox-dash, generated by sbox-pack (sbox_dash_refresh) from the" \
      "# installed apps. The dashboard user may run exactly these command lines as" \
      "# root, without a password; nothing else. No wildcards: sudo matches the" \
      "# whole line, arguments included. This is the only NOPASSWD rule sbox-pack" \
      "# writes. Validated with visudo -cf before it is installed (0440)." \
      "" "Cmnd_Alias SBOX_DASH = \\"
    local i last=$((${#cmds[@]} - 1))
    for i in "${!cmds[@]}"; do
      if ((i < last)); then
        printf '    %s, \\\n' "${cmds[$i]}"
      else
        printf '    %s\n' "${cmds[$i]}"
      fi
    done
    printf '\n%s\n' "sboxdash ALL=(root) NOPASSWD: SBOX_DASH"
  } >"${dest}"
}

# The dashboard's nginx files: /panel behind Authelia (snippets/auth.conf) and
# /panel -> /panel/. Any retired Basic Auth login form files are removed.
sbox_dash_nginx_install() {
  local root f
  root=$(sbox_root)
  sbox_run rm -f /etc/nginx/apps/panel-login.conf /etc/nginx/apps/panel-logout.conf /etc/nginx/conf.d/sbox-panel.conf
  for f in panel.conf panel-redirect.conf; do
    sbox_install_file "${root}/nginx/apps/${f}" "/etc/nginx/apps/${f}" 0644
  done
  sbox_nginx_reload
}

sbox_dash_refresh() {
  sbox_marker_installed dashboard || [[ "${SBOX_DASH_INSTALLING:-0}" == 1 ]] || return 0
  if sbox_dry_run; then
    log "Would render ${SBOX_DASH_CONFIG} and ${SBOX_DASH_SUDOERS} for: $(sbox_dash_units | cut -d'|' -f1 | paste -sd' ' -)."
    return 0
  fi
  local tmp changed=0 err unit="${SBOX_SYSTEMD_UNITS:-/etc/systemd/system}/sbox-container@.service"
  # The container buttons' unit; here rather than in install/dashboard.sh so
  # that sbox update brings it to dashboards installed before it existed.
  if ! cmp -s "$(sbox_root)/systemd/sbox-container@.service" "${unit}"; then
    sbox_install_file "$(sbox_root)/systemd/sbox-container@.service" "${unit}" 0644
    sbox_systemctl daemon-reload
  fi
  tmp=$(mktemp -d)
  sbox_dash_render_config "${tmp}/config.toml"
  sbox_dash_render_sudoers "${tmp}/sudoers"
  err=$(visudo -cf "${tmp}/sudoers" 2>&1) || { rm -rf -- "${tmp}"; die "the generated sudoers rule does not validate: ${err}"; }
  if ! cmp -s "${tmp}/config.toml" "${SBOX_DASH_CONFIG}"; then
    install -d -m 0755 "$(dirname "${SBOX_DASH_CONFIG}")"
    install -m 0644 -o root -g root "${tmp}/config.toml" "${SBOX_DASH_CONFIG}"
    changed=1
  fi
  if ! cmp -s "${tmp}/sudoers" "${SBOX_DASH_SUDOERS}"; then
    install -m 0440 -o root -g root "${tmp}/sudoers" "${SBOX_DASH_SUDOERS}"
    changed=1
  fi
  rm -rf -- "${tmp}"
  if ((changed)); then
    log "Dashboard whitelist: $(sbox_dash_units | cut -d'|' -f1 | paste -sd' ' -). App links: $(sbox_dash_links | cut -d'|' -f1 | paste -sd' ' -). Container buttons: $(sbox_dash_containers | paste -sd' ' -)."
    if sbox_systemd_running && systemctl is-active --quiet sbox-dash.service; then
      systemctl restart sbox-dash.service
    fi
  fi
}

# ---------------------------------------------------------------------------
# Authelia (bare-metal web auth manager, part of the nginx app).
# Installed from Authelia's official Debian APT repo, runs as authelia.service
# on 127.0.0.1:9091 under /authelia. Secrets live in /etc/sbox-pack/
# authelia-secrets.conf (0600 root:root) and are rendered into
# /etc/authelia/configuration.yml (0440 authelia:authelia) without tracking or
# printing diffs. Passwords are always hashed via stdin/PTY, never in argv.
# ---------------------------------------------------------------------------

SBOX_AUTHELIA_FPR="192085915BD608A458AC58DCE461FA1531286EEA"
SBOX_AUTHELIA_KEY_URL="https://www.authelia.com/keys/authelia-security.gpg"
# Paths can be pointed elsewhere by tests (test-hostname.sh); the defaults are
# the only values a server uses.
SBOX_AUTHELIA_CONF="${SBOX_AUTHELIA_CONF:-/etc/authelia/configuration.yml}"
SBOX_AUTHELIA_USERS="${SBOX_AUTHELIA_USERS:-/etc/authelia/users_database.yml}"
SBOX_AUTHELIA_SECRETS="${SBOX_AUTHELIA_SECRETS:-/etc/sbox-pack/authelia-secrets.conf}"
SBOX_AUTHELIA_JWKS="${SBOX_AUTHELIA_JWKS:-/etc/authelia/oidc-jwks.pem}"

sbox_authelia_as_user() {
  runuser -u authelia -- "$@"
}

sbox_authelia_policy() {
  local p
  p=$(sbox_conf_get SBOX_AUTHELIA_POLICY 2>/dev/null || true)
  if [[ "${p}" == two_factor ]]; then
    printf 'two_factor\n'
  else
    printf 'one_factor\n'
  fi
}

sbox_authelia_has_totp() {
  local user=$1 out
  [[ -f "${SBOX_AUTHELIA_CONF}" ]] || return 1
  getent passwd authelia >/dev/null 2>&1 || return 1
  out=$(sbox_authelia_as_user authelia storage user totp export uri --config "${SBOX_AUTHELIA_CONF}" 2>/dev/null || true)
  grep -Eq "^otpauth://totp/([^?]*:)?${user}\?" <<<"${out}"
}

sbox_authelia_totp_delete() {
  local user=$1
  [[ -f "${SBOX_AUTHELIA_CONF}" ]] || return 0
  sbox_authelia_migrate_db
  sbox_authelia_as_user authelia storage user totp delete "${user}" --config "${SBOX_AUTHELIA_CONF}" >/dev/null 2>&1 || true
}

sbox_authelia_migrate_db() {
  if sbox_dry_run; then
    log "Would initialize /var/lib/authelia/db.sqlite3 schema."
    return 0
  fi
  install -d -m 0750 -o authelia -g authelia /var/lib/authelia
  local out rc=0
  out=$(sbox_authelia_as_user authelia storage migrate up --config "${SBOX_AUTHELIA_CONF}" 2>&1) || rc=$?
  if ((rc != 0)) && ! grep -q "schema already up to date" <<<"${out}"; then
    die "authelia storage migrate up failed: ${out}"
  fi
}

sbox_authelia_install_pkg() {
  local root
  root=$(sbox_root)
  sbox_install_keyring "${SBOX_AUTHELIA_KEY_URL}" /etc/apt/keyrings/authelia.gpg "${SBOX_AUTHELIA_FPR}"
  sbox_install_file "${root}/authelia/authelia.sources" /etc/apt/sources.list.d/sbox-authelia.sources 0644
  # Authelia's postinst invokes systemd-sysusers and systemd-tmpfiles. Real
  # Debian 13 hosts ship them with systemd; minimal containers need the
  # standalone helpers so dpkg --configure succeeds.
  if ! command -v systemd-sysusers >/dev/null 2>&1; then
    pkg_install systemd-standalone-sysusers systemd-standalone-tmpfiles
  fi
  sbox_pkg_update || die "apt-get update failed after adding Authelia's repository."
  pkg_install authelia qrencode python3 || die "installing authelia failed."
  if ! sbox_dry_run; then
    install -d -m 0750 -o authelia -g authelia /var/lib/authelia
  fi
  sbox_install_file "${root}/authelia/authelia.service.d-sbox.conf" /etc/systemd/system/authelia.service.d/sbox.conf 0644
  sbox_systemctl daemon-reload
}

# Authelia's PBKDF2-SHA512 digest of the secret on stdin (310000 rounds, the
# `$pbkdf2-sha512$<rounds>$<salt>$<hash>` form with passlib's base64: "." for
# "+", no padding), the way Authelia wants an OIDC client_secret. Computed in
# Python so the secret never lands in an argument list (authelia crypto hash
# generate takes it as --password only); `authelia crypto hash validate`
# accepts the result (checked by test-container.sh).
sbox_authelia_pbkdf2_stdin() {
  # shellcheck disable=SC2016 # the "$" signs belong to the Python program
  python3 -I -c '
import base64, hashlib, os, sys
pw = sys.stdin.readline().rstrip("\r\n")
if not pw:
    sys.exit(1)
salt = os.urandom(16)
rounds = 310000
digest = hashlib.pbkdf2_hmac("sha512", pw.encode(), salt, rounds, 64)
def ab64(b):
    return base64.b64encode(b).decode().rstrip("=").replace("+", ".")
print("$pbkdf2-sha512$%d$%s$%s" % (rounds, ab64(salt), ab64(digest)))
'
}

# One KEY=value line of the secrets file ("" when the key is missing). The
# file is read by key, never sourced: the PBKDF2 digest holds "$" characters.
_sbox_authelia_secret_get() {
  sed -n "s/^$1=//p" "${SBOX_AUTHELIA_SECRETS}" | tail -n 1
}

# The secrets file: session, storage and reset-JWT secrets (the first three
# ever created) plus the OpenID Connect ones (hmac secret, SFTPGo's client
# secret and its PBKDF2 digest). A file from an older release only gets the
# keys it lacks appended; nothing it already holds is replaced (a new
# storage key would make Authelia's database unreadable). The OIDC signing key
# /etc/authelia/oidc-jwks.pem (RSA 2048, authelia:authelia 0440) is made once.
sbox_authelia_ensure_secrets() {
  if sbox_dry_run; then
    log "Would ensure Authelia secrets in ${SBOX_AUTHELIA_SECRETS} (0600 root:root) and ${SBOX_AUTHELIA_JWKS}."
    return 0
  fi
  install -d -m 0755 "$(dirname "${SBOX_AUTHELIA_SECRETS}")"
  local tmp key
  tmp=$(mktemp)
  (
    umask 077
    if [[ -f "${SBOX_AUTHELIA_SECRETS}" ]]; then
      cat -- "${SBOX_AUTHELIA_SECRETS}" >"${tmp}"
      [[ ! -s "${tmp}" || "$(tail -c 1 "${tmp}")" == "" ]] || printf '\n' >>"${tmp}"
    else
      : >"${tmp}"
    fi
  )
  local before
  before=$(cksum <"${tmp}")
  for key in AUTHELIA_SESSION_SECRET AUTHELIA_STORAGE_KEY AUTHELIA_JWT_SECRET AUTHELIA_OIDC_HMAC_SECRET; do
    grep -q "^${key}=." "${tmp}" || printf '%s=%s\n' "${key}" "$(openssl rand -hex 48)" >>"${tmp}"
  done
  grep -q '^AUTHELIA_SFTPGO_CLIENT_SECRET=.' "${tmp}" ||
    printf 'AUTHELIA_SFTPGO_CLIENT_SECRET=%s\n' "$(openssl rand -hex 32)" >>"${tmp}"
  local csecret hash
  csecret=$(sed -n 's/^AUTHELIA_SFTPGO_CLIENT_SECRET=//p' "${tmp}" | tail -n 1)
  if ! grep -q '^AUTHELIA_SFTPGO_CLIENT_SECRET_HASH=.' "${tmp}"; then
    hash=$(printf '%s\n' "${csecret}" | sbox_authelia_pbkdf2_stdin) || die "could not hash the SFTPGo client secret."
    [[ "${hash}" == \$pbkdf2-sha512\$* ]] || die "unexpected PBKDF2 digest for the SFTPGo client secret."
    printf 'AUTHELIA_SFTPGO_CLIENT_SECRET_HASH=%s\n' "${hash}" >>"${tmp}"
  fi
  if [[ ! -f "${SBOX_AUTHELIA_SECRETS}" || "$(cksum <"${tmp}")" != "${before}" ]]; then
    install -m 0600 -o root -g root "${tmp}" "${SBOX_AUTHELIA_SECRETS}"
  else
    chmod 0600 "${SBOX_AUTHELIA_SECRETS}"
  fi
  rm -f -- "${tmp}"
  if [[ ! -f "${SBOX_AUTHELIA_JWKS}" ]]; then
    getent passwd authelia >/dev/null 2>&1 || die "the authelia user does not exist yet (install the package first)."
    install -d -m 0755 -o authelia -g authelia "$(dirname "${SBOX_AUTHELIA_JWKS}")"
    tmp=$(mktemp)
    openssl genrsa -out "${tmp}" 2048 >/dev/null 2>&1 || die "openssl could not create the OpenID Connect signing key."
    install -m 0440 -o authelia -g authelia "${tmp}" "${SBOX_AUTHELIA_JWKS}"
    rm -f -- "${tmp}"
    log "Created the OpenID Connect signing key ${SBOX_AUTHELIA_JWKS}."
  fi
}

sbox_authelia_host() {
  local host=${1:-$(sbox_web_host)}
  # Authelia requires session.cookies[].domain to have at least one dot (or be
  # an IP address). Before Let's Encrypt sets a public domain, a fresh host may
  # only have a single-label hostname; append .local until sbox-le-install.sh
  # switches both nginx and Authelia to the real FQDN.
  if [[ "${host}" == *.* ]]; then
    printf '%s\n' "${host}"
  else
    printf '%s.local\n' "${host}"
  fi
}

sbox_authelia_render_config() {
  local host=${1:-$(sbox_web_host)} policy=${2:-$(sbox_authelia_policy)} root cookie_host err
  root=$(sbox_root)
  cookie_host=$(sbox_authelia_host "${host}")
  if sbox_dry_run; then
    log "Would render ${SBOX_AUTHELIA_CONF} for ${cookie_host} (policy: ${policy})."
    return 0
  fi
  sbox_authelia_ensure_secrets
  # Read key by key, not sourced: the PBKDF2 digest holds "$" characters.
  local AUTHELIA_SESSION_SECRET AUTHELIA_STORAGE_KEY AUTHELIA_JWT_SECRET
  local AUTHELIA_OIDC_HMAC_SECRET AUTHELIA_SFTPGO_CLIENT_SECRET_HASH
  AUTHELIA_SESSION_SECRET=$(_sbox_authelia_secret_get AUTHELIA_SESSION_SECRET)
  AUTHELIA_STORAGE_KEY=$(_sbox_authelia_secret_get AUTHELIA_STORAGE_KEY)
  AUTHELIA_JWT_SECRET=$(_sbox_authelia_secret_get AUTHELIA_JWT_SECRET)
  AUTHELIA_OIDC_HMAC_SECRET=$(_sbox_authelia_secret_get AUTHELIA_OIDC_HMAC_SECRET)
  AUTHELIA_SFTPGO_CLIENT_SECRET_HASH=$(_sbox_authelia_secret_get AUTHELIA_SFTPGO_CLIENT_SECRET_HASH)
  [[ -n "${AUTHELIA_SESSION_SECRET}" && -n "${AUTHELIA_STORAGE_KEY}" && -n "${AUTHELIA_JWT_SECRET}" &&
    -n "${AUTHELIA_OIDC_HMAC_SECRET}" && -n "${AUTHELIA_SFTPGO_CLIENT_SECRET_HASH}" ]] ||
    die "${SBOX_AUTHELIA_SECRETS} is incomplete."
  # The signing key goes into the YAML as a block scalar (Authelia takes the
  # PEM inline only), indented to sit under "key: |" in the template.
  local jwks
  jwks=$(sed 's/^/          /' "${SBOX_AUTHELIA_JWKS}") || die "cannot read ${SBOX_AUTHELIA_JWKS}."
  [[ "${jwks}" == *"PRIVATE KEY"* ]] || die "${SBOX_AUTHELIA_JWKS} is not a PEM private key."
  local content tmp
  content=$(<"${root}/authelia/configuration.yml")
  content=${content//@HOST@/${cookie_host}}
  content=${content//@POLICY@/${policy}}
  content=${content//@SESSION_SECRET@/${AUTHELIA_SESSION_SECRET}}
  content=${content//@STORAGE_KEY@/${AUTHELIA_STORAGE_KEY}}
  content=${content//@JWT_SECRET@/${AUTHELIA_JWT_SECRET}}
  content=${content//@OIDC_HMAC_SECRET@/${AUTHELIA_OIDC_HMAC_SECRET}}
  content=${content//@SFTPGO_CLIENT_SECRET_HASH@/${AUTHELIA_SFTPGO_CLIENT_SECRET_HASH}}
  content=${content//@OIDC_JWKS_KEY@/${jwks}}
  if [[ "${content}" =~ @[A-Z][A-Z0-9_]*@ ]]; then
    die "authelia/configuration.yml: placeholder ${BASH_REMATCH[0]} has no value"
  fi
  tmp=$(mktemp)
  (
    umask 077
    printf '%s\n' "${content}" >"${tmp}"
  )
  install -d -m 0755 -o authelia -g authelia "$(dirname "${SBOX_AUTHELIA_CONF}")"
  install -m 0440 -o authelia -g authelia "${tmp}" "${SBOX_AUTHELIA_CONF}"
  rm -f -- "${tmp}"
  err=$(sbox_authelia_as_user authelia validate-config --config "${SBOX_AUTHELIA_CONF}" 2>&1) ||
    die "authelia validate-config failed for ${SBOX_AUTHELIA_CONF}: ${err}"
}

# Hash a password read from one line on stdin into an Argon2id digest via
# Authelia's own CLI over a private PTY (so the password never appears in
# process arguments or environment variables).
sbox_authelia_hash_stdin() {
  python3 -c '
import os, pty, select, subprocess, sys, termios, time
pw = sys.stdin.readline().rstrip("\r\n")
if not pw:
    sys.exit(1)
master, slave = pty.openpty()
proc = subprocess.Popen(
    ["authelia", "crypto", "hash", "generate", "argon2", "--no-confirm"],
    stdin=slave, stdout=slave, stderr=slave, close_fds=True,
)
os.close(slave)
buf = b""
sent = False
deadline = time.monotonic() + 20.0
while time.monotonic() < deadline:
    if not sent and b":" in buf:
        # Wait until term.ReadPassword disables ECHO so our write never races
        # its tcsetattr call.
        if not (termios.tcgetattr(master)[3] & termios.ECHO):
            os.write(master, (pw + "\n").encode("utf-8"))
            sent = True
    r, _, _ = select.select([master], [], [], 0.05)
    if r:
        try:
            chunk = os.read(master, 4096)
        except OSError:
            break
        if not chunk:
            break
        buf += chunk
    elif proc.poll() is not None:
        break
os.close(master)
rc = proc.wait(timeout=10)
text = buf.decode("utf-8", "replace")
if rc != 0:
    sys.stderr.write(text)
    sys.exit(rc)
for line in text.splitlines():
    if line.strip().startswith("Digest:"):
        print(line.split(None, 1)[1].strip())
        sys.exit(0)
sys.stderr.write(text)
sys.exit(1)
'
}

sbox_authelia_write_user_hash() {
  local user=$1 hash=$2 host tmp
  host=$(sbox_authelia_host)
  if sbox_dry_run; then
    log "Would write ${SBOX_AUTHELIA_USERS} (0640 authelia:authelia) for ${user}."
    return 0
  fi
  install -d -m 0755 -o authelia -g authelia "$(dirname "${SBOX_AUTHELIA_USERS}")"
  tmp=$(mktemp)
  (
    umask 077
    cat >"${tmp}" <<EOF
# /etc/authelia/users_database.yml, managed by sbox-pack (0640 authelia:authelia).
# Only the master user is listed here; FTP-only accounts (sbox adduser) stay out.
users:
  ${user}:
    disabled: false
    displayname: "${user}"
    password: '${hash}'
    email: "${user}@${host}"
    groups:
      - admins
EOF
  )
  install -m 0640 -o authelia -g authelia "${tmp}" "${SBOX_AUTHELIA_USERS}"
  rm -f -- "${tmp}"
}

sbox_authelia_set_password() {
  local user=$1
  local -n _apw=$2
  if sbox_dry_run; then
    log "Would hash ${user}'s password with Argon2id and write ${SBOX_AUTHELIA_USERS}."
    return 0
  fi
  local hash
  hash=$(printf '%s\n' "${_apw}" | sbox_authelia_hash_stdin) ||
    die "authelia could not hash the password for ${user}."
  [[ "${hash}" == \$argon2id\$* ]] || die "unexpected Authelia hash output."
  sbox_authelia_write_user_hash "${user}" "${hash}"
}

# ---------------------------------------------------------------------------
# nginx. Shared by the nginx app and letsencrypt/sbox-le-install.sh. The
# site's server_name and certificate paths follow SBOX_WEB_HOST in sbox.conf.
# ---------------------------------------------------------------------------

SBOX_NGINX_DIR="${SBOX_NGINX_DIR:-/etc/nginx}"
SBOX_NGINX_SSL="${SBOX_NGINX_SSL:-/etc/nginx/ssl}"

# A name nginx may serve: letters, digits, dots, hyphens.
sbox_hostname_ok() {
  [[ "$1" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]{0,251}[A-Za-z0-9])?$ && "$1" != *..* ]]
}

# A public DNS name Let's Encrypt can issue for: at least one dot and a
# letter-only top-level label, so neither an IP address nor "localhost".
sbox_public_hostname_ok() {
  [[ "$1" =~ ^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}$ ]]
}

sbox_web_host() {
  local host
  host=$(sbox_conf_get SBOX_WEB_HOST 2>/dev/null) || host=""
  if [[ -z "${host}" ]]; then
    host=$(sbox_conf_get SBOX_HOSTNAME 2>/dev/null) || host=""
  fi
  if [[ -z "${host}" ]]; then
    host=$(hostname -f 2>/dev/null || hostname)
  fi
  printf '%s\n' "${host}"
}

# The subjectAltName of the placeholder certificate. A host name without a
# dot (sboxvm) is served by Authelia under <host>.local (sbox_authelia_host:
# Authelia refuses a cookie domain without a dot), and SFTPGo checks that name
# against this certificate when it fetches the OpenID Connect discovery
# document, so the .local name must be in it too. An IPv4 address gets an IP
# entry (a DNS entry never matches an address).
sbox_selfsigned_san() {
  local host=$1
  if [[ "${host}" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    printf 'IP:%s\n' "${host}"
  elif [[ "${host}" == *.* ]]; then
    printf 'DNS:%s\n' "${host}"
  else
    printf 'DNS:%s,DNS:%s.local\n' "${host}" "${host}"
  fi
}

# 0 when certbot manages a Let's Encrypt certificate for the web host (its
# renewal file exists; sbox-le-install.sh runs certbot with --cert-name <host>).
# Not an app marker: sudo sbox install letsencrypt is the nginx app's own
# installer. SBOX_LE_DIR is for tests.
sbox_letsencrypt_installed() {
  local host=${1:-$(sbox_web_host)}
  [[ -f "${SBOX_LE_DIR:-/etc/letsencrypt}/renewal/${host}.conf" ]]
}

# 0 when the certificate file is self-signed (subject = issuer).
sbox_cert_selfsigned() {
  local subject issuer
  subject=$(openssl x509 -noout -subject -in "$1" 2>/dev/null) || return 1
  issuer=$(openssl x509 -noout -issuer -in "$1" 2>/dev/null) || return 1
  [[ "${subject#subject=}" == "${issuer#issuer=}" ]]
}

# A self-signed placeholder, so the 443 server can start before Let's
# Encrypt has issued a certificate. An existing certificate is left alone.
sbox_nginx_selfsigned() {
  local host=$1 dir="${SBOX_NGINX_SSL}/$1"
  if [[ -f "${dir}/fullchain.pem" && -f "${dir}/key.pem" ]]; then
    log "Keeping the existing certificate in ${dir}."
    return 0
  fi
  if sbox_dry_run; then
    log "Would create a self-signed placeholder certificate for ${host} in ${dir}."
    return 0
  fi
  install -d -m 0755 "${SBOX_NGINX_SSL}" "${dir}"
  (
    umask 077
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 365 \
      -subj "/CN=${host}" -addext "subjectAltName=$(sbox_selfsigned_san "${host}")" \
      -keyout "${dir}/key.pem" -out "${dir}/fullchain.pem" >/dev/null 2>&1
  ) || die "openssl could not create the placeholder certificate for ${host}."
  chmod 0644 "${dir}/fullchain.pem"
  log "Created a self-signed placeholder certificate for ${host} (browsers warn until Let's Encrypt replaces it)."
}

# Placeholder certificates made before OpenID Connect lack the <host>.local
# name SFTPGo checks (see sbox_selfsigned_san). Replace such a one, only when
# it is a self-signed placeholder of a dot-less web host; a real certificate
# is never touched. Returns 0 when it was replaced (nginx reads it on reload).
sbox_nginx_selfsigned_san_fix() {
  local host=$1 dir="${SBOX_NGINX_SSL}/$1"
  [[ "${host}" != *.* && -f "${dir}/fullchain.pem" && -f "${dir}/key.pem" ]] || return 1
  sbox_cert_selfsigned "${dir}/fullchain.pem" || return 1
  openssl x509 -noout -ext subjectAltName -in "${dir}/fullchain.pem" 2>/dev/null | grep -qF "DNS:${host}.local" && return 1
  if sbox_dry_run; then
    log "Would replace the placeholder certificate of ${host} with one that also names ${host}.local."
    return 0
  fi
  rm -f -- "${dir}/fullchain.pem" "${dir}/key.pem"
  sbox_nginx_selfsigned "${host}"
}

# Delete the self-signed placeholders nothing uses any more: after Let's
# Encrypt switched the site to another host name (sboxvm -> sboxvm.example.com),
# the placeholder made for the old name stays in /etc/nginx/ssl/<old>/ and the
# dashboard would list it. Removed only when the folder holds a self-signed
# certificate (never a Let's Encrypt copy), is not the web host's, and no file
# in /etc/nginx or /etc/vsftpd.conf names the folder (your own sites keep
# theirs). Run by the LE installer after the switch and by migration 0011.
sbox_nginx_drop_placeholders() {
  local web dir name subject issuer
  web=$(sbox_web_host)
  [[ -d "${SBOX_NGINX_SSL}" ]] || return 0
  for dir in "${SBOX_NGINX_SSL}"/*/; do
    dir=${dir%/}
    name=${dir##*/}
    [[ -d "${dir}" && ! -L "${dir}" && "${name}" != "${web}" && -f "${dir}/fullchain.pem" ]] || continue
    subject=$(openssl x509 -noout -subject -in "${dir}/fullchain.pem" 2>/dev/null) || continue
    issuer=$(openssl x509 -noout -issuer -in "${dir}/fullchain.pem" 2>/dev/null) || continue
    [[ "${subject#subject=}" == "${issuer#issuer=}" ]] || continue
    if grep -rqsF -- "${dir}/" "${SBOX_NGINX_DIR}" "${SBOX_VSFTPD_CONF:-/etc/vsftpd.conf}"; then
      log "Keeping the self-signed certificate in ${dir}: a config file still uses it."
      continue
    fi
    log "Removing the unused self-signed placeholder ${dir} (the site now uses ${web})."
    sbox_run rm -rf -- "${dir}"
  done
}

# Render the site for a host and enable it. IPv6 listeners only where the
# kernel has IPv6; nginx refuses to start on [::] otherwise.
sbox_nginx_render_site() {
  local host=$1 v6_80="# no IPv6 on this host" v6_443="# no IPv6 on this host" root_action="return 404;"
  if [[ -e /proc/net/if_inet6 ]]; then
    v6_80="listen [::]:80 default_server;"
    v6_443="listen [::]:443 ssl default_server;"
  fi
  local n=${SBOX_NGINX_DIR}
  if [[ "${SBOX_WEBSITE_REMOVING:-0}" != 1 ]] && { sbox_marker_installed website || [[ "${SBOX_WEBSITE_INSTALLING:-0}" == 1 ]]; } && [[ -f "${n}/snippets/website.conf" ]]; then
    root_action="include snippets/website.conf;"
  fi
  # sites/sbox.conf includes snippets/authelia-location.conf; ensure it exists
  # before rendering so earlier migrations (e.g. 0010, 0030) pass nginx -t when
  # jumping across versions before 0034-authelia.sh runs.
  if [[ ! -f "${n}/snippets/authelia-location.conf" && -f "${SBOX_ROOT}/nginx/snippets/authelia-location.conf" ]]; then
    sbox_install_file "${SBOX_ROOT}/nginx/snippets/authelia-location.conf" "${n}/snippets/authelia-location.conf" 0644
  fi
  sbox_render_template "${SBOX_ROOT}/nginx/sites/sbox.conf" "${n}/sites-available/sbox.conf" 0644 \
    "HOST=${host}" "LISTEN6_80=${v6_80}" "LISTEN6_443=${v6_443}" "ROOT_ACTION=${root_action}"
  sbox_run ln -sfn "${n}/sites-available/sbox.conf" "${n}/sites-enabled/sbox.conf"
}

# nginx -t, then reload (or start) nginx. Without systemd (the test
# containers) a running nginx is signalled directly.
sbox_nginx_reload() {
  if sbox_dry_run; then
    log "Would run nginx -t and reload nginx."
    return 0
  fi
  local err
  err=$(nginx -t 2>&1) || die "nginx -t failed, so nginx was not reloaded: ${err}"
  if sbox_systemd_running; then
    systemctl enable --quiet nginx.service
    systemctl reload-or-restart nginx.service
  elif [[ -s /run/nginx.pid ]] && kill -0 "$(cat /run/nginx.pid)" 2>/dev/null; then
    nginx -s reload
  else
    log "systemd is not running here and nginx is not started; skipped the reload."
  fi
}

# ---------------------------------------------------------------------------
# vsftpd. The vsftpd app and letsencrypt/sbox-le-install.sh render the
# config: it names the certificate of the web host name.
# ---------------------------------------------------------------------------

SBOX_VSFTPD_CONF="${SBOX_VSFTPD_CONF:-/etc/vsftpd.conf}"

# Render /etc/vsftpd.conf for a host (the caller restarts vsftpd). Like
# nginx: the IPv6 listener only where the kernel has IPv6 addresses;
# listen_ipv6 also takes IPv4, and vsftpd refuses to start on [::] without.
sbox_vsftpd_render() {
  local host=$1 listen=YES listen6=NO
  # /proc/net/if_inet6 is a virtual file (st_size is always 0), so read it
  # rather than testing -s.
  if [[ -r /proc/net/if_inet6 ]] && grep -q . /proc/net/if_inet6 2>/dev/null; then
    listen=NO
    listen6=YES
  fi
  sbox_render_template "$(sbox_root)/vsftpd/vsftpd.conf" "${SBOX_VSFTPD_CONF}" 0644 \
    "HOST=${host}" "LISTEN=${listen}" "LISTEN_IPV6=${listen6}"
}

# ---------------------------------------------------------------------------
# Firewall (nftables app). /etc/nftables.conf holds only "table inet sbox".
# sbox_firewall_refresh renders it from the installed apps and the SSH
# port(s) and applies it with a transient revert timer
# (sbox-nft-revert.timer). The first activation needs a confirmed new login,
# like the SSH change; later refreshes are checked automatically, because
# they never drop the port sshd listens on.
# ---------------------------------------------------------------------------

SBOX_NFT_CONF="${SBOX_NFT_CONF:-/etc/nftables.conf}"
SBOX_NFT_DROPIN="${SBOX_NFT_DROPIN:-/etc/systemd/system/nftables.service.d/10-sbox.conf}"
SBOX_NFT_FRAGMENTS="${SBOX_NFT_FRAGMENTS:-/etc/sbox-pack/nftables.d}"
SBOX_FW_REVERT_SECONDS="${SBOX_FW_REVERT_SECONDS:-120}"
SBOX_FW_REVERT_UNIT=sbox-nft-revert
SBOX_FW_RESULT=none

# "proto port" lines (port may be a range) for the host sockets to open.
sbox_firewall_ports() {
  local p staged="${SBOX_PENDING}/sshd-10-sbox.conf"
  {
    for p in "$(sbox_ssh_current_port)" "$(sbox_conf_get SBOX_SSH_PORT 2>/dev/null || true)"; do
      [[ -z "${p}" ]] || printf 'tcp %s\n' "${p}"
    done
    if [[ -f "${staged}" ]]; then
      awk '$1 == "Port" { print "tcp " $2 }' "${staged}"
    fi
    if sbox_marker_installed nginx; then
      printf '%s\n' "tcp 80" "tcp 443"
    fi
    if sbox_marker_installed vsftpd; then
      printf '%s\n' "tcp 21" "tcp 40000-40100"
    fi
    if sbox_marker_installed wireguard; then
      p=$(sbox_conf_get SBOX_WG_PORT 2>/dev/null || true)
      printf 'udp %s\n' "${p:-51000}"
    fi
  } | sort -u -t ' ' -k1,1 -k2,2n
}

# One nft rule per protocol, or a comment when nothing is open.
_sbox_fw_rule() {
  local proto=$1 list
  list=$(awk -v p="${proto}" '$1 == p { print $2 }' | paste -sd, - | sed 's/,/, /g')
  if [[ -n "${list}" ]]; then
    printf '%s dport { %s } accept\n' "${proto}" "${list}"
  else
    printf '# no %s ports\n' "${proto}"
  fi
}

# "name hash; ..." for the fragments in SBOX_NFT_FRAGMENTS, or "none".
_sbox_fw_fragments() {
  local f list=""
  shopt -s nullglob
  for f in "${SBOX_NFT_FRAGMENTS}"/*.nft; do
    list+="${list:+; }$(basename -- "${f}") $(sha256sum -- "${f}" | cut -c1-16)"
  done
  shopt -u nullglob
  printf '%s\n' "${list:-none}"
}

sbox_firewall_render() {
  local dest=$1 ports tcp udp
  ports=$(sbox_firewall_ports)
  tcp=$(_sbox_fw_rule tcp <<<"${ports}")
  udp=$(_sbox_fw_rule udp <<<"${ports}")
  sbox_render_template "${SBOX_ROOT}/nftables/nftables.conf" "${dest}" 0644 \
    "TCP_RULE=${tcp}" "UDP_RULE=${udp}" "FRAGMENTS=$(_sbox_fw_fragments)"
}

_sbox_fw_loaded() {
  nft list table inet sbox >/dev/null 2>&1
}

# Render, check and apply. Called by the nftables app and by sbox_finish.
sbox_firewall_refresh() {
  sbox_marker_installed nftables || [[ "${SBOX_FW_INSTALLING:-0}" == 1 ]] || return 0
  local staged="${SBOX_PENDING}/nftables.conf" err
  if ! sbox_dry_run; then
    [[ -d "${SBOX_NFT_FRAGMENTS}" ]] || install -d -m 0755 "${SBOX_NFT_FRAGMENTS}"
  fi
  sbox_firewall_render "${staged}"
  if sbox_dry_run; then
    log "Would check and load the firewall rules (open: $(sbox_firewall_ports | paste -sd' ' -))."
    return 0
  fi
  err=$(nft -c -f "${staged}" 2>&1) || die "the rendered firewall rules do not load: ${err}"
  if [[ -f "${SBOX_NFT_CONF}" ]] && cmp -s "${staged}" "${SBOX_NFT_CONF}" && _sbox_fw_loaded; then
    rm -f -- "${staged}"
    log "Firewall rules unchanged."
    SBOX_FW_RESULT=unchanged
    return 0
  fi
  if ! sbox_systemd_running; then
    warn "systemd is not running here, so the firewall rules stay staged in ${staged}."
    SBOX_FW_RESULT=staged
    return 0
  fi
  local first=1
  if _sbox_fw_loaded && grep -q '^table inet sbox' "${SBOX_NFT_CONF}" 2>/dev/null; then
    first=0
  fi
  if ((first)) && sbox_noninteractive && [[ "${SBOX_FW_CONFIRM:-}" != yes ]]; then
    warn "The firewall is not switched on unattended. Its rules stay staged in ${staged}. Set SBOX_FW_CONFIRM=yes, or run sudo sbox install nftables --reinstall in a terminal."
    SBOX_FW_RESULT=staged
    return 0
  fi

  # Keep the current file for the revert. Loading it again is only safe
  # when it is ours: Debian's default starts with "flush ruleset".
  local prev="${SBOX_PENDING}/nftables.conf.previous" reload_prev restore was_enabled=1
  sbox_keep_edits "${SBOX_NFT_CONF}"
  if [[ -f "${SBOX_NFT_CONF}" ]]; then
    cp -p -- "${SBOX_NFT_CONF}" "${prev}"
    restore="install -m 0644 -o root -g root '${prev}' '${SBOX_NFT_CONF}'"
  else
    rm -f -- "${prev}"
    restore="rm -f '${SBOX_NFT_CONF}'"
  fi
  if [[ -f "${prev}" ]] && grep -q '^table inet sbox' "${prev}" && ! grep -Eq '^[[:space:]]*flush[[:space:]]+ruleset' "${prev}"; then
    reload_prev="nft -f '${SBOX_NFT_CONF}'"
  else
    reload_prev="nft delete table inet sbox"
  fi
  systemctl is-enabled --quiet nftables.service || was_enabled=0
  if ((was_enabled == 0)); then
    restore="${restore}; systemctl disable --quiet nftables.service"
  fi

  sbox_install_file "${SBOX_ROOT}/nftables/nftables.service.d-sbox.conf" "${SBOX_NFT_DROPIN}" 0644
  systemctl daemon-reload
  systemctl enable --quiet nftables.service
  install -m 0644 -o root -g root "${staged}" "${SBOX_NFT_CONF}"

  systemctl stop "${SBOX_FW_REVERT_UNIT}.timer" "${SBOX_FW_REVERT_UNIT}.service" >/dev/null 2>&1 || true
  systemctl reset-failed "${SBOX_FW_REVERT_UNIT}.timer" "${SBOX_FW_REVERT_UNIT}.service" >/dev/null 2>&1 || true
  if ! systemd-run --quiet --unit="${SBOX_FW_REVERT_UNIT}" \
    --description="sbox-pack: undo the firewall change unless it was confirmed" \
    --on-active="${SBOX_FW_REVERT_SECONDS}s" --timer-property=AccuracySec=1s \
    /bin/sh -c "${restore}; ${reload_prev}; rm -f '${staged}'"; then
    /bin/sh -c "${restore}" || true
    die "could not arm the automatic revert (systemd-run failed), so the firewall was not changed."
  fi
  if ! err=$(nft -f "${SBOX_NFT_CONF}" 2>&1); then
    systemctl stop "${SBOX_FW_REVERT_UNIT}.timer" >/dev/null 2>&1 || true
    systemctl start "${SBOX_FW_REVERT_UNIT}.service" || true
    die "loading the firewall rules failed, the previous state is back: ${err}"
  fi
  local ssh_port
  ssh_port=$(sbox_ssh_current_port)
  if ! nft list chain inet sbox input 2>/dev/null | grep -Eq "tcp dport (\\{[^}]*\\b${ssh_port}\\b[^}]*\\}|${ssh_port}) accept"; then
    systemctl stop "${SBOX_FW_REVERT_UNIT}.timer" >/dev/null 2>&1 || true
    systemctl start "${SBOX_FW_REVERT_UNIT}.service" || true
    die "the loaded firewall does not open the SSH port ${ssh_port}; the previous state is back."
  fi

  local keep=1
  if ((first)) && ! sbox_noninteractive; then
    local master ip
    master=$(master_user)
    ip=$(sbox_primary_ipv4)
    if ! whiptail --title "sbox-pack: confirm firewall" --yes-button "Keep" --no-button "Undo" --yesno \
      "The firewall is on: everything is dropped except $(sbox_firewall_ports | paste -sd' ' - | sed 's/tcp /tcp:/g; s/udp /udp:/g').

Keep this session open. In a NEW terminal, log in:

  ssh -p ${ssh_port} ${master}@${ip:-<this server>}

Choose Keep only if that worked. Undo, or no answer within ${SBOX_FW_REVERT_SECONDS} seconds, switches the firewall off again." 18 76; then
      keep=0
    fi
  fi
  if ((keep)); then
    if ! systemctl is-active --quiet "${SBOX_FW_REVERT_UNIT}.timer"; then
      warn "The automatic revert already ran, so the previous firewall state is back. Run sudo sbox install nftables --reinstall to try again."
      SBOX_FW_RESULT=reverted
      return 0
    fi
    systemctl stop "${SBOX_FW_REVERT_UNIT}.timer"
    rm -f -- "${staged}" "${prev}"
    log "Firewall rules loaded: open $(sbox_firewall_ports | paste -sd' ' -)."
    SBOX_FW_RESULT=kept
    sbox_file_record "${SBOX_NFT_CONF}"
  else
    systemctl stop "${SBOX_FW_REVERT_UNIT}.timer" >/dev/null 2>&1 || true
    systemctl start "${SBOX_FW_REVERT_UNIT}.service" || true
    warn "Undone: the previous firewall state is back."
    SBOX_FW_RESULT=reverted
  fi
}

# ---------------------------------------------------------------------------
# fail2ban (fail2ban app). jail.d/sbox.local enables a jail only for an
# installed app, because fail2ban refuses to start on a missing log file.
# sbox_finish re-renders it after every install run.
# ---------------------------------------------------------------------------

SBOX_F2B_JAIL="${SBOX_F2B_JAIL:-/etc/fail2ban/jail.d/sbox.local}"

# The SSH port(s) fail2ban should watch, comma-separated.
sbox_ssh_ports_csv() {
  sbox_firewall_ports | awk '$1 == "tcp"' | while read -r _ port; do
    case "${port}" in
      80 | 443 | 21 | 40000-40100 | *-*) ;;
      *) printf '%s\n' "${port}" ;;
    esac
  done | sort -un | paste -sd, -
}

sbox_fail2ban_refresh() {
  sbox_marker_installed fail2ban || [[ "${SBOX_F2B_INSTALLING:-0}" == 1 ]] || return 0
  local nginx=false vsftpd=false err
  if sbox_marker_installed nginx; then
    nginx=true
  fi
  if sbox_marker_installed vsftpd; then
    vsftpd=true
  fi
  local before=""
  [[ -f "${SBOX_F2B_JAIL}" ]] && before=$(<"${SBOX_F2B_JAIL}")
  if [[ "${nginx}" == true && ! -f /etc/fail2ban/filter.d/authelia.conf && -f "${SBOX_ROOT}/fail2ban/filter.d/authelia.conf" ]]; then
    sbox_install_file "${SBOX_ROOT}/fail2ban/filter.d/authelia.conf" /etc/fail2ban/filter.d/authelia.conf 0644
  fi
  # The [sbox-blacklist] jail needs its filter and action (servers that updated have neither yet).
  if [[ ! -f /etc/fail2ban/filter.d/sbox-blacklist.conf && -f "${SBOX_ROOT}/fail2ban/filter.d/sbox-blacklist.conf" ]]; then
    sbox_install_file "${SBOX_ROOT}/fail2ban/filter.d/sbox-blacklist.conf" /etc/fail2ban/filter.d/sbox-blacklist.conf 0644
  fi
  if [[ ! -f /etc/fail2ban/action.d/sbox-blacklist.conf && -f "${SBOX_ROOT}/fail2ban/action.d/sbox-blacklist.conf" ]]; then
    sbox_install_file "${SBOX_ROOT}/fail2ban/action.d/sbox-blacklist.conf" /etc/fail2ban/action.d/sbox-blacklist.conf 0644
  fi
  sbox_render_template "${SBOX_ROOT}/fail2ban/jail.d/sbox.local" "${SBOX_F2B_JAIL}" 0644 \
    "SSH_PORTS=$(sbox_ssh_ports_csv)" "NGINX=${nginx}" "VSFTPD=${vsftpd}"
  if sbox_dry_run; then
    return 0
  fi
  if [[ -f "${SBOX_F2B_JAIL}" && "$(<"${SBOX_F2B_JAIL}")" == "${before}" ]] && [[ -n "${before}" ]]; then
    return 0
  fi
  err=$(fail2ban-client -t 2>&1) || die "fail2ban-client -t rejects the jails: ${err}"
  if sbox_systemd_running && systemctl is-active --quiet fail2ban.service; then
    systemctl reload fail2ban.service
    log "fail2ban reloaded (jails for: sshd$([[ "${nginx}" == true ]] && printf ', nginx')$([[ "${vsftpd}" == true ]] && printf ', vsftpd'), recidive, sbox-blacklist)."
    # The permanent blacklist file is the truth for the [sbox-blacklist] jail: ban what the
    # jail lost (fail2ban's database, a restart) and keep nothing that was removed.
    if [[ -f "${SBOX_ROOT}/scripts/sbox-f2b" && -f /etc/fail2ban/sbox-blacklist.list ]]; then
      python3 "${SBOX_ROOT}/scripts/sbox-f2b" blacklist sync || warn "fail2ban blacklist sync failed"
    fi
  fi
}

# ---------------------------------------------------------------------------
# Host name (sbox hostname). The server's name lives in many places: the OS
# (hostnamectl, /etc/hostname, /etc/hosts), sbox.conf (SBOX_HOSTNAME,
# SBOX_WEB_HOST), the containers (SBOX_HOSTNAME = short name in ~/docker/.env,
# read by every compose fragment's `hostname:`), nginx's server_name and its
# certificate folder, Authelia (cookie domain, TOTP issuer, the master's
# email), vsftpd's certificate, the dashboard's allowed_hosts, SFTPGo's
# OpenID Connect settings, the WireGuard endpoint and ~/rtorrent-door.txt.
# `sbox hostname` shows them side by side; `sudo sbox hostname set <host>`
# renames all of them in one run (a server moved to another name). Lives in
# this library so servers get it with sbox update, without a new core file.
# ---------------------------------------------------------------------------

SBOX_HOSTS_FILE="${SBOX_HOSTS_FILE:-/etc/hosts}"
SBOX_HOSTNAME_FILE="${SBOX_HOSTNAME_FILE:-/etc/hostname}"

# 0 for an IPv4 or IPv6 address (an OS host name can never be one).
sbox_is_ip_address() {
  [[ "$1" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ || "$1" == *:* ]]
}

# The OS host name as hostnamectl keeps it (static), else hostname(1).
sbox_os_hostname() {
  local h=""
  if sbox_systemd_running && command -v hostnamectl >/dev/null 2>&1; then
    h=$(hostnamectl --static 2>/dev/null || true)
  fi
  [[ -n "${h}" ]] || h=$(hostname 2>/dev/null || true)
  printf '%s\n' "${h}"
}

# The names on the first 127.0.1.1 line of /etc/hosts (Debian's line for
# the machine's own name), or nothing.
sbox_hosts_own_line() {
  [[ -r "${SBOX_HOSTS_FILE}" ]] || return 0
  awk '$1 == "127.0.1.1" { sub(/#.*/, ""); $1 = ""; sub(/^ +/, ""); print; exit }' "${SBOX_HOSTS_FILE}"
}

# sbox_hosts_update <new host> <new short> <old name>...: rewrite
# /etc/hosts for the new name in one atomic replacement (Python, a temporary
# file in the same folder, 0644, os.replace; no .bak, no sed -i).
#   - the first 127.0.1.1 line becomes "127.0.1.1<TAB><host> <short>"
#     (other names on it that are not old names stay after them)
#   - 127.0.0.1 lines lose the old names (localhost and friends never move);
#     a line left with no name at all is dropped
#   - any other line that names one of the old names in full (::1, a public
#     address as cloud images write it) gets the new names in their place;
#     an old short name alone (e.g. "mail") is not enough to touch a line,
#     because it can belong to another machine
#   - no 127.0.1.1 line, and no line naming the new host: one is added
#     right after the first 127.0.0.1 line (or at the end)
# Comments, blank lines, IPv6 lines and unrelated entries are kept as they
# are. Prints "changed" or "unchanged"; with --dry-run (SBOX_DRY_RUN) only
# shows the difference.
sbox_hosts_update() {
  local new=$1 short=$2 dry=0
  shift 2
  sbox_dry_run && dry=1
  if [[ ! -f "${SBOX_HOSTS_FILE}" ]]; then
    log "${SBOX_HOSTS_FILE} does not exist; it gets a localhost line first."
    if ((dry)); then
      printf 'changed\n'
      return 0
    fi
    printf '127.0.0.1\tlocalhost\n' >"${SBOX_HOSTS_FILE}"
  fi
  python3 - "${SBOX_HOSTS_FILE}" "${dry}" "${new}" "${short}" "$@" <<'PYEOF'
import difflib
import ipaddress
import os
import sys
import tempfile

path, dry, new, short = sys.argv[1], sys.argv[2] == "1", sys.argv[3].lower(), sys.argv[4].lower()
protected = {"localhost", "localhost.localdomain", "ip6-localhost", "ip6-loopback"}


def is_ip(text):
    try:
        ipaddress.ip_address(text)
    except ValueError:
        return False
    return True


full = set()
for name in sys.argv[5:]:
    name = name.strip().lower()
    if name and not is_ip(name) and name not in protected:
        full.add(name)
old = set(full)
for name in full:
    if "." in name:
        part = name.split(".", 1)[0]
        if part and part not in protected:
            old.add(part)
wanted = [new] if new == short else [new, short]

with open(path, encoding="utf-8") as fh:
    lines = fh.read().splitlines()


def split(line):
    body, sep, comment = line.partition("#")
    return body.split(), (sep + comment) if sep else ""


def join(ip, names, comment):
    text = ip + "\t" + " ".join(names)
    return text + (" " + comment if comment else "")


def replace(names):
    out, placed = [], False
    for name in names:
        if name.lower() in old or name.lower() in wanted:
            if not placed:
                out.extend(wanted)
                placed = True
            continue
        out.append(name)
    return out


result, own_done, own_line = [], False, None
for line in lines:
    fields, comment = split(line)
    if len(fields) < 1 or not is_ip(fields[0]):
        result.append(line)
        continue
    ip, names = fields[0], fields[1:]
    lower = [n.lower() for n in names]
    if ip == "127.0.1.1" and not own_done:
        own_done = True
        rest = [n for n in names if n.lower() not in old and n.lower() not in wanted]
        new_line = join(ip, wanted + rest, comment)
        result.append(new_line if new_line != line else line)
        continue
    if ip == "127.0.0.1":
        kept = [n for n in names if n.lower() not in old or n.lower() in protected]
        if kept == names:
            result.append(line)
        elif kept:
            result.append(join(ip, kept, comment))
        continue
    if any(n in full for n in lower):
        changed = replace(names)
        result.append(line if changed == names else join(ip, changed, comment))
        continue
    result.append(line)


def names_new(entry):
    fields, _ = split(entry)
    return len(fields) > 1 and is_ip(fields[0]) and new in [n.lower() for n in fields[1:]]


if not own_done and not any(names_new(r) for r in result):
    entry = join("127.0.1.1", wanted, "")
    at = next((i + 1 for i, r in enumerate(result) if split(r)[0][:1] == ["127.0.0.1"]), len(result))
    result.insert(at, entry)

if result == lines:
    print("unchanged")
    sys.exit(0)
if dry:
    sys.stderr.write("".join(difflib.unified_diff(
        [x + "\n" for x in lines], [x + "\n" for x in result], path, path + " (new)")))
    print("changed")
    sys.exit(0)
target = os.path.realpath(path)
fd, tmp = tempfile.mkstemp(dir=os.path.dirname(target), prefix=".hosts.")
try:
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        fh.write("\n".join(result) + "\n")
    os.chmod(tmp, 0o644)
    os.replace(tmp, target)
except BaseException:
    os.unlink(tmp)
    raise
print("changed")
PYEOF
}

# Set the OS host name: hostnamectl on systemd, else /etc/hostname and
# hostname(1) (the test containers).
sbox_os_hostname_set() {
  local host=$1 tmp
  if sbox_systemd_running && command -v hostnamectl >/dev/null 2>&1; then
    sbox_run hostnamectl set-hostname "${host}"
    return 0
  fi
  if sbox_dry_run; then
    log "Would write ${host} to ${SBOX_HOSTNAME_FILE} and run hostname ${host}."
    return 0
  fi
  tmp=$(mktemp "$(dirname "${SBOX_HOSTNAME_FILE}")/.hostname.XXXXXX")
  printf '%s\n' "${host}" >"${tmp}"
  chmod 0644 "${tmp}"
  mv -f -- "${tmp}" "${SBOX_HOSTNAME_FILE}"
  hostname "${host}" 2>/dev/null || true
}

# The master's email in Authelia's user file follows the host name
# (<user>@<cookie host>). Only that line changes: the password hash and
# every other line are copied as they are, so no password is needed. Written
# atomically next to the file, 0640 authelia:authelia.
sbox_authelia_refresh_user_email() {
  local user=$1 host=$2 email tmp dir out
  email="${user}@$(sbox_authelia_host "${host}")"
  [[ -f "${SBOX_AUTHELIA_USERS}" ]] || return 0
  if sbox_dry_run; then
    log "Would set ${user}'s email in ${SBOX_AUTHELIA_USERS} to ${email} (password hash kept)."
    return 0
  fi
  [[ ! -L "${SBOX_AUTHELIA_USERS}" ]] || die "refusing to rewrite ${SBOX_AUTHELIA_USERS}: it is a symlink"
  dir=$(dirname "${SBOX_AUTHELIA_USERS}")
  tmp=$(mktemp "${dir}/.users.XXXXXX")
  out=$(python3 - "${SBOX_AUTHELIA_USERS}" "${tmp}" "${user}" "${email}" <<'PYEOF'
import re
import sys

src, dest, user, email = sys.argv[1:5]
with open(src, encoding="utf-8") as fh:
    lines = fh.read().split("\n")
block, indent, changed = False, None, False
for i, line in enumerate(lines):
    m = re.match(r"^(\s*)([^\s#:][^:]*):\s*$", line)
    if m and (indent is None or len(m.group(1)) <= indent):
        block = m.group(2).strip().strip("'\"") == user
        indent = len(m.group(1)) if block else None
        continue
    e = re.match(r"^(\s+)email:\s*(.*)$", line)
    if block and e:
        new = '%semail: "%s"' % (e.group(1), email)
        if new != line:
            lines[i] = new
            changed = True
with open(dest, "w", encoding="utf-8") as fh:
    fh.write("\n".join(lines))
print("changed" if changed else "unchanged")
PYEOF
  ) || {
    rm -f -- "${tmp}"
    die "could not rewrite ${SBOX_AUTHELIA_USERS}."
  }
  if [[ "${out}" != changed ]]; then
    rm -f -- "${tmp}"
    return 0
  fi
  chmod 0640 "${tmp}"
  if [[ "$(id -u)" -eq 0 ]] && getent passwd authelia >/dev/null 2>&1; then
    chown authelia:authelia "${tmp}"
  fi
  mv -f -- "${tmp}" "${SBOX_AUTHELIA_USERS}"
  log "Authelia: ${user}'s email is now ${email}."
}

# ~/rtorrent-door.txt names the web host in its URL. Rewrite it for a new
# host with the same token: the token is read as the master user (never
# logged, never an argument) and handed to sbox_rtorrent_add_door_write_txt.
sbox_rtorrent_add_door_refresh_host() {
  local host=$1 user home f token
  user=$(master_user)
  home=$(sbox_master_home)
  f="${home}/${SBOX_RT_DOOR_FILE}"
  [[ -f "${f}" && ! -L "${f}" ]] || return 0
  if grep -qF "https://${host}/rtorrent-add" "${f}" 2>/dev/null; then
    return 0
  fi
  if sbox_dry_run; then
    log "Would rewrite ~/${SBOX_RT_DOOR_FILE} for https://${host}/rtorrent-add (same token)."
    return 0
  fi
  token=$(runuser -u "${user}" -- sed -n 's/^  Password:  //p' "${f}" | head -n 1)
  if [[ -z "${token}" ]]; then
    warn "the master's ${SBOX_RT_DOOR_FILE} has no token line; run sudo sbox rtorrent add-door rotate for a new one."
    return 0
  fi
  sbox_rtorrent_add_door_write_txt "${user}" "${home}" "${host}" "${token}"
  token=""
  log "${SBOX_RT_DOOR_FILE} (in ${home}) now names https://${host}/rtorrent-add (token unchanged)."
}

# Installed Docker apps (container = service = app id) and whether their
# compose fragment sets `hostname: ${SBOX_HOSTNAME}`: "app 1" or "app 0".
_sbox_hostname_docker_apps() {
  local app frag
  while IFS= read -r app; do
    sbox_app_known "${app}" || continue
    [[ "${app}" != docker && "$(sbox_app_field "${app}" type)" == docker ]] || continue
    frag="$(sbox_root)/docker/compose.d/${app}.yml"
    if grep -qE '^[[:space:]]*hostname:[[:space:]]*\$\{SBOX_HOSTNAME\}' "${frag}" 2>/dev/null; then
      printf '%s 1\n' "${app}"
    else
      printf '%s 0\n' "${app}"
    fi
  done < <(sbox_markers_list)
}

# "<status> <hostname>" of a container (docker inspect), or nothing.
_sbox_container_state() {
  docker inspect -f '{{.State.Status}} {{.Config.Hostname}}' "$1" 2>/dev/null || true
}

# A certificate folder in /etc/nginx/ssl or the certbot lineage of that
# name is in use when a file in /etc/nginx or vsftpd.conf names it.
_sbox_cert_referenced() {
  local name=$1
  grep -rqsF -e "${SBOX_NGINX_SSL}/${name}/" -e "${SBOX_LE_DIR:-/etc/letsencrypt}/live/${name}/" \
    -- "${SBOX_NGINX_DIR}" "${SBOX_VSFTPD_CONF}"
}

# One line describing a certificate: "Let's Encrypt, expires <date>",
# "self-signed placeholder, expires <date>" or "missing".
_sbox_cert_describe() {
  local name=$1 f="${SBOX_NGINX_SSL}/$1/fullchain.pem" kind end
  if [[ ! -f "${f}" ]]; then
    printf 'missing (%s)\n' "${f}"
    return 0
  fi
  end=$(openssl x509 -noout -enddate -in "${f}" 2>/dev/null | cut -d= -f2) || end=""
  if sbox_cert_selfsigned "${f}"; then
    kind="self-signed placeholder"
  elif sbox_letsencrypt_installed "${name}" || openssl x509 -noout -issuer -in "${f}" 2>/dev/null | grep -q "Let's Encrypt"; then
    kind="Let's Encrypt"
  else
    kind="certificate"
  fi
  printf '%s, expires %s\n' "${kind}" "${end:-?}"
}

# sbox hostname [status]: every host-dependent setting side by side, with
# "!" in front of a setting that does not match the rest. Read-only; a file
# the caller may not read is reported as such (sudo shows everything).
sbox_hostname_status() {
  local -a drift=()
  local os fqdn own sbox_host web expect_short env_file env_host auth_host_env
  _row() { printf '  %-26s %s\n' "$1" "$2"; }
  _bad() {
    drift+=("$1")
    printf '  ! %s\n' "$1"
  }
  os=$(sbox_os_hostname)
  fqdn=$(hostname -f 2>/dev/null || true)
  own=$(sbox_hosts_own_line)
  sbox_host=$(sbox_conf_get SBOX_HOSTNAME 2>/dev/null || true)
  web=$(sbox_conf_get SBOX_WEB_HOST 2>/dev/null || true)

  printf 'Operating system\n'
  _row "static host name:" "${os:-(unknown)}"
  _row "FQDN (hostname -f):" "${fqdn:-(does not resolve)}"
  _row "hosts file 127.0.1.1:" "${own:-(no such line in ${SBOX_HOSTS_FILE})}"
  if [[ -n "${own}" && -n "${os}" && " ${own,,} " != *" ${os,,} "* ]]; then
    _bad "${SBOX_HOSTS_FILE}: the 127.0.1.1 line does not name ${os}."
  fi

  printf '\nsbox-pack settings (%s)\n' "${SBOX_CONF}"
  _row "SBOX_HOSTNAME:" "${sbox_host:-(not set)}"
  _row "SBOX_WEB_HOST:" "${web:-(not set)}"
  if [[ -n "${sbox_host}" && -n "${os}" && "${os,,}" != "${sbox_host,,}" ]]; then
    _bad "OS host name ${os} differs from SBOX_HOSTNAME ${sbox_host}."
  fi
  if [[ -n "${web}" && -n "${sbox_host}" && "${web,,}" != "${sbox_host,,}" ]]; then
    _bad "SBOX_HOSTNAME ${sbox_host} differs from SBOX_WEB_HOST ${web} (the site uses SBOX_WEB_HOST)."
  fi
  web=$(sbox_web_host)

  env_file=""
  if sbox_marker_installed docker && sbox_conf_get SBOX_MASTER >/dev/null 2>&1; then
    env_file=$(sbox_compose_env_file 2>/dev/null || true)
  fi
  if [[ -n "${env_file}" && ( -e "${env_file}" || -L "${env_file}" ) ]]; then
    printf '\nDocker (%s)\n' "${env_file}"
    expect_short=$(sbox_container_hostname)
    if [[ -r "${env_file}" ]]; then
      env_host=$(sbox_conf_get SBOX_HOSTNAME "${env_file}" 2>/dev/null || true)
      auth_host_env=$(sbox_conf_get SBOX_AUTHELIA_HOST "${env_file}" 2>/dev/null || true)
      _row "SBOX_HOSTNAME:" "${env_host:-(not set)} (expected: ${expect_short})"
      [[ -z "${auth_host_env}" ]] || _row "SBOX_AUTHELIA_HOST:" "${auth_host_env}"
      if [[ "${env_host}" != "${expect_short}" ]]; then
        _bad "containers are told host name ${env_host:-(none)}, expected ${expect_short} (short name of SBOX_HOSTNAME)."
      fi
      if [[ -n "${auth_host_env}" && "${auth_host_env}" != "$(sbox_authelia_host "${web}")" ]]; then
        _bad "SBOX_AUTHELIA_HOST ${auth_host_env} differs from $(sbox_authelia_host "${web}") (SFTPGo reaches Authelia under the web host)."
      fi
    else
      _row "SBOX_HOSTNAME:" "(cannot read ${env_file}; run with sudo)"
      env_host=${expect_short}
    fi
    if ! command -v docker >/dev/null 2>&1; then
      _row "containers:" "(docker is not installed)"
    elif ! docker ps -q >/dev/null 2>&1; then
      _row "containers:" "(run with sudo to inspect containers)"
    else
      local app uses st state chost n_ok=0 n_drift=0
      while read -r app uses; do
        ((uses)) || continue
        st=$(_sbox_container_state "${app}")
        [[ -n "${st}" ]] || continue
        state=${st%% *}
        chost=${st#* }
        if [[ "${chost}" == "${env_host}" ]]; then
          n_ok=$((n_ok + 1))
        else
          n_drift=$((n_drift + 1))
          _bad "container ${app} (${state}) runs with host name ${chost}, not ${env_host}; it needs to be re-created."
        fi
      done < <(_sbox_hostname_docker_apps)
      _row "containers:" "${n_ok} with host name ${env_host}, ${n_drift} drifted"
    fi
  fi

  if sbox_marker_installed nginx; then
    printf '\nWeb and TLS\n'
    local site="${SBOX_NGINX_DIR}/sites-available/sbox.conf" server_name="" name dir used
    if [[ -r "${site}" ]]; then
      server_name=$(awk '$1 == "server_name" && $2 != "_;" { sub(/;$/, "", $2); print $2; exit }' "${site}")
    fi
    _row "nginx server_name:" "${server_name:-(not found in ${site})}"
    if [[ -n "${server_name}" && "${server_name}" != "${web}" ]]; then
      _bad "nginx serves ${server_name}, but SBOX_WEB_HOST is ${web}."
    fi
    _row "certificate:" "${web}: $(_sbox_cert_describe "${web}")"
    if [[ -d "${SBOX_NGINX_SSL}" ]]; then
      for dir in "${SBOX_NGINX_SSL}"/*/; do
        [[ -d "${dir}" ]] || continue
        dir=${dir%/}
        name=${dir##*/}
        [[ "${name}" != "${web}" ]] || continue
        used="unused"
        _sbox_cert_referenced "${name}" && used="still named in a config file"
        _row "other certificate:" "${name}: $(_sbox_cert_describe "${name}") (${used})"
      done
    fi
    if [[ -f "${SBOX_AUTHELIA_CONF}" ]]; then
      if [[ -r "${SBOX_AUTHELIA_CONF}" ]]; then
        local a_url a_issuer want
        want=$(sbox_authelia_host "${web}")
        a_url=$(sed -n 's/^[[:space:]]*authelia_url:[[:space:]]*"\{0,1\}\([^"]*\)"\{0,1\}[[:space:]]*$/\1/p' "${SBOX_AUTHELIA_CONF}" | head -n 1)
        a_issuer=$(sed -n 's/^[[:space:]]*issuer:[[:space:]]*"\{0,1\}\([^"]*\)"\{0,1\}[[:space:]]*$/\1/p' "${SBOX_AUTHELIA_CONF}" | head -n 1)
        _row "Authelia portal:" "${a_url:-(not found)}"
        _row "Authelia TOTP issuer:" "${a_issuer:-(not found)}"
        if [[ "${a_url}" != "https://${want}/authelia" ]]; then
          _bad "Authelia's cookie domain/portal is ${a_url:-unset}, expected https://${want}/authelia."
        fi
      else
        _row "Authelia:" "(run with sudo to read ${SBOX_AUTHELIA_CONF})"
      fi
    fi
    if sbox_marker_installed dashboard; then
      if [[ -r "${SBOX_DASH_CONFIG}" ]]; then
        local allowed
        allowed=$(sed -n 's/^allowed_hosts = \[\(.*\)\]$/\1/p' "${SBOX_DASH_CONFIG}" | tr -d '"')
        _row "dashboard allowed_hosts:" "${allowed:-(not found)}"
        if [[ "${allowed}" != "${web}" ]]; then
          _bad "the dashboard accepts ${allowed:-nothing}, not ${web}."
        fi
      else
        _row "dashboard allowed_hosts:" "(cannot read ${SBOX_DASH_CONFIG})"
      fi
    fi
  fi

  local apps_header=0
  _apps() {
    ((apps_header)) || printf '\nOther apps\n'
    apps_header=1
  }
  if sbox_marker_installed vsftpd; then
    _apps
    local cert=""
    [[ -r "${SBOX_VSFTPD_CONF}" ]] && cert=$(sed -n 's/^rsa_cert_file=//p' "${SBOX_VSFTPD_CONF}" | head -n 1)
    _row "vsftpd certificate:" "${cert:-(not found in ${SBOX_VSFTPD_CONF})}"
    if [[ -n "${cert}" && "${cert}" != */"${web}"/fullchain.pem ]]; then
      _bad "vsftpd uses ${cert}, not the certificate of ${web}."
    fi
  fi
  if sbox_marker_installed sftpgo && sbox_conf_get SBOX_MASTER >/dev/null 2>&1; then
    _apps
    local oidc cfg=""
    oidc="$(sbox_docker_dir 2>/dev/null)/sftpgo/oidc.env"
    if [[ -r "${oidc}" ]]; then
      # Only the URL: the file also holds the client secret.
      cfg=$(sed -n 's/^SFTPGO_HTTPD__BINDINGS__0__OIDC__CONFIG_URL=//p' "${oidc}" | head -n 1)
      _row "SFTPGo OpenID config URL:" "${cfg:-(not set)}"
      if [[ "${cfg}" != "https://$(sbox_authelia_host "${web}")/authelia" ]]; then
        _bad "SFTPGo signs in through ${cfg:-nothing}, expected https://$(sbox_authelia_host "${web}")/authelia."
      fi
    elif [[ -e "${oidc}" ]]; then
      _row "SFTPGo OpenID config URL:" "(run with sudo to read ${oidc})"
    else
      _row "SFTPGo OpenID config URL:" "(no ${oidc})"
    fi
  fi
  if sbox_marker_installed wireguard; then
    _apps
    local ep kind="host name"
    ep=$(sbox_conf_get SBOX_WG_ENDPOINT 2>/dev/null || true)
    sbox_is_ip_address "${ep}" && kind="IP address"
    [[ -n "${ep}" ]] || kind="not set"
    _row "WireGuard endpoint:" "${ep:-(none)} (${kind})"
  fi
  if sbox_marker_installed rtorrent && [[ -f "${SBOX_RT_DOOR_CONF}" ]]; then
    _apps
    _row "ruTorrent add-only door:" "https://${web}/rtorrent-add"
    local door_home door_url=""
    door_home=$(sbox_master_home 2>/dev/null || true)
    if [[ -n "${door_home}" && -r "${door_home}/${SBOX_RT_DOOR_FILE}" ]]; then
      door_url=$(sed -n 's/^  URL:[[:space:]]*//p' "${door_home}/${SBOX_RT_DOOR_FILE}" | head -n 1)
      if [[ -n "${door_url}" && "${door_url}" != "https://${web}/rtorrent-add" ]]; then
        _bad "${door_home}/${SBOX_RT_DOOR_FILE} still names ${door_url}."
      fi
    fi
  fi

  printf '\n'
  if ((${#drift[@]} == 0)); then
    printf 'Everything names %s. Rename the server with: sudo sbox hostname set <new-host>\n' "${web}"
  else
    printf '%d setting(s) do not match (marked !). sudo sbox hostname set %s puts them in line again.\n' "${#drift[@]}" "${web}"
  fi
}

# sbox_hostname_set <host> <letsencrypt: yes|no|ask> <email> <old cert:
# remove|keep|ask>: rename the server (see the section comment). Nothing is
# changed before every check passed; after that every step runs even when
# Let's Encrypt or one container fails, so the server is never left half
# renamed (exit 1 then, with the reason in the summary).
sbox_hostname_set() {
  local new_host=${1:-} le_mode=${2:-ask} le_email=${3:-} old_cert_mode=${4:-ask}
  local new_short label master
  local -a labels=()

  # --- 1. checks, before anything changes -----------------------------------
  sbox_require_root "sbox hostname set"
  new_host=${new_host,,}
  [[ -n "${new_host}" ]] || usage_error "sbox hostname set needs a host name. See sbox hostname --help"
  if sbox_is_ip_address "${new_host}"; then
    usage_error "${new_host} is an IP address; a host name cannot be one."
  fi
  sbox_hostname_ok "${new_host}" || usage_error "${new_host} is not a valid host name (letters, digits, hyphens; labels separated by single dots)."
  IFS=. read -r -a labels <<<"${new_host}"
  for label in "${labels[@]}"; do
    [[ "${label}" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || usage_error "${new_host}: label '${label}' is not valid (1-63 letters, digits or hyphens, not starting or ending with a hyphen)."
  done
  new_short=${new_host%%.*}
  if [[ "${le_mode}" == yes ]]; then
    sbox_marker_installed nginx || die "--letsencrypt needs the nginx app (sudo sbox install nginx). Nothing was changed."
    sbox_public_hostname_ok "${new_host}" || usage_error "--letsencrypt needs a public DNS name (with a dot and a real top-level domain), not ${new_host}."
  fi
  if [[ -n "${le_email}" && ! "${le_email}" =~ ^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$ ]]; then
    usage_error "${le_email} does not look like an email address."
  fi
  master=$(master_user)

  local old_os_host old_sbox_host old_web_host
  old_os_host=$(sbox_os_hostname)
  old_sbox_host=$(sbox_conf_get SBOX_HOSTNAME 2>/dev/null || true)
  old_web_host=$(sbox_web_host)

  # --- 2. Let's Encrypt or not -------------------------------------------------
  local want_le=0
  case "${le_mode}" in
    yes) want_le=1 ;;
    no) want_le=0 ;;
    *)
      if sbox_marker_installed nginx && sbox_public_hostname_ok "${new_host}" && ! sbox_letsencrypt_installed "${new_host}"; then
        if sbox_dry_run; then
          log "Would not request a Let's Encrypt certificate for ${new_host} (pass --letsencrypt to request one in the same run)."
        elif sbox_noninteractive; then
          log "No Let's Encrypt certificate requested for ${new_host} (non-interactive; pass --letsencrypt to request one)."
        elif ask_yesno "Also request a new Let's Encrypt certificate for ${new_host} now? (DNS A/AAAA for ${new_host} must already point to this server. Choose No to keep a self-signed certificate for now and run \`sudo sbox install letsencrypt\` later.)" 14; then
          want_le=1
        fi
      fi
      ;;
  esac

  log "Renaming this server: ${old_os_host:-?} (sbox-pack: ${old_sbox_host:-?}, web: ${old_web_host:-?}) -> ${new_host} (containers: ${new_short})."
  local -a done_items=() reminders=() failed=()

  # --- 3. OS host name and /etc/hosts ------------------------------------------
  if [[ "${old_os_host}" != "${new_host}" ]]; then
    sbox_os_hostname_set "${new_host}"
    done_items+=("OS host name: ${new_host}")
  fi
  local hosts_out
  hosts_out=$(sbox_hosts_update "${new_host}" "${new_short}" "${old_os_host}" "${old_sbox_host}" "${old_web_host}") ||
    die "could not update ${SBOX_HOSTS_FILE}."
  if [[ "${hosts_out}" == changed ]]; then
    log "${SBOX_HOSTS_FILE}: names updated for ${new_host}."
    done_items+=("${SBOX_HOSTS_FILE}")
  fi

  # --- 4. sbox.conf ------------------------------------------------------------
  sbox_conf_set SBOX_HOSTNAME "${new_host}"
  if sbox_marker_installed nginx || sbox_conf_get SBOX_WEB_HOST >/dev/null 2>&1; then
    sbox_conf_set SBOX_WEB_HOST "${new_host}"
  fi
  done_items+=("${SBOX_CONF}: SBOX_HOSTNAME, SBOX_WEB_HOST")

  # --- 5. ~/docker/.env (containers' host name) --------------------------------
  local env_file="" docker_on=0 app uses st
  local -A ct_state=() ct_uses=()
  if sbox_marker_installed docker; then
    env_file=$(sbox_compose_env_file)
    [[ -f "${env_file}" ]] && docker_on=1
  fi
  if ((docker_on)); then
    # How each container is now (running or not), before anything touches
    # it: a stopped container stays stopped.
    while read -r app uses; do
      ct_uses[${app}]=${uses}
      st=""
      command -v docker >/dev/null 2>&1 && st=$(_sbox_container_state "${app}")
      ct_state[${app}]=${st:-absent}
    done < <(_sbox_hostname_docker_apps)
    sbox_conf_set SBOX_HOSTNAME "${new_short}" "${env_file}"
    done_items+=("${env_file}: SBOX_HOSTNAME=${new_short}")
  fi

  # --- 6. nginx, certificate, Authelia, vsftpd, dashboard, Let's Encrypt -------
  local le_failed=0
  if sbox_marker_installed nginx; then
    sbox_nginx_selfsigned "${new_host}"
    sbox_nginx_render_site "${new_host}"
    sbox_nginx_reload
    done_items+=("nginx site: server_name ${new_host}")
    if [[ -f "${SBOX_AUTHELIA_CONF}" ]]; then
      sbox_authelia_render_config "${new_host}"
      sbox_authelia_refresh_user_email "${master}" "${new_host}"
      sbox_systemctl restart authelia.service
      if sbox_systemd_running && ! sbox_dry_run; then
        _sbox_wait_url "http://127.0.0.1:9091/authelia/api/health" 30 || warn "Authelia did not answer on its health URL within 30 s (see: journalctl -u authelia)."
      fi
      done_items+=("Authelia: https://$(sbox_authelia_host "${new_host}")/authelia")
    fi
    if sbox_marker_installed vsftpd; then
      sbox_vsftpd_render "${new_host}"
      sbox_systemctl restart vsftpd.service
      done_items+=("vsftpd: certificate of ${new_host}")
    fi
    sbox_dash_refresh
    sbox_marker_installed dashboard && done_items+=("dashboard: allowed_hosts ${new_host}")
    if ((want_le)); then
      local -a le_args=(--hostname "${new_host}")
      [[ -z "${le_email}" ]] || le_args+=(--email "${le_email}")
      if sbox_dry_run; then
        log "Would run: sbox-le-install.sh ${le_args[*]}"
      else
        sbox_fetch letsencrypt/sbox-le-install.sh
        sbox_fetch letsencrypt/sbox-deploy
        if bash "$(sbox_root)/letsencrypt/sbox-le-install.sh" "${le_args[@]}"; then
          done_items+=("Let's Encrypt certificate for ${new_host}")
        else
          le_failed=1
          failed+=("Let's Encrypt for ${new_host}: the server WAS renamed (certificate now: $(_sbox_cert_describe "${new_host}")); fix DNS, then: sudo sbox install letsencrypt")
          warn "Let's Encrypt failed for ${new_host}. The server WAS renamed to ${new_host} all the same (certificate now: $(_sbox_cert_describe "${new_host}")). Once DNS for ${new_host} points here, run: sudo sbox install letsencrypt"
        fi
      fi
    fi
    sbox_nginx_drop_placeholders
  fi

  # --- 7. SFTPGo and the containers ----------------------------------------------
  if ((docker_on)); then
    if sbox_marker_installed sftpgo; then
      if sbox_sftpgo_oidc_refresh "${new_host}"; then
        done_items+=("SFTPGo: OpenID Connect via https://$(sbox_authelia_host "${new_host}")/authelia")
      fi
    fi
    local state chost need n_re=0
    for app in "${!ct_state[@]}"; do
      st=${ct_state[${app}]}
      if [[ "${st}" == absent ]]; then
        log "${app}: no container yet; it gets the new host name when it is created."
        continue
      fi
      state=${st%% *}
      chost=${st#* }
      need=0
      [[ "${app}" == sftpgo ]] && need=1
      if [[ "${ct_uses[${app}]}" == 1 && "${chost}" != "${new_short}" ]]; then
        need=1
      fi
      ((need)) || continue
      if [[ "${state}" == running || "${state}" == restarting ]]; then
        if sbox_compose up -d --no-deps --force-recreate "${app}"; then
          n_re=$((n_re + 1))
        else
          failed+=("container ${app}: re-create failed (sudo sbox update ${app}, or docker compose up -d ${app} in ~/docker)")
        fi
      else
        # Re-created with the new settings, but not started: it was stopped.
        if sbox_compose up --no-start --no-deps --force-recreate "${app}"; then
          n_re=$((n_re + 1))
        else
          failed+=("container ${app}: re-create failed")
        fi
      fi
    done
    ((n_re == 0)) || done_items+=("${n_re} container(s) re-created with host name ${new_short} (stopped ones stay stopped)")
    if [[ -x "$(sbox_root)/scripts/sbox-docker-status" ]] && ! sbox_dry_run; then
      "$(sbox_root)/scripts/sbox-docker-status" >/dev/null 2>&1 || true
    fi
  fi

  # --- 8. other files that name the host -----------------------------------------
  if sbox_marker_installed rtorrent; then
    local door
    door="$(sbox_master_home)/${SBOX_RT_DOOR_FILE}"
    if [[ -f "${door}" && ! -L "${door}" ]]; then
      sbox_rtorrent_add_door_refresh_host "${new_host}"
      done_items+=("${door}: https://${new_host}/rtorrent-add")
      reminders+=("ruTorrent add-only door: set https://${new_host}/rtorrent-add in your browser add-on (token unchanged).")
    fi
  fi
  if sbox_marker_installed wireguard; then
    local ep
    ep=$(sbox_conf_get SBOX_WG_ENDPOINT 2>/dev/null || true)
    if [[ -n "${ep}" && "${ep}" != "${new_host}" ]] && ! sbox_is_ip_address "${ep}" &&
      { [[ "${ep}" == "${old_sbox_host}" ]] || [[ "${ep}" == "${old_web_host}" ]]; }; then
      sbox_conf_set SBOX_WG_ENDPOINT "${new_host}"
      done_items+=("WireGuard endpoint: ${new_host}:<port>")
      reminders+=("WireGuard: peers already on your devices still connect to ${ep} until you change their Endpoint (sudo sbox wg peer sync rewrites the copies in ~/.wireguard).")
    fi
  fi
  sbox_guide_write
  if [[ -x "$(sbox_root)/scripts/sbox-health" ]] && ! sbox_dry_run; then
    "$(sbox_root)/scripts/sbox-health" >/dev/null 2>&1 || true
  fi

  # --- 9. the old Let's Encrypt certificate --------------------------------------
  if sbox_marker_installed nginx && [[ -n "${old_web_host}" && "${old_web_host}" != "${new_host}" ]] && sbox_hostname_ok "${old_web_host}"; then
    _sbox_hostname_old_cert "${old_web_host}" "${old_cert_mode}"
  fi

  # --- 10. summary ---------------------------------------------------------------
  if sbox_marker_installed syncthing; then
    reminders+=("Syncthing: its device name stays as it is until you rename it (Actions > Settings > General > Device Name).")
  fi
  if [[ -f "${SBOX_AUTHELIA_CONF}" && "$(sbox_authelia_policy)" == two_factor ]]; then
    reminders+=("Authelia TOTP: your authenticator entries keep working; only new enrolments show ${new_host} as issuer.")
  fi
  reminders+=("Bookmarks and other clients (FTP programs, browser bookmarks, add-ons) still name ${old_web_host:-the old name}: point them at ${new_host}.")
  local line
  if sbox_dry_run; then
    log "Dry run: nothing was changed."
    return 0
  fi
  log ""
  log "Renamed to ${new_host}. Updated:"
  for line in "${done_items[@]}"; do log "  - ${line}"; done
  log "Not changed by sbox-pack (yours to do):"
  for line in "${reminders[@]}"; do log "  - ${line}"; done
  if ((${#failed[@]} > 0)); then
    log "Needs attention:"
    for line in "${failed[@]}"; do log "  - ${line}"; done
    log "Check with: sbox hostname"
    return 1
  fi
  log "Check with: sbox hostname"
  ((le_failed == 0))
}

# The certificate of the old web host after a rename: Let's Encrypt keeps
# renewing it (and the dashboard warns when it expires once the name points
# elsewhere). Removed only when no config file names it any more: with
# --remove-old-cert, after a yes in a terminal, never unattended (then the
# command to do it later is shown).
_sbox_hostname_old_cert() {
  local old=$1 mode=$2 renewal dir
  renewal="${SBOX_LE_DIR:-/etc/letsencrypt}/renewal/${old}.conf"
  dir="${SBOX_NGINX_SSL}/${old}"
  if [[ ! -f "${renewal}" ]] && { [[ ! -f "${dir}/fullchain.pem" ]] || sbox_cert_selfsigned "${dir}/fullchain.pem"; }; then
    return 0
  fi
  if _sbox_cert_referenced "${old}"; then
    log "Keeping the certificate of ${old}: a file in ${SBOX_NGINX_DIR} or ${SBOX_VSFTPD_CONF} still names it."
    return 0
  fi
  local later="sudo certbot delete --cert-name ${old} && sudo rm -rf ${dir}"
  case "${mode}" in
    remove) ;;
    keep)
      log "Kept the unused certificate of ${old}. Remove it later with: ${later}"
      return 0
      ;;
    *)
      if sbox_noninteractive || sbox_dry_run; then
        log "Kept the unused certificate of ${old}. Remove it later with: ${later}"
        return 0
      fi
      if ! ask_yesno "The Let's Encrypt certificate of ${old} is not used any more. Remove it? (Otherwise certbot keeps renewing it, and renewals and expiry alerts fail once ${old} points at another server.)" 14; then
        log "Kept the certificate of ${old}. Remove it later with: ${later}"
        return 0
      fi
      ;;
  esac
  if [[ -f "${renewal}" ]]; then
    if command -v certbot >/dev/null 2>&1; then
      sbox_run certbot delete --non-interactive --cert-name "${old}" || warn "certbot delete --cert-name ${old} failed; see /var/log/letsencrypt/letsencrypt.log."
    else
      warn "certbot is not installed; ${renewal} stays."
    fi
  fi
  sbox_run rm -rf -- "${dir}"
  log "Removed the certificate of ${old}."
  if [[ -x "$(sbox_root)/scripts/sbox-health" ]] && ! sbox_dry_run; then
    "$(sbox_root)/scripts/sbox-health" >/dev/null 2>&1 || true
  fi
}
