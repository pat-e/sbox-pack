#!/usr/bin/env bash
# install.sh — stage 1 of an sbox-pack install on a fresh Debian 13 image.
#
# What it does: checks the machine (Debian 13, amd64, root, no other panel),
# installs git if it is missing, fetches the pinned release tag with git,
# checks every file of it, puts the sbox-pack core into /opt/sbox-pack and
# hands over to scripts/install-stage2.sh. Stage 2 runs bootstrap.sh (base
# tools, apt sources, unattended-upgrades), creates the master user and
# installs the selected apps.
#
# Where it fetches from: SBOX_REPO_URL below, any git server (GitHub,
# Forgejo, Gitea, GitLab, a bare repository over HTTPS or file://). Only
# standard git commands are used (ls-remote, fetch of a tag); no web API,
# no raw-file URL, no archive download. This file is the only one ever
# downloaded outside git. The installer writes the URL to
# /etc/sbox-pack/sbox.conf as SBOX_GIT_URL, and `sbox update` uses that line.
#
# Why two stages: a release pins two values in this file, the tag and the
# SHA256 of that tag's SHA256SUMS. SHA256SUMS covers every other file of the
# release, but it cannot cover this one, because this file contains
# SHA256SUMS's own hash. So this file only does what has to happen before
# anything can be verified; everything after that lives in files the
# checksums cover. scripts/release.sh writes the two pins.
#
# How to run it (download it from the web page of your git server, for
# example GitHub's "Raw" button on install.sh):
#   from a root shell (for example after `su -`):
#     bash <(curl -fsSL <raw URL of install.sh>)
#   as a sudo user, download it first. sudo closes every file descriptor
#   above 2, so `sudo bash <(curl ...)` finds no script to read:
#     curl -fsSLO <raw URL of install.sh>
#     sudo bash install.sh
#   The copy on main has no pin. It looks up the newest release tag with
#   git ls-remote and runs that tag's install.sh, which carries the pins and
#   checks every file (see follow_newest). Nothing else is ever taken from
#   main. A tag's own install.sh or SBOX_REF=<tag> installs that release.
#   on a test VM, from a checkout (no release tag needed):
#     sudo ./install.sh --local
#
# A second --local on a finished install refreshes /opt/sbox-pack and stops.
# Exit codes: 0 ok, 1 error, 2 usage.

set -Eeuo pipefail

# Start of the whole install (stage 1 hands it to the tag's install.sh and to
# stage 2, which prints the runtime at the end).
SBOX_START_TS=${SBOX_START_TS:-$(date +%s)}
export SBOX_START_TS

# ---------------------------------------------------------------------------
# Where sbox-pack comes from. A fork or a mirror changes SBOX_REPO_URL here
# (and nowhere else), commits it and runs scripts/release.sh <tag>.
#
# SBOX_REPO_URL: the git repository releases are fetched from; any git server
#   works (https://, ssh:// with a key, file://). It must carry the release
#   tags (vX.Y.Z). The installer saves it as SBOX_GIT_URL in
#   /etc/sbox-pack/sbox.conf, so `sbox update` keeps using this server.
#   An environment variable of the same name overrides this line.
# SBOX_REF_PINNED: the release tag this copy installs.
# SBOX_SUMS_PINNED: the sha256 of that tag's SHA256SUMS file.
#   release.sh writes both pins in the release commit only. main keeps the
#   placeholders; while they remain, install.sh hands over to the newest
#   release (follow_newest) or, with --local, runs this checkout.
#   (sbox update of older releases reads these two lines with sed: keep each
#   on its own line, without a comment behind it.)
# ---------------------------------------------------------------------------
SBOX_REPO_URL_ENV=${SBOX_REPO_URL:-}
SBOX_REPO_URL="https://github.com/pat-e/sbox-pack.git"   # any git server works
SBOX_REF_PINNED="v0.1.72"
SBOX_SUMS_PINNED="58fa8de5452fc8f1aa200c8737ae61b8c73478c84297c9f54ab9ebc79e5d312a"
SBOX_REPO_URL=${SBOX_REPO_URL_ENV:-${SBOX_REPO_URL}}
unset SBOX_REPO_URL_ENV

# The local git copy (root only) and the checked releases exported from it,
# shared with scripts/lib/common.sh, which uses the same paths for updates.
# Only tests and dry runs point them elsewhere.
SBOX_GIT_CACHE="${SBOX_GIT_CACHE:-/var/cache/sbox-pack/git}"
SBOX_RELEASE_CACHE="${SBOX_RELEASE_CACHE:-/var/cache/sbox-pack/releases}"

# Copied from the checked release into /opt/sbox-pack before stage 2 runs.
# Apps' files are taken from the same release later, only for selected apps.
# `sbox update` of older releases reads this list (one path per line).
CORE_FILES=(
  scripts/lib/common.sh
  scripts/lib/docker.sh
  scripts/lib/web.sh
  scripts/lib/security.sh
  scripts/lib/dashboard.sh
  scripts/lib/hostname.sh
  scripts/lib/backup.sh
  scripts/install-stage2.sh
  scripts/sbox
  scripts/apps.conf
  scripts/bootstrap.sh
  bootstrap/eza.sources
  bootstrap/microsoft-powershell.sources
  bootstrap/20auto-upgrades
  bootstrap/50-autorestart.conf
  REPOSITORY
  VERSION
)

# Keys an answers file may set. scripts/lib/common.sh carries the same list
# as SBOX_ANSWER_KEYS (this file runs before the library is on disk); a test
# keeps the two equal. Anything named like a password is rejected.
ANSWERS_KEYS="SBOX_REF SBOX_MASTER SBOX_APPS SBOX_IMPORT SBOX_HOSTNAME SBOX_SSH_PORT SBOX_SSH_CONFIRM SBOX_FW_CONFIRM SBOX_LE_HOSTNAME SBOX_LE_EMAIL SBOX_LE_STAGING SBOX_F2B_IGNORE SBOX_WG_ENDPOINT SBOX_WG_PORT SBOX_WG_SUBNET SBOX_WG_WAN SBOX_TZ SBOX_DOCKER_IPV6 SBOX_REBOOT"

