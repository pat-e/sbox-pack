#!/usr/bin/env bash
# install.sh — stage 1 of an sbox-pack install on a fresh Debian 13 image.
#
# What it does: checks the machine (Debian 13, amd64, root, no other panel),
# puts the sbox-pack core into /opt/sbox-pack and hands over to
# scripts/install-stage2.sh. Stage 2 runs bootstrap.sh (base tools, apt
# sources, unattended-upgrades), creates the master user and installs the
# selected apps.
#
# Why two stages: a release pins two values in this file, the tag and the
# SHA256 of that tag's SHA256SUMS. SHA256SUMS covers every other file of the
# release, but it cannot cover this one, because this file contains
# SHA256SUMS's own hash. So this file only does what has to happen before
# anything can be verified; everything after that lives in files the
# checksums cover. scripts/release.sh writes the two pins.
#
# How to run it:
#   from a root shell (for example after `su -`):
#     bash <(curl -fsSL https://raw.githubusercontent.com/pat-e/sbox-pack/main/install.sh)
#   as a sudo user, download it first. sudo closes every file descriptor
#   above 2, so `sudo bash <(curl ...)` finds no script to read:
#     curl -fsSLO https://raw.githubusercontent.com/pat-e/sbox-pack/main/install.sh
#     sudo bash install.sh
#   The copy on main has no pin. It looks up the newest release tag and runs
#   that tag's install.sh, which carries the pins and checks every file (see
#   follow_newest). Nothing else is ever taken from main. A tag's own URL
#   (.../sbox-pack/<tag>/install.sh) or SBOX_REF=<tag> installs that release.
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

# release.sh substitutes these two lines in the release commit only. main
# keeps the placeholders; while they remain, install.sh hands over to the
# newest release (follow_newest) or, with --local, runs this checkout.
SBOX_REF_PINNED="v0.1.32"
SBOX_SUMS_PINNED="6b192e943a65cdcf10b6d3e4340cec0ad8478cce35edf510096fcb94a3ebbcb6"
SBOX_REPO="pat-e/sbox-pack"
# Where releases come from. Only the update test points these at a local
# server (scripts/tests/test-update.sh).
SBOX_RAW_URL="${SBOX_RAW_URL:-https://raw.githubusercontent.com}"
SBOX_GITHUB_API="${SBOX_GITHUB_API:-https://api.github.com}"

# Downloaded from the pinned tag and checked against its SHA256SUMS before
# stage 2 runs. Apps' files are fetched later, and only for selected apps.
CORE_FILES=(
  scripts/lib/common.sh
  scripts/install-stage2.sh
  scripts/sbox
  scripts/apps.conf
  scripts/bootstrap.sh
  bootstrap/eza.sources
  bootstrap/microsoft-powershell.sources
  bootstrap/20auto-upgrades
  VERSION
)

# Keys an answers file may set. scripts/lib/common.sh carries the same list
# as SBOX_ANSWER_KEYS (this file runs before the library is on disk); a test
# keeps the two equal. Anything named like a password is rejected.
ANSWERS_KEYS="SBOX_REF SBOX_MASTER SBOX_APPS SBOX_IMPORT SBOX_HOSTNAME SBOX_SSH_PORT SBOX_SSH_CONFIRM SBOX_FW_CONFIRM SBOX_LE_HOSTNAME SBOX_LE_EMAIL SBOX_LE_STAGING SBOX_F2B_IGNORE SBOX_WG_ENDPOINT SBOX_WG_PORT SBOX_WG_SUBNET SBOX_WG_WAN SBOX_TZ SBOX_DOCKER_IPV6 SBOX_REBOOT"