usage() {
  cat <<'EOF'
Usage: install.sh [--local] [--dry-run] [--answers FILE] [--import DIR] [--password-stdin]
       install.sh --resume [--dry-run]

Set up a freshly installed Debian 13 server with sbox-pack.

  from a root shell (e.g. after su -):
    bash <(curl -fsSL <raw URL of install.sh>)

  as a sudo user, download it first:
    curl -fsSLO <raw URL of install.sh>
    sudo bash install.sh

Releases come from the git repository named in SBOX_REPO_URL at the top of
this file (any git server; an environment variable of the same name
overrides it). git and ca-certificates are installed with apt-get if they are
missing. The URL is saved as SBOX_GIT_URL in /etc/sbox-pack/sbox.conf for
sbox update.

The copy on main installs the newest release: the newest vX.Y.Z, or the
newest pre-release (vX.Y.Z-rc.N) while no final one exists. It fetches that
release with git and runs its install.sh; that one checks every file against
the release's checksums. SBOX_REF=<tag> (environment or answers file) picks a
release instead. Branches are never installed.

`sudo bash <(curl ...)` does not work: sudo closes the pipe bash would read
the script from.

Test VM, from a checkout of this repository (no release tag yet):

  sudo ./install.sh --local --dry-run
  sudo ./install.sh --local

--local copies this checkout to /opt/sbox-pack, without .git, private/,
readme_bot.md and anything .gitignore lists. It fetches nothing with git. A second run, once the master user exists, only refreshes those
scripts. Install later apps with sudo sbox install.

--dry-run prints what would change. It does not install packages, copy the
tree, or read a password.

--answers FILE turns on non-interactive mode. Lines are KEY=VALUE (the value
may be in quotes) and are not executed as shell. The file must not contain a
password. SBOX_APPS is a comma- or space-separated list of apps; set it empty
for no optional app. Leaving SBOX_APPS unset is an error in this mode.

The master password is typed twice into the dialog. In non-interactive mode
it is read from SBOX_MASTER_PASSWORD_FILE (mode 0600, exactly one line) or,
with --password-stdin, from stdin. It is never an environment variable or a
command argument. Minimum length is 8.

--import DIR is remembered for later app installers, which copy DIR/<app>/.

--resume finishes an install that did not finish (an app script failed, a
container started too slowly on a busy server, the connection dropped): it
runs sudo sbox resume, which installs the apps still missing and runs the
final setup again. It fetches nothing and does not update sbox-pack. When the
earlier install stopped before sbox was set up, --resume starts the install
again as usual (the master user is kept). A plain install.sh on such a
server offers to resume as well.

Apps whose scripts/install/<app>.sh is not in the tree yet are skipped and
not marked installed. This script does not change SSH; the base app does.

Exit codes: 0 ok, 1 error, 2 usage.
EOF
}

log() {
  printf '%s\n' "$*" >&2
}

# In a terminal an error stands out: empty lines around it, bold red (not
# with NO_COLOR or TERM=dumb). Piped or logged, the plain line.
die() {
  if [[ -t 2 ]]; then
    if [[ -z "${NO_COLOR:-}" && "${TERM:-dumb}" != dumb ]]; then
      printf '\n\033[1;31msbox-pack: %s\033[0m\n\n' "$*" >&2
    else
      printf '\nsbox-pack: %s\n\n' "$*" >&2
    fi
  else
    printf 'sbox-pack: %s\n' "$*" >&2
  fi
  exit 1
}

usage_error() {
  printf 'sbox-pack: %s\n' "$*" >&2
  exit 2
}

# Staging directory, removed by the EXIT trap. Cleared once it has been moved
# into place, so the trap can never delete /opt/sbox-pack.
CLEAN_DIR=""

on_exit() {
  local status=$?
  if [[ -n "${CLEAN_DIR}" && -d "${CLEAN_DIR}" ]]; then
    rm -rf "${CLEAN_DIR}"
  fi
  if [[ -n "${GIT_LOG}" ]]; then
    rm -f -- "${GIT_LOG}"
  fi
  if [[ -n "${CACHE_SCRATCH}" && -d "${CACHE_SCRATCH}" ]]; then
    rm -rf -- "${CACHE_SCRATCH}"
  fi
  # A fresh install that stopped before /opt/sbox-pack existed leaves no
  # /var/cache/sbox-pack behind (fetch_release clears the flag on success).
  if ((status != 0 && CACHE_CREATED == 1)) && [[ ! -d /opt/sbox-pack ]]; then
    rm -rf -- "$(dirname "${SBOX_RELEASE_CACHE}")"
  fi
  exit "${status}"
}

pin_is_placeholder() {
  [[ "${SBOX_REF_PINNED}" == "__SBOX_REF__" || "${SBOX_SUMS_PINNED}" == "__SBOX_SHA256SUMS__" ]]
}

ref_valid() {
  [[ "$1" =~ ^v[0-9]+\.[0-9]+\.[0-9]+([.+-][A-Za-z0-9.]+)?$ ]]
}

# One pair of matching quotes around a value is dropped, so KEY="a b" and
# KEY=a b mean the same. A trailing CR from a Windows editor is dropped too.
unquote_value() {
  local v=$1
  v=${v%$'\r'}
  if ((${#v} >= 2)); then
    case "${v}" in
      \"*\" | \'*\') v=${v:1:${#v}-2} ;;
    esac
  fi
  printf '%s' "${v}"
}

# Same rules as sbox_load_answers in common.sh. Used before that file exists.
parse_answers_inline() {
  local file=$1 line key val
  [[ -f "${file}" ]] || die "answers file not found: ${file}"
  while IFS= read -r line || [[ -n "${line}" ]]; do
    [[ "${line}" =~ ^[[:space:]]*# ]] && continue
    [[ -z "${line//[[:space:]]/}" ]] && continue
    if [[ ! "${line}" =~ ^([A-Z][A-Z0-9_]*)=(.*)$ ]]; then
      die "bad line in ${file}: ${line%%=*}"
    fi
    key=${BASH_REMATCH[1]}
    val=$(unquote_value "${BASH_REMATCH[2]}")
    case "${key}" in
      *PASSWORD* | *SECRET* | *TOKEN* | *PRIVATE*)
        die "the answers file must not contain ${key}. Pass the master password via SBOX_MASTER_PASSWORD_FILE."
        ;;
    esac
    case " ${ANSWERS_KEYS} " in
      *" ${key} "*) ;;
      *) die "unknown key in ${file}: ${key}" ;;
    esac
    printf -v "${key}" '%s' "${val}"
    export "${key?}"
  done <"${file}"
}

check_password_flags() {
  if [[ -n "${SBOX_MASTER_PASSWORD:-}" ]]; then
    unset SBOX_MASTER_PASSWORD
    die "SBOX_MASTER_PASSWORD must not be set. Use SBOX_MASTER_PASSWORD_FILE (mode 0600) or --password-stdin."
  fi
  if [[ "${PASSWORD_STDIN}" == 1 ]]; then
    if [[ -z "${ANSWERS}" && "${SBOX_NONINTERACTIVE:-0}" != 1 ]]; then
      usage_error "--password-stdin is for non-interactive runs and needs --answers FILE. Without one, the password is typed into the dialog."
    fi
    if [[ -n "${SBOX_MASTER_PASSWORD_FILE:-}" ]]; then
      usage_error "use either --password-stdin or SBOX_MASTER_PASSWORD_FILE, not both."
    fi
  fi
}

# Stage 2 reads its mode from these variables; exec keeps exported ones.
# Every value is written out (0 or 1), so stage 2 never sees a stale value
# from the caller's environment.
export_handoff() {
  export SBOX_STAGE1=1
  export SBOX_LOCAL="${LOCAL}"
  export SBOX_DRY_RUN="${DRY}"
  export SBOX_PASSWORD_STDIN="${PASSWORD_STDIN}"
  export SBOX_ANSWERS_FILE="${ANSWERS}"
  export SBOX_IMPORT_FLAG="${IMPORT_FLAG}"
}

# An install that started (stage 2 wrote this file) and did not finish.
# Same path as SBOX_INSTALL_PENDING in scripts/lib/common.sh.
install_pending() {
  [[ -f "${SBOX_INSTALL_PENDING:-/var/lib/sbox-pack/install-pending}" ]]
}

install_finished() {
  [[ -e /usr/local/sbin/sbox ]] || return 1
  [[ -f /etc/sbox-pack/sbox.conf ]] || return 1
  grep -Eq '^SBOX_MASTER=[a-z][a-z0-9_-]{0,31}$' /etc/sbox-pack/sbox.conf
}

# --- --local: copy the checkout, minus private and git-ignored files ---

GITIGNORE_RULES=()

load_gitignore() {
  local src=$1 line
  GITIGNORE_RULES=()
  [[ -f "${src}/.gitignore" ]] || return 0
  while IFS= read -r line || [[ -n "${line}" ]]; do
    line=${line%$'\r'}
    [[ -z "${line//[[:space:]]/}" || "${line}" == \#* ]] && continue
    GITIGNORE_RULES+=("${line}")
  done <"${src}/.gitignore"
}

# The part of gitignore(5) this repository uses: "!" re-includes, a trailing
# "/" matches directories only, a pattern containing "/" is anchored at the
# checkout root, any other pattern is matched against each path component.
# The last matching rule wins, as in git. rel is a file path.
gitignored() {
  local rel=$1 rule pat negate dir_only hit=1 i last
  local -a comps=()
  IFS=/ read -r -a comps <<<"${rel}"
  last=$((${#comps[@]} - 1))
  for rule in "${GITIGNORE_RULES[@]+"${GITIGNORE_RULES[@]}"}"; do
    pat=${rule}
    negate=0
    if [[ "${pat}" == '!'* ]]; then
      negate=1
      pat=${pat#!}
    fi
    dir_only=0
    if [[ "${pat}" == */ ]]; then
      dir_only=1
      pat=${pat%/}
    fi
    local matched=0
    if [[ "${pat}" == */* ]]; then
      pat=${pat#/}
      # shellcheck disable=SC2053 # the pattern is a glob on purpose
      if [[ "${dir_only}" == 0 && "${rel}" == ${pat} ]] || [[ "${rel}" == ${pat}/* ]]; then
        matched=1
      fi
    else
      for ((i = 0; i <= last; i++)); do
        if ((i == last)) && [[ "${dir_only}" == 1 ]]; then
          continue
        fi
        # shellcheck disable=SC2053 # the pattern is a glob on purpose
        if [[ "${comps[i]}" == ${pat} ]]; then
          matched=1
          break
        fi
      done
    fi
    if ((matched)); then
      if ((negate)); then
        hit=1
      else
        hit=0
      fi
    fi
  done
  return "${hit}"
}

# 0 = leave this file out of /opt/sbox-pack. The private brief, private/ and
# .git are always left out, even if .gitignore were missing. SHA256SUMS,
# VERSION and REPOSITORY belong to a release; a local copy writes its own
# VERSION (local) and REPOSITORY.
skip_rel() {
  local rel=$1 base
  base=${rel##*/}
  case "${rel}" in
    .git | .git/* | */.git/* | private | private/* | */private/* | readme_bot.md | */readme_bot.md)
      return 0
      ;;
    SHA256SUMS | VERSION | REPOSITORY)
      return 0
      ;;
  esac
  case "${base}" in
    *~ | *.bak | *.bak-*) return 0 ;;
  esac
  gitignored "${rel}"
}

# Move the staging tree into place. The old tree becomes /opt/sbox-pack.prev.
commit_staging() {
  local staging=$1
  if [[ -d /opt/sbox-pack ]]; then
    rm -rf /opt/sbox-pack.prev
    mv /opt/sbox-pack /opt/sbox-pack.prev
  fi
  if ! mv "${staging}" /opt/sbox-pack; then
    if [[ -d /opt/sbox-pack.prev && ! -d /opt/sbox-pack ]]; then
      mv /opt/sbox-pack.prev /opt/sbox-pack || true
    fi
    die "could not move the new tree into /opt/sbox-pack"
  fi
  if [[ "${CLEAN_DIR}" == "${staging}" ]]; then
    CLEAN_DIR=""
  fi
}

# mktemp -d creates mode 0700. /opt/sbox-pack must be 0755, because
# `sbox list` and `sbox users` run without sudo through the symlink.
make_staging() {
  install -d -m 0755 /opt
  CLEAN_DIR=$(mktemp -d /opt/sbox-pack.staging.XXXXXX)
  chmod 0755 "${CLEAN_DIR}"
}

# The repository keeps the program in src/ (install.sh, README.md and docs/
# stay at the top); a release tag and /opt/sbox-pack have it at the top
# (scripts/release.sh moves it there). A checkout with src/ is copied the
# same way: src/<path> becomes /opt/sbox-pack/<path>.
publish_tree() {
  local src=$1 strip=""
  if [[ -d "${src}/src/scripts/lib" ]]; then
    strip=src/
  fi
  [[ -d "${src}/${strip}scripts/lib" ]] || die "not an sbox-pack checkout: ${src}"
  [[ "${src}" != /opt/sbox-pack ]] || die "refusing to copy /opt/sbox-pack onto itself. Run install.sh from a checkout."
  load_gitignore "${src}"
  make_staging
  local path rel mode
  while IFS= read -r -d '' path; do
    rel=${path#./}
    if skip_rel "${rel}"; then
      continue
    fi
    mode=$(stat -c '%a' "${src}/${rel}")
    install -D -m "${mode}" -o root -g root -- "${src}/${rel}" "${CLEAN_DIR}/${rel#"${strip}"}"
  done < <(cd "${src}" && find -P . -path ./.git -prune -o -type f -print0)
  for rel in "${CORE_FILES[@]}"; do
    [[ "${rel}" == VERSION || "${rel}" == REPOSITORY ]] && continue
    [[ -f "${CLEAN_DIR}/${rel}" ]] || die "the checkout copy is missing ${rel}"
  done
  if [[ -e "${CLEAN_DIR}/readme_bot.md" || -e "${CLEAN_DIR}/private" ]]; then
    die "private files were copied into the staging tree. Nothing was installed."
  fi
  printf '%s\n' local >"${CLEAN_DIR}/VERSION"
  # A release carries the URL it was made for (release.sh); a checkout copy
  # takes this file's.
  printf '%s\n' "${SBOX_REPO_URL}" >"${CLEAN_DIR}/REPOSITORY"
  chmod 0644 "${CLEAN_DIR}/VERSION" "${CLEAN_DIR}/REPOSITORY"
  # The sbox symlink is executed directly, so it must be executable even
  # when the checkout itself lost its modes (a zip download, a copy via FAT).
  chmod 0755 "${CLEAN_DIR}/scripts/sbox" "${CLEAN_DIR}/scripts/install-stage2.sh" "${CLEAN_DIR}/scripts/bootstrap.sh"
  commit_staging "${CLEAN_DIR}"
  log "Copied the checkout to /opt/sbox-pack (VERSION=local)."
}

link_manager() {
  install -d -m 0755 /usr/local/sbin
  ln -sfn /opt/sbox-pack/scripts/sbox /usr/local/sbin/sbox
}

# --resume, or the offer in update_existing: hand over to the installed
# `sbox resume` (it installs the apps still missing and runs the final setup
# again). Nothing is fetched. When sbox was never set up, the earlier install
# stopped too early for that: return, and the caller installs as usual (the
# master user of that run is reused).
run_resume() {
  local status=0
  preflight_os
  preflight_arch
  if ! install_finished; then
    log "The earlier install stopped before sbox was set up. Starting the install again."
    return 0
  fi
  if [[ "${LOCAL}" == 1 && "${DRY}" == 0 ]]; then
    log "Refreshing /opt/sbox-pack from this checkout first."
    publish_tree "${SCRIPT_DIR}"
    link_manager
  fi
  if ! /opt/sbox-pack/scripts/sbox resume --help >/dev/null 2>&1; then
    die "The installed sbox-pack predates sbox resume, so it cannot resume. Finish the install with: sudo sbox (the checklist), or sudo sbox install <app>. Nothing was changed."
  fi
  if [[ -n "${ANSWERS}" ]]; then
    parse_answers_inline "${ANSWERS}"
    export SBOX_NONINTERACTIVE=1
  fi
  export SBOX_PASSWORD_STDIN="${PASSWORD_STDIN}"
  if [[ "${DRY}" == 1 ]]; then
    /usr/local/sbin/sbox resume --dry-run || status=$?
  else
    /usr/local/sbin/sbox resume || status=$?
  fi
  exit "${status}"
}

# --- machine checks. Same rules as the sbox_assert_* functions in common.sh,
# which stage 2 runs again. They must pass before anything is written. ---

preflight_os() {
  local file=/etc/os-release line key val id="" version="" codename=""
  [[ -r "${file}" ]] || die "cannot read ${file}. sbox-pack installs only on Debian 13. Nothing was changed."
  while IFS= read -r line || [[ -n "${line}" ]]; do
    [[ "${line}" =~ ^[[:space:]]*# ]] && continue
    [[ "${line}" == *=* ]] || continue
    key=${line%%=*}
    val=${line#*=}
    val=${val#\"}
    val=${val%\"}
    case "${key}" in
      ID) id=${val} ;;
      VERSION_ID) version=${val} ;;
      VERSION_CODENAME) codename=${val} ;;
    esac
  done <"${file}"
  if [[ "${id}" != debian || "${version}" != 13 ]]; then
    die "This machine is ${id:-unknown} ${version:-unknown}. sbox-pack installs only on a fresh Debian 13. Nothing was changed."
  fi
  if [[ -n "${codename}" && "${codename}" != trixie ]]; then
    die "Debian 13 reports codename ${codename}, not trixie. Refusing to continue."
  fi
}

preflight_arch() {
  local arch
  arch=$(dpkg --print-architecture 2>/dev/null || true)
  if [[ -z "${arch}" ]]; then
    case "$(uname -m)" in
      x86_64) arch=amd64 ;;
      *) arch=$(uname -m) ;;
    esac
  fi
  [[ "${arch}" == amd64 ]] || die "This machine is ${arch}. sbox-pack installs only on amd64. Nothing was changed."
}

preflight_clean() {
  local -a hits=()
  local lock site base foreign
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
    foreign=0
    shopt -s nullglob
    local -a sites=(/etc/nginx/sites-enabled/*)
    shopt -u nullglob
    if ((${#sites[@]} == 0)); then
      foreign=1
    fi
    for site in "${sites[@]+"${sites[@]}"}"; do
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

# The first Debian archive URI in the apt sources. debian-security is skipped:
# it has no dists/trixie, only dists/trixie-security.
# Same rules as sbox_debian_mirror_uri in common.sh: Debian's own source
# files only (a docker.sources line also says "debian").
preflight_mirror() {
  local f line uri
  shopt -s nullglob
  local -a files=(/etc/apt/sources.list.d/debian.sources /etc/apt/sources.list)
  shopt -u nullglob
  for f in "${files[@]+"${files[@]}"}"; do
    [[ -f "${f}" ]] || continue
    while IFS= read -r line || [[ -n "${line}" ]]; do
      uri=""
      if [[ "${line}" =~ ^[[:space:]]*URIs:[[:space:]]*(https?://[^[:space:]]+) ]]; then
        uri=${BASH_REMATCH[1]}
      elif [[ "${line}" =~ ^deb[[:space:]]+ ]] && [[ "${line}" =~ (https?://[^[:space:]]+) ]]; then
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

# The Debian mirror, when curl is there to ask it. A fresh minimal Debian
# may have no curl: then apt-get update (for git, or in bootstrap) is the
# mirror check. The git server is checked by the fetch itself, which names
# the URL and git's own message when it fails.
preflight_network() {
  local mirror
  if ! command -v curl >/dev/null 2>&1; then
    log "curl is not installed; apt-get update checks the Debian mirror."
    return 0
  fi
  mirror=$(preflight_mirror)
  log "Checking the Debian mirror (${mirror})."
  if ! curl -fsSL --connect-timeout 15 --max-time 30 -o /dev/null "${mirror}/dists/trixie/Release"; then
    die "Cannot reach the Debian mirror at ${mirror}. Nothing was changed."
  fi
}

# --- release download (git only) ---
#
# The release comes from SBOX_REPO_URL with plain git: `git fetch` of the one
# tag into a bare local copy (SBOX_GIT_CACHE), `git archive` of that tag into
# SBOX_RELEASE_CACHE/<tag>. Nothing in that export is used until all of this
# holds, else the install stops and nothing outside the cache was changed:
#   - the tag exists on the server and was fetched as refs/tags/<tag>;
#   - it holds no symbolic link and no submodule (git modes 120000/160000);
#   - the sha256 of its SHA256SUMS is SBOX_SUMS_PINNED (this file's pin);
#   - its install.sh is pinned to the same tag and SHA256SUMS hash;
#   - every file matches SHA256SUMS, and every file except install.sh and
#     SHA256SUMS itself is listed there (nothing unchecked rides along);
#   - VERSION names the tag.
# scripts/lib/common.sh (sbox_release_tree) applies the same rules to
# updates; stage 2 and the app installers take their files from this export
# and check each one again. A tampered mirror therefore fails closed.

core_mode() {
  case "$1" in
    scripts/sbox | *.sh) printf '%s\n' 0755 ;;
    *) printf '%s\n' 0644 ;;
  esac
}

verify_core_file() {
  local rel=$1 file=$2 sums=$3 expected actual
  expected=$(awk -v path="${rel}" '$2 == path { print $1; exit }' "${sums}")
  [[ -n "${expected}" ]] || die "SHA256SUMS has no entry for ${rel}"
  [[ "${expected}" =~ ^[0-9a-fA-F]{64}$ ]] || die "SHA256SUMS entry for ${rel} is not a sha256 hex digest"
  actual=$(sha256sum "${file}" | awk '{ print $1 }')
  [[ "${actual,,}" == "${expected,,}" ]] || die "checksum mismatch for ${rel}"
}

# git and the CA certificates for https://. Installed only when missing,
# with apt-get as everywhere else (lock timeout for a fresh box's apt-daily
# run). A dry run installs nothing, so it needs git already.
ensure_git() {
  local -a want=()
  command -v git >/dev/null 2>&1 || want+=(git)
  [[ -f /etc/ssl/certs/ca-certificates.crt ]] || want+=(ca-certificates)
  ((${#want[@]} > 0)) || return 0
  if [[ "${DRY}" == 1 ]]; then
    die "this dry run needs ${want[*]}, and a dry run installs no packages. As root: apt-get install ${want[*]}. Nothing was changed."
  fi
  log "Installing ${want[*]} (apt-get)."
  export DEBIAN_FRONTEND=noninteractive
  # --error-on=any: offline, apt-get update only warns and exits 0.
  apt-get -o DPkg::Lock::Timeout=300 update -qq --error-on=any ||
    die "apt-get update failed, so ${want[*]} could not be installed. Check the Debian mirror in /etc/apt/sources.list.d/. Nothing else was changed."
  apt-get -o DPkg::Lock::Timeout=300 install -y -qq --no-install-recommends "${want[@]}" >/dev/null ||
    die "apt-get could not install ${want[*]}. Nothing else was changed."
  command -v git >/dev/null 2>&1 || die "git is still missing after apt-get install git."
}

# Dry runs and tests keep the git copy and the export in a scratch folder,
# removed at exit; a real install keeps them in /var/cache/sbox-pack.
# Exported so the tag's install.sh (follow_newest) and stage 2 use them too.
CACHE_SCRATCH=""
use_scratch_cache() {
  [[ "${DRY}" == 1 && -z "${SBOX_CACHE_GIVEN:-}" ]] || return 0
  CACHE_SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/sbox-pack-cache.XXXXXX")
  SBOX_GIT_CACHE="${CACHE_SCRATCH}/git"
  SBOX_RELEASE_CACHE="${CACHE_SCRATCH}/releases"
  SBOX_CACHE_GIVEN=1
  export SBOX_GIT_CACHE SBOX_RELEASE_CACHE SBOX_CACHE_GIVEN
}

# A failed fresh install leaves no cache folder it created behind.
CACHE_CREATED=0
GIT_LOG=""
GIT_TAG=""

# $1 = what failed. $2 = fetch (git could not get the tag: wrong URL or tag,
# server down) or check (the tag came but is not the pinned release).
git_fail() {
  local what=$1 kind=${2:-fetch}
  {
    printf 'sbox-pack: %s\n' "${what}"
    printf '  repository: %s\n' "${SBOX_REPO_URL}"
    printf '  tag:        %s\n' "${GIT_TAG:-?}"
    if [[ -n "${GIT_LOG}" && -s "${GIT_LOG}" ]]; then
      printf '  git said:\n'
      sed 's/^/    /' "${GIT_LOG}"
    fi
  } >&2
  if [[ "${kind}" == check ]]; then
    die "This repository's copy of ${GIT_TAG:-the release} is not the release this install.sh was made for (changed or damaged). Nothing was installed."
  fi
  die "Nothing was installed. Check SBOX_REPO_URL at the top of install.sh (or the SBOX_REPO_URL environment variable) and that the server carries the release tags."
}

# Fetch tag $1 into the bare copy. Smart HTTP, ssh and file:// take a
# shallow fetch (only that tag's files); a dumb HTTP server (a bare
# repository on a plain web server) cannot, so a full fetch of the tag
# follows when the shallow one fails.
git_fetch_tag() {
  local tag=$1 url=${SBOX_REPO_URL}
  local -a git=(git --git-dir="${SBOX_GIT_CACHE}")
  GIT_TAG=${tag}
  if [[ ! -d "${SBOX_RELEASE_CACHE}" ]]; then
    [[ -d "$(dirname "${SBOX_RELEASE_CACHE}")" ]] || CACHE_CREATED=1
    install -d -m 0700 "$(dirname "${SBOX_RELEASE_CACHE}")" "${SBOX_RELEASE_CACHE}"
  fi
  if [[ ! -f "${SBOX_GIT_CACHE}/HEAD" ]]; then
    git init --quiet --bare "${SBOX_GIT_CACHE}" >/dev/null || die "could not create the git copy in ${SBOX_GIT_CACHE}."
    chmod 0700 "${SBOX_GIT_CACHE}"
  fi
  GIT_LOG=$(mktemp "${TMPDIR:-/tmp}/sbox-pack-git.XXXXXX")
  log "Fetching ${tag} with git from ${url}."
  # The terminal prompt would hang a non-interactive install on a private
  # repository; a URL that needs a login fails with git's message instead.
  if GIT_TERMINAL_PROMPT=0 "${git[@]}" fetch --quiet --depth 1 --no-tags "${url}" "+refs/tags/${tag}:refs/tags/${tag}" 2>"${GIT_LOG}" ||
    GIT_TERMINAL_PROMPT=0 "${git[@]}" fetch --quiet --no-tags "${url}" "+refs/tags/${tag}:refs/tags/${tag}" 2>>"${GIT_LOG}"; then
    rm -f -- "${GIT_LOG}"
    GIT_LOG=""
    return 0
  fi
  git_fail "git could not fetch the release tag ${tag}."
}

# Export tag $1 from the bare copy and check it (the list above). $2 is the
# SHA256SUMS hash it must have. Prints the export's directory.
export_checked_tree() {
  local tag=$1 sums_pin=$2 dir tmp tree pin_ref pin_sums actual
  local -a git=(git --git-dir="${SBOX_GIT_CACHE}")
  GIT_TAG=${tag}
  dir="${SBOX_RELEASE_CACHE}/${tag}"
  "${git[@]}" rev-parse --quiet --verify "refs/tags/${tag}^{commit}" >/dev/null ||
    git_fail "the fetched tag ${tag} is not in the local copy."
  if "${git[@]}" ls-tree -r "refs/tags/${tag}" | awk '$1 == "120000" || $1 == "160000" { found = 1 } END { exit !found }'; then
    git_fail "${tag} contains a symbolic link or a submodule; sbox-pack releases have neither." check
  fi
  rm -rf -- "${dir}"
  tmp=$(mktemp -d "${SBOX_RELEASE_CACHE}/.new.XXXXXX")
  tree="${tmp}/tree"
  mkdir "${tree}"
  "${git[@]}" archive "refs/tags/${tag}" | tar -x -C "${tree}" --no-same-owner --no-same-permissions ||
    { rm -rf -- "${tmp}"; git_fail "git archive of ${tag} failed."; }
  # Every failure below removes the export before it stops.
  local bad=""
  if [[ ! -f "${tree}/SHA256SUMS" || ! -f "${tree}/install.sh" ]]; then
    bad="${tag} has no SHA256SUMS or no install.sh at its top; it is not an sbox-pack release."
  else
    actual=$(sha256sum "${tree}/SHA256SUMS" | awk '{ print $1 }')
    pin_ref=$(sed -n 's/^SBOX_REF_PINNED="\(.*\)"$/\1/p' "${tree}/install.sh")
    pin_sums=$(sed -n 's/^SBOX_SUMS_PINNED="\(.*\)"$/\1/p' "${tree}/install.sh")
    if [[ "${actual,,}" != "${sums_pin,,}" ]]; then
      bad="SHA256SUMS of ${tag} does not match the pin in install.sh (expected ${sums_pin,,}, got ${actual})."
    elif [[ "${pin_ref}" != "${tag}" || "${pin_sums,,}" != "${sums_pin,,}" ]]; then
      bad="the install.sh inside ${tag} carries other pins (${pin_ref:-none}) than this one."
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
    git_fail "${bad}" check
  fi
  touch "${tree}/.complete"
  mv -- "${tree}" "${dir}"
  rm -rf -- "${tmp}"
  printf '%s\n' "${dir}"
}

# The release's core into a staging directory, each file checked again on
# its way from the export.
fetch_core() {
  local ref=$1 rel tree
  command -v sha256sum >/dev/null 2>&1 || die "sha256sum is required to check a release. Nothing was changed."
  git_fetch_tag "${ref}"
  tree=$(export_checked_tree "${ref}" "${SBOX_SUMS_PINNED}") || exit 1
  log "Checked every file of ${ref} against its SHA256SUMS."
  make_staging
  install -m 0644 -- "${tree}/SHA256SUMS" "${CLEAN_DIR}/SHA256SUMS"
  for rel in "${CORE_FILES[@]}"; do
    [[ -f "${tree}/${rel}" ]] || die "${ref} has no ${rel}. Nothing was installed."
    verify_core_file "${rel}" "${tree}/${rel}" "${CLEAN_DIR}/SHA256SUMS"
    install -D -m "$(core_mode "${rel}")" -- "${tree}/${rel}" "${CLEAN_DIR}/${rel}"
  done
  # Stage 2 writes it to sbox.conf (SBOX_GIT_URL); later updates use it.
  export SBOX_GIT_URL="${SBOX_REPO_URL}"
}

fetch_release() {
  local ref=$1
  fetch_core "${ref}"
  if [[ "${DRY}" == 1 ]]; then
    log "Checksums match ${ref}. Running stage 2 from the staging copy; it is removed afterwards."
    bash "${CLEAN_DIR}/scripts/install-stage2.sh"
    exit 0
  fi
  commit_staging "${CLEAN_DIR}"
  CACHE_CREATED=0
  log "Fetched ${ref} into /opt/sbox-pack."
  exec bash /opt/sbox-pack/scripts/install-stage2.sh
}

# --- install.sh from main: hand over to a release ---
#
# main carries no pin, so this copy cannot check a download by itself.
# Instead it picks a release tag (git ls-remote), fetches that tag with git
# and runs the tag's install.sh with the same arguments. The tag's copy
# carries the two pins and checks every file against the tag's SHA256SUMS.
# So only these few lines ever run from main; a half-finished change
# elsewhere on main still never reaches a server, and a plain link to
# main's install.sh keeps working for every release.

# The newest release from a list of tag names on stdin: the newest final
# vX.Y.Z; only while none exists, the newest pre-release (vX.Y.Z-rc.N).
# Anything that is not a release tag is ignored. Testers pick a
# pre-release on purpose with SBOX_REF.
newest_tag() {
  local t stable="" pre=""
  while IFS= read -r t; do
    ref_valid "${t}" || continue
    if [[ "${t}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      stable+="${t}"$'\n'
    else
      pre+="${t}"$'\n'
    fi
  done
  if [[ -n "${stable}" ]]; then
    printf '%s' "${stable}" | sort -V | tail -n 1
  elif [[ -n "${pre}" ]]; then
    printf '%s' "${pre}" | sort -V | tail -n 1
  else
    return 1
  fi
}

# Tag names from `git ls-remote --tags --refs` output on stdin.
tag_names() {
  sed -n 's#^[0-9a-f]*[[:space:]]*refs/tags/##p'
}

follow_newest() {
  local tag refs dir status=0
  if [[ -z "${SBOX_REF:-}" && -n "${ANSWERS}" ]]; then
    parse_answers_inline "${ANSWERS}"
  fi
  if [[ -n "${SBOX_REF:-}" ]]; then
    ref_valid "${SBOX_REF}" || die "SBOX_REF=${SBOX_REF} is not a release tag (vX.Y.Z). Branches are never installed. Nothing was changed."
  fi
  # The same refusals as the tag's copy, before apt-get installs git.
  preflight_os
  preflight_arch
  preflight_clean
  preflight_network
  ensure_git
  use_scratch_cache
  if [[ -n "${SBOX_REF:-}" ]]; then
    tag=${SBOX_REF}
  else
    log "Looking up the newest sbox-pack release (${SBOX_REPO_URL})."
    GIT_LOG=$(mktemp "${TMPDIR:-/tmp}/sbox-pack-git.XXXXXX")
    GIT_TAG="(the newest release)"
    refs=$(GIT_TERMINAL_PROMPT=0 git ls-remote --tags --refs "${SBOX_REPO_URL}" 2>"${GIT_LOG}") ||
      git_fail "git could not list the release tags."
    rm -f -- "${GIT_LOG}"
    GIT_LOG=""
    tag=$(tag_names <<<"${refs}" | newest_tag) || die "${SBOX_REPO_URL} has no release tag (vX.Y.Z) yet. Nothing was changed."
  fi
  git_fetch_tag "${tag}"
  dir=$(mktemp -d "${TMPDIR:-/tmp}/sbox-pack-install.XXXXXX")
  CLEAN_DIR=${dir}
  git --git-dir="${SBOX_GIT_CACHE}" show "refs/tags/${tag}:install.sh" >"${dir}/install.sh" 2>/dev/null ||
    die "${tag} has no install.sh at its top; it is not an sbox-pack release. Nothing was changed."
  # Not a security check (the tag's copy does those), just a clear error
  # instead of a confusing one if the file is not a release's install.sh.
  grep -qxF "SBOX_REF_PINNED=\"${tag}\"" "${dir}/install.sh" ||
    die "the install.sh of ${tag} is not pinned to ${tag}. Nothing was changed."
  chmod 0755 "${dir}" "${dir}/install.sh"
  log "Running the install.sh of release ${tag}. It checks every file of that release."
  # Not exec: this shell stays to remove its scratch files afterwards. The
  # tag's copy fetches from the same URL and reuses the local git copy.
  SBOX_REF=${tag} SBOX_REPO_URL=${SBOX_REPO_URL} bash "${dir}/install.sh" "$@" || status=$?
  exit "${status}"
}

# --- the two ways in ---

run_local() {
  preflight_os
  preflight_arch
  preflight_clean
  preflight_network
  if install_finished; then
    if [[ "${DRY}" == 1 ]]; then
      log "Would refresh /opt/sbox-pack from this checkout and relink /usr/local/sbin/sbox."
      log "The master user would be left as it is. Nothing was changed."
      exit 0
    fi
    log "sbox-pack is already installed. Refreshing /opt/sbox-pack from this checkout."
    log "The master user stays as it is. SSH is not changed. App installers are not run; use sbox install."
    publish_tree "${SCRIPT_DIR}"
    link_manager
    log "Scripts refreshed (VERSION=local). Use sbox to manage apps."
    if install_pending; then
      log "An earlier install did not finish. Resume it with: sudo sbox resume"
    fi
    exit 0
  fi
  if [[ "${DRY}" == 1 ]]; then
    # A checkout keeps the program in src/ (publish_tree).
    if [[ -d "${SCRIPT_DIR}/src/scripts" ]]; then
      bash "${SCRIPT_DIR}/src/scripts/install-stage2.sh"
    else
      bash "${SCRIPT_DIR}/scripts/install-stage2.sh"
    fi
    exit 0
  fi
  publish_tree "${SCRIPT_DIR}"
  exec bash /opt/sbox-pack/scripts/install-stage2.sh
}

run_tag() {
  ref_valid "${SBOX_REF_PINNED}" || die "pinned ref is not a release tag: ${SBOX_REF_PINNED}"
  [[ "${SBOX_SUMS_PINNED}" =~ ^[0-9a-fA-F]{64}$ ]] || die "pinned SHA256SUMS digest is not 64 hex characters."
  if [[ -n "${ANSWERS}" ]]; then
    parse_answers_inline "${ANSWERS}"
  fi
  if [[ -n "${SBOX_REF:-}" && "${SBOX_REF}" != "${SBOX_REF_PINNED}" ]]; then
    die "SBOX_REF=${SBOX_REF} does not match the pinned tag ${SBOX_REF_PINNED}. A baked pin cannot be overridden."
  fi
  preflight_os
  preflight_arch
  preflight_clean
  preflight_network
  ensure_git
  use_scratch_cache
  if install_finished; then
    update_existing
  fi
  fetch_release "${SBOX_REF_PINNED}"
}

# A server that already runs an older sbox-pack: update it to this release
# instead of refusing. Same steps as `sudo sbox update` (the installed sbox
# may be too old to have them): this release's checked core is fetched, and
# its library stages the rest, swaps the tree (the old one stays for
# `sbox rollback`) and hands over for migrations, packages and containers.
# Asks first in a terminal; elsewhere SBOX_UPDATE=yes confirms.
update_existing() {
  local installed status=0 reply=""
  installed=$(head -n 1 /opt/sbox-pack/VERSION 2>/dev/null | tr -d '[:space:]')
  # An install that did not finish comes first: finish it before anything
  # else is changed (an update would run on top of half the apps).
  if install_pending; then
    if [[ "${DRY}" == 1 ]]; then
      log "An earlier sbox-pack ${installed} install did not finish. This would resume it (sudo sbox resume). Nothing was changed."
      exit 0
    fi
    if [[ -t 0 ]]; then
      read -r -p "An earlier sbox-pack ${installed} install did not finish. Resume it now? [Y/n] " reply || true
      if [[ -z "${reply}" || "${reply}" == [yY]* ]]; then
        run_resume
      fi
      die "Nothing was changed. Resume later with: sudo sbox resume"
    fi
    die "An earlier sbox-pack ${installed} install did not finish. Resume it with: sudo sbox resume (or install.sh --resume). Nothing was changed."
  fi
  case "${installed}" in
    "${SBOX_REF_PINNED}") die "sbox-pack ${installed} is already installed. Nothing was changed. Later releases: sudo sbox update" ;;
    local) die "sbox-pack was installed from a checkout. Refresh it from there: sudo ./install.sh --local" ;;
  esac
  ref_valid "${installed}" || die "sbox-pack is already installed (version '${installed}'). Use sbox to manage it. Nothing was changed."
  if [[ "$(printf '%s\n%s\n' "${installed}" "${SBOX_REF_PINNED}" | newest_tag)" != "${SBOX_REF_PINNED}" ]]; then
    die "${SBOX_REF_PINNED} is not newer than the installed ${installed}. Nothing was changed."
  fi
  if [[ "${DRY}" != 1 && "${SBOX_UPDATE:-}" != yes ]]; then
    if [[ ! -t 0 ]]; then
      die "sbox-pack ${installed} is installed. To update it to ${SBOX_REF_PINNED}, run this in a terminal and confirm (or set SBOX_UPDATE=yes). Nothing was changed."
    fi
    read -r -p "sbox-pack ${installed} is installed. Update it to ${SBOX_REF_PINNED} now (sbox-pack, then Debian packages and containers; sudo sbox rollback goes back)? [y/N] " reply || true
    [[ "${reply}" == [yY]* ]] || die "Nothing was changed."
  fi
  fetch_core "${SBOX_REF_PINNED}"
  # The library from the checked staging copy, run against the installed
  # tree. Its sbox_release_tree finds the export fetch_core just made.
  SBOX_ROOT=/opt/sbox-pack bash -c '
    set -Eeuo pipefail
    source "$1"
    installed=$(sbox_installed_tag)
    sbox_tag_newer "$2" "${installed}" || die "$2 is not newer than the installed ${installed}. Nothing was changed."
    master_user >/dev/null
    sbox_update_run "${installed}" "$2"
  ' sbox-update "${CLEAN_DIR}/scripts/lib/common.sh" "${SBOX_REF_PINNED}" || status=$?
  exit "${status}"
}

reexec_root() {
  if [[ -z "${SCRIPT_FILE}" ]]; then
    die "install.sh needs root. It was not started from a file, so it cannot re-run itself with sudo. Run it from a root shell (su -), or download install.sh first and run: sudo bash install.sh"
  fi
  command -v sudo >/dev/null 2>&1 || die "install.sh needs root, and sudo is not installed. Log in as root (su -) and run it again."
  # Answer keys and the password-file path cross sudo; the password does not.
  local keep="SBOX_NONINTERACTIVE,SBOX_DRY_RUN,SBOX_MASTER_PASSWORD_FILE,SBOX_REPO_URL,SBOX_UPDATE,SBOX_START_TS,SBOX_WAIT_FACTOR,${ANSWERS_KEYS// /,}"
  exec sudo --preserve-env="${keep}" bash "${SCRIPT_FILE}" "$@"
}

parse_args() {
  HELP=0
  LOCAL=0
  DRY=0
  RESUME=0
  ANSWERS=""
  IMPORT_FLAG=""
  PASSWORD_STDIN=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -h | --help)
        HELP=1
        shift
        ;;
      --local)
        LOCAL=1
        shift
        ;;
      --dry-run)
        DRY=1
        shift
        ;;
      --resume)
        RESUME=1
        shift
        ;;
      --password-stdin)
        PASSWORD_STDIN=1
        shift
        ;;
      --password | --password=*)
        usage_error "do not pass the password on the command line. Use the dialog, --password-stdin, or SBOX_MASTER_PASSWORD_FILE."
        ;;
      --answers)
        [[ $# -ge 2 ]] || usage_error "--answers needs a file"
        ANSWERS=$2
        shift 2
        ;;
      --answers=*)
        ANSWERS=${1#--answers=}
        [[ -n "${ANSWERS}" ]] || usage_error "--answers needs a file"
        shift
        ;;
      --import)
        [[ $# -ge 2 ]] || usage_error "--import needs a directory"
        IMPORT_FLAG=$2
        shift 2
        ;;
      --import=*)
        IMPORT_FLAG=${1#--import=}
        [[ -n "${IMPORT_FLAG}" ]] || usage_error "--import needs a directory"
        shift
        ;;
      *)
        usage_error "unknown argument: $1"
        ;;
    esac
  done
}

main() {
  parse_args "$@"
  if [[ "${HELP}" == 1 ]]; then
    usage
    exit 0
  fi
  if [[ "${SBOX_DRY_RUN:-0}" == 1 ]]; then
    DRY=1
  fi
  if [[ "${LOCAL}" == 1 && -z "${SCRIPT_DIR}" ]]; then
    die "--local reads the checkout that contains install.sh. Copy the repository onto the VM and run: sudo ./install.sh --local"
  fi
  check_password_flags
  if [[ "$(id -u)" -ne 0 ]]; then
    reexec_root "$@"
  fi
  if [[ -n "${ANSWERS}" ]]; then
    [[ -f "${ANSWERS}" ]] || die "answers file not found: ${ANSWERS}"
    ANSWERS=$(readlink -f -- "${ANSWERS}")
  fi
  trap on_exit EXIT
  if [[ "${RESUME}" == 1 ]]; then
    # Exits when sbox is set up; returns when it is not (the install then
    # starts again below).
    run_resume
  fi
  if [[ "${LOCAL}" == 0 ]] && pin_is_placeholder; then
    follow_newest "$@"
  fi
  export_handoff
  if [[ "${LOCAL}" == 1 ]]; then
    run_local
  else
    run_tag
  fi
}

SCRIPT_FILE=""
SCRIPT_DIR=""
if [[ -n "${BASH_SOURCE[0]:-}" && -f "${BASH_SOURCE[0]}" ]]; then
  SCRIPT_FILE=$(readlink -f "${BASH_SOURCE[0]}")
  # A process substitution is a pipe under /dev/fd or /proc, not a file
  # that sudo could re-run.
  case "${SCRIPT_FILE}" in
    /dev/fd/* | /proc/*)
      SCRIPT_FILE=""
      ;;
    *)
      SCRIPT_DIR=$(cd "$(dirname "${SCRIPT_FILE}")" && pwd)
      ;;
  esac
fi

# Tests source this file to reach its functions; only a run calls main.
# Read from a pipe (curl | bash), BASH_SOURCE is empty.
if [[ -z "${BASH_SOURCE[0]:-}" || "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