usage() {
  cat <<'EOF'
Usage: install.sh [--local] [--dry-run] [--answers FILE] [--import DIR] [--password-stdin]

Set up a freshly installed Debian 13 server with sbox-pack.

  from a root shell (e.g. after su -):
    bash <(curl -fsSL https://raw.githubusercontent.com/pat-e/sbox-pack/main/install.sh)

  as a sudo user, download it first:
    curl -fsSLO https://raw.githubusercontent.com/pat-e/sbox-pack/main/install.sh
    sudo bash install.sh

The copy on main installs the newest release: the newest vX.Y.Z, or the
newest pre-release (vX.Y.Z-rc.N) while no final one exists. It downloads that
release's install.sh and runs it; that one checks every file against the
release's checksums. SBOX_REF=<tag> (environment or answers file) picks a
release instead. Branches are never installed.

`sudo bash <(curl ...)` does not work: sudo closes the pipe bash would read
the script from. A minimal Debian may need `apt install curl` (as root) first.

Test VM, from a checkout of this repository (no release tag yet):

  sudo ./install.sh --local --dry-run
  sudo ./install.sh --local

--local copies this checkout to /opt/sbox-pack, without .git, private/,
readme_bot.md and anything .gitignore lists. It does not download from
GitHub. A second run, once the master user exists, only refreshes those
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
# .git are always left out, even if .gitignore were missing. SHA256SUMS and
# VERSION belong to a release; a local copy writes VERSION=local itself.
skip_rel() {
  local rel=$1 base
  base=${rel##*/}
  case "${rel}" in
    .git | .git/* | */.git/* | private | private/* | */private/* | readme_bot.md | */readme_bot.md)
      return 0
      ;;
    SHA256SUMS | VERSION)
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
    [[ "${rel}" == VERSION ]] && continue
    [[ -f "${CLEAN_DIR}/${rel}" ]] || die "the checkout copy is missing ${rel}"
  done
  if [[ -e "${CLEAN_DIR}/readme_bot.md" || -e "${CLEAN_DIR}/private" ]]; then
    die "private files were copied into the staging tree. Nothing was installed."
  fi
  printf '%s\n' local >"${CLEAN_DIR}/VERSION"
  chmod 0644 "${CLEAN_DIR}/VERSION"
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

preflight_network() {
  local mirror
  if ! command -v curl >/dev/null 2>&1; then
    # Only --local gets here without curl. Bootstrap installs it with
    # apt-get, and apt-get update is the mirror check until then.
    [[ "${LOCAL}" == 1 ]] || die "curl is required to download a release. Nothing was changed."
    log "curl is not installed yet. Bootstrap installs it; apt-get update checks the mirror."
    return 0
  fi
  mirror=$(preflight_mirror)
  log "Checking the Debian mirror (${mirror})."
  if ! curl -fsSL --connect-timeout 15 --max-time 30 -o /dev/null "${mirror}/dists/trixie/Release"; then
    die "Cannot reach the Debian mirror at ${mirror}. Nothing was changed."
  fi
  [[ "${LOCAL}" == 0 ]] || return 0
  log "Checking GitHub (${SBOX_REPO})."
  if ! curl -fsSL --connect-timeout 15 --max-time 30 -o /dev/null "https://github.com/${SBOX_REPO}"; then
    die "Cannot reach GitHub. Nothing was changed."
  fi
}

# --- release download ---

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
  [[ "${actual}" == "${expected}" ]] || die "checksum mismatch for ${rel}"
}

download_to() {
  local url=$1 dest=$2
  # Only a missing folder: install -d would also reset an existing one's mode.
  [[ -d "$(dirname "${dest}")" ]] || install -d -m 0755 "$(dirname "${dest}")"
  if ! curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 15 --max-time 180 -o "${dest}.part" "${url}"; then
    rm -f "${dest}.part"
    die "download failed: ${url}"
  fi
  mv -f "${dest}.part" "${dest}"
}

# Download the release's core into a staging directory, each file checked.
fetch_core() {
  local ref=$1 rel url actual
  command -v sha256sum >/dev/null 2>&1 || die "sha256sum is required to check a release. Nothing was changed."
  make_staging
  log "Fetching SHA256SUMS for ${ref}."
  download_to "${SBOX_RAW_URL}/${SBOX_REPO}/${ref}/SHA256SUMS" "${CLEAN_DIR}/SHA256SUMS"
  actual=$(sha256sum "${CLEAN_DIR}/SHA256SUMS" | awk '{ print $1 }')
  if [[ "${actual,,}" != "${SBOX_SUMS_PINNED,,}" ]]; then
    die "SHA256SUMS does not match the pin in install.sh. Nothing was installed."
  fi
  chmod 0644 "${CLEAN_DIR}/SHA256SUMS"
  for rel in "${CORE_FILES[@]}"; do
    url="${SBOX_RAW_URL}/${SBOX_REPO}/${ref}/${rel}"
    log "Fetching ${rel}."
    download_to "${url}" "${CLEAN_DIR}/${rel}"
    verify_core_file "${rel}" "${CLEAN_DIR}/${rel}" "${CLEAN_DIR}/SHA256SUMS"
    chmod "$(core_mode "${rel}")" "${CLEAN_DIR}/${rel}"
  done
}

fetch_release() {
  fetch_core "$1"
  local ref=$1
  if [[ "${DRY}" == 1 ]]; then
    log "Checksums match ${ref}. Running stage 2 from the staging copy; it is removed afterwards."
    bash "${CLEAN_DIR}/scripts/install-stage2.sh"
    exit 0
  fi
  commit_staging "${CLEAN_DIR}"
  log "Fetched ${ref} into /opt/sbox-pack."
  exec bash /opt/sbox-pack/scripts/install-stage2.sh
}

# --- install.sh from main: hand over to a release ---
#
# main carries no pin, so this copy cannot check a download by itself.
# Instead it picks a release tag, downloads that tag's install.sh and runs it
# with the same arguments. The tag's copy carries the two pins and checks
# every other file against the tag's SHA256SUMS. So only these few lines ever
# run from main; a half-finished change elsewhere on main still never reaches
# a server, and a plain .../main/install.sh link keeps working for every
# release.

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

# Tag names from GitHub's tags API (JSON on stdin, pretty or on one line),
# one per line. A tag object has one "name" field; the commit inside it has
# none. No jq or python3 on a fresh minimal Debian, hence grep and sed.
tag_names() {
  grep -oE '"name":[[:space:]]*"[^"]*"' | sed -E 's/^"name":[[:space:]]*"(.*)"$/\1/'
}

follow_newest() {
  local tag json dir status=0
  if [[ -z "${SBOX_REF:-}" && -n "${ANSWERS}" ]]; then
    parse_answers_inline "${ANSWERS}"
  fi
  if [[ -n "${SBOX_REF:-}" ]]; then
    ref_valid "${SBOX_REF}" || die "SBOX_REF=${SBOX_REF} is not a release tag (vX.Y.Z). Branches are never installed. Nothing was changed."
  fi
  command -v curl >/dev/null 2>&1 || die "curl is required to download a release. As root: apt install curl. Nothing was changed."
  if [[ -n "${SBOX_REF:-}" ]]; then
    tag=${SBOX_REF}
  else
    log "Looking up the newest sbox-pack release."
    json=$(curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 15 --max-time 30 \
      -H 'Accept: application/vnd.github+json' \
      "${SBOX_GITHUB_API}/repos/${SBOX_REPO}/tags?per_page=100") ||
      die "could not ask GitHub for the release tags of ${SBOX_REPO}. Nothing was changed."
    tag=$(tag_names <<<"${json}" | newest_tag) || die "${SBOX_REPO} has no release tag yet. Nothing was changed."
  fi
  dir=$(mktemp -d "${TMPDIR:-/tmp}/sbox-pack-install.XXXXXX")
  CLEAN_DIR=${dir}
  trap on_exit EXIT
  download_to "${SBOX_RAW_URL}/${SBOX_REPO}/${tag}/install.sh" "${dir}/install.sh"
  # Not a security check (the tag's copy does those), just a clear error
  # instead of a confusing one if the file is not a release's install.sh.
  grep -qx "SBOX_REF_PINNED=\"${tag}\"" "${dir}/install.sh" ||
    die "the install.sh of ${tag} is not pinned to ${tag}. Nothing was changed."
  chmod 0755 "${dir}" "${dir}/install.sh"
  log "Running the install.sh of release ${tag}. It checks every file it downloads against that release."
  # Not exec: this shell stays to remove the download afterwards. The tag's
  # copy is a real file, so it can re-run itself with sudo if needed.
  SBOX_REF=${tag} bash "${dir}/install.sh" "$@" || status=$?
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
  case "${installed}" in
    "${SBOX_REF_PINNED}") die "sbox-pack ${installed} is already installed. Nothing was changed. Later releases: sudo sbox update" ;;
    local) die "sbox-pack was installed from a checkout. Refresh it from there: sudo ./install.sh --local" ;;
  esac
  ref_valid "${installed}" || die "sbox-pack is already installed (version '${installed}'). Use sbox to manage it. Nothing was changed."
  if [[ "${DRY}" != 1 && "${SBOX_UPDATE:-}" != yes ]]; then
    if [[ ! -t 0 ]]; then
      die "sbox-pack ${installed} is installed. To update it to ${SBOX_REF_PINNED}, run this in a terminal and confirm (or set SBOX_UPDATE=yes). Nothing was changed."
    fi
    read -r -p "sbox-pack ${installed} is installed. Update it to ${SBOX_REF_PINNED} now (sbox-pack, then Debian packages and containers; sudo sbox rollback goes back)? [y/N] " reply || true
    [[ "${reply}" == [yY]* ]] || die "Nothing was changed."
  fi
  fetch_core "${SBOX_REF_PINNED}"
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
    die "install.sh needs root. It was not started from a file, so it cannot re-run itself with sudo. Run it from a root shell (su -), or download it first: curl -fsSLO https://raw.githubusercontent.com/${SBOX_REPO}/main/install.sh && sudo bash install.sh"
  fi
  command -v sudo >/dev/null 2>&1 || die "install.sh needs root, and sudo is not installed. Log in as root (su -) and run it again."
  # Answer keys and the password-file path cross sudo; the password does not.
  local keep="SBOX_NONINTERACTIVE,SBOX_DRY_RUN,SBOX_MASTER_PASSWORD_FILE,${ANSWERS_KEYS// /,}"
  exec sudo --preserve-env="${keep}" bash "${SCRIPT_FILE}" "$@"
}

parse_args() {
  HELP=0
  LOCAL=0
  DRY=0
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
  if [[ "${LOCAL}" == 0 ]] && pin_is_placeholder; then
    follow_newest "$@"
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
