#!/usr/bin/env bash
# install.sh — entry point for a fresh Debian 13 image.
#
# A provider image already runs SSH. This script does not change sshd.
# It checks the machine, copies or downloads the core tree to /opt/sbox-pack,
# runs scripts/bootstrap.sh (apt-fast first), creates the master user, and
# links /usr/local/sbin/sbox. App installers run only when their scripts are
# in the tree. Missing ones are skipped and not marked installed.
#
# Two ways in:
#   sudo ./install.sh --local          checkout on a test VM; no GitHub fetch
#   sudo bash <(curl -fsSL .../<tag>/install.sh)
#                                      release tag only; scripts/release.sh
#                                      replaces the two pins below
#
# A second --local on a finished install refreshes /opt/sbox-pack and stops.
# The master user is not created again. Later apps are `sudo sbox install`.
#
# Exit codes: 0 ok, 1 error, 2 usage.

set -Eeuo pipefail

# release.sh substitutes these two lines. A baked pin is not overridable.
# While either placeholder remains, only --local from a checkout will run.
SBOX_REF_PINNED="__SBOX_REF__"
SBOX_SUMS_PINNED="__SBOX_SHA256SUMS__"
SBOX_REPO="pat-e/sbox-pack"

CORE_FILES=(
  install.sh
  scripts/lib/common.sh
  scripts/sbox
  scripts/apps.conf
  scripts/bootstrap.sh
  bootstrap/apt-fast.sources
  bootstrap/eza.sources
  bootstrap/microsoft-powershell.sources
  bootstrap/20auto-upgrades
  SHA256SUMS
  VERSION
)

# Answers keys. Same allowlist as sbox_load_answers. Passwords are rejected.
ANSWERS_KEYS="SBOX_REF SBOX_MASTER SBOX_APPS SBOX_IMPORT SBOX_HOSTNAME SBOX_LE_HOSTNAME SBOX_LE_EMAIL SBOX_LE_STAGING SBOX_F2B_IGNORE SBOX_WG_ENDPOINT SBOX_WG_PORT SBOX_WG_SUBNET SBOX_WG_WAN"

usage() {
  cat <<'EOF'
Usage: install.sh [--local] [--dry-run] [--answers FILE] [--import DIR] [--password-stdin]

Prepare a provider's fresh Debian 13 image. The image already has SSH.
This script does not change sshd.

Test VM, from a checkout of this repository (no release tag yet):

  sudo ./install.sh --help
  sudo ./install.sh --local --dry-run
  sudo ./install.sh --local

--local copies this checkout to /opt/sbox-pack, except .git, private/ and
readme_bot.md. It does not download from GitHub. A second run, once the
master user exists, only refreshes those scripts. Install later apps with
sudo sbox install.

A published release is installed from its tag, never from a branch:

  sudo bash <(curl -fsSL https://raw.githubusercontent.com/pat-e/sbox-pack/<tag>/install.sh)

--dry-run prints what would change. It does not install packages, copy the
tree, or read a password.

--answers FILE turns on non-interactive mode. Lines are KEY=VALUE and are
not executed as shell. The file must not contain a password. SBOX_APPS is a
comma- or space-separated list of apps. An empty SBOX_APPS installs no
optional app. Leaving SBOX_APPS unset is an error in non-interactive mode.

The master password is typed twice, read with --password-stdin, or read from
SBOX_MASTER_PASSWORD_FILE (mode 0600, exactly one line). It is not an
environment variable and not a command argument. Minimum length is 8.

--import DIR is remembered for later app installers, which copy DIR/<app>/.

Apps whose scripts/install/<app>.sh is not in the tree yet are skipped.
No install marker is written for them. The master user is still created.

Exit codes: 0 ok, 1 error, 2 usage.
EOF
}

log() {
  printf '%s\n' "$*" >&2
}

warn() {
  printf 'sbox-pack: warning: %s\n' "$*" >&2
}

die() {
  printf 'sbox-pack: %s\n' "$*" >&2
  exit 1
}

usage_error() {
  printf 'sbox-pack: %s\n' "$*" >&2
  exit 2
}

# Staging directory removed on failure. Cleared once it has been moved into
# place, so the exit trap cannot delete /opt/sbox-pack.
CLEAN_DIR=""

on_exit() {
  local status=$?
  if [[ -n "${CLEAN_DIR}" && -d "${CLEAN_DIR}" ]]; then
    rm -rf "${CLEAN_DIR}"
  fi
  # SBOX_PW_FILE is the copy under /run. The caller's password file is not this path.
  if declare -F sbox_shred_password_file >/dev/null 2>&1; then
    sbox_shred_password_file "${SBOX_PW_FILE:-}" || true
  fi
  exit "${status}"
}

pin_is_placeholder() {
  [[ "${SBOX_REF_PINNED}" == "__SBOX_REF__" || "${SBOX_SUMS_PINNED}" == "__SBOX_SHA256SUMS__" ]]
}

ref_valid() {
  [[ "$1" =~ ^v[0-9]+\.[0-9]+\.[0-9]+([.+-][A-Za-z0-9.]+)?$ ]]
}

# Keep in step with sbox_load_answers. Used only before the core tree exists.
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
    val=${BASH_REMATCH[2]}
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

load_answers_if_any() {
  [[ -n "${ANSWERS}" ]] || return 0
  export SBOX_NONINTERACTIVE=1
  if declare -F sbox_load_answers >/dev/null 2>&1; then
    sbox_load_answers "${ANSWERS}"
  else
    parse_answers_inline "${ANSWERS}"
  fi
}

finalize_import() {
  if [[ -n "${IMPORT_FLAG}" ]]; then
    SBOX_IMPORT=${IMPORT_FLAG}
  fi
  [[ -n "${SBOX_IMPORT:-}" ]] || return 0
  [[ -d "${SBOX_IMPORT}" ]] || die "--import directory does not exist: ${SBOX_IMPORT}"
  SBOX_IMPORT=$(readlink -f "${SBOX_IMPORT}")
  export SBOX_IMPORT
  log "Import directory ${SBOX_IMPORT} is recorded. An app installer copies ${SBOX_IMPORT}/<app>/ when that app is installed."
}

reject_password_channel_clash() {
  if [[ -n "${SBOX_MASTER_PASSWORD:-}" ]]; then
    unset SBOX_MASTER_PASSWORD
    die "SBOX_MASTER_PASSWORD must not be set. Use SBOX_MASTER_PASSWORD_FILE (mode 0600) or --password-stdin."
  fi
  # PASSWORD_STDIN is the flag from this process. The environment variable is
  # set later, and is what a re-exec sees after --password-stdin is parsed again.
  if [[ -n "${SBOX_MASTER_PASSWORD_FILE:-}" ]]; then
    if [[ "${PASSWORD_STDIN}" == 1 || "${SBOX_PASSWORD_STDIN:-0}" == 1 ]]; then
      die "use either --password-stdin or SBOX_MASTER_PASSWORD_FILE, not both."
    fi
  fi
}

export_mode_flags() {
  [[ "${LOCAL}" == 1 ]] && export SBOX_LOCAL=1
  [[ "${DRY}" == 1 ]] && export SBOX_DRY_RUN=1
  [[ -n "${ANSWERS}" ]] && export SBOX_NONINTERACTIVE=1
  [[ "${PASSWORD_STDIN}" == 1 ]] && export SBOX_PASSWORD_STDIN=1
}

install_finished() {
  [[ -e /usr/local/sbin/sbox ]] || return 1
  [[ -f /etc/sbox-pack/sbox.conf ]] || return 1
  grep -Eq '^SBOX_MASTER=[a-z][a-z0-9_-]{0,31}$' /etc/sbox-pack/sbox.conf
}

skip_rel() {
  local rel=$1 base
  base=${rel##*/}
  case "${base}" in
    readme_bot.md | *~ | *.bak) return 0 ;;
  esac
  [[ "${base}" == *.bak-* ]] && return 0
  case "${rel}" in
    .git | .git/* | private | private/* | */.git | */.git/* | */private | */private/*)
      return 0
      ;;
  esac
  return 1
}

# Copy the checkout into a staging directory, then swap it into /opt/sbox-pack.
# VERSION=local is written only in the destination. Symlinks are not followed.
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

publish_tree() {
  local src=$1
  [[ -d "${src}/scripts/lib" ]] || die "not an sbox-pack checkout: ${src}"
  [[ "${src}" != /opt/sbox-pack ]] || die "refusing to copy /opt/sbox-pack onto itself. Run install.sh from a checkout."
  install -d -m 0755 /opt
  CLEAN_DIR=$(mktemp -d /opt/sbox-pack.staging.XXXXXX)
  local path rel mode
  while IFS= read -r -d '' path; do
    rel=${path#./}
    if skip_rel "${rel}"; then
      continue
    fi
    mode=$(stat -c '%a' "${src}/${rel}")
    install -D -m "${mode}" -o root -g root -- "${src}/${rel}" "${CLEAN_DIR}/${rel}"
  done < <(cd "${src}" && find -P . -type f -print0)
  [[ -f "${CLEAN_DIR}/install.sh" ]] || die "the checkout copy is missing install.sh"
  [[ -f "${CLEAN_DIR}/scripts/lib/common.sh" ]] || die "the checkout copy is missing scripts/lib/common.sh"
  [[ -f "${CLEAN_DIR}/scripts/sbox" ]] || die "the checkout copy is missing scripts/sbox"
  [[ -f "${CLEAN_DIR}/scripts/apps.conf" ]] || die "the checkout copy is missing scripts/apps.conf"
  [[ -f "${CLEAN_DIR}/scripts/bootstrap.sh" ]] || die "the checkout copy is missing scripts/bootstrap.sh"
  if [[ -e "${CLEAN_DIR}/readme_bot.md" || -e "${CLEAN_DIR}/private" ]]; then
    die "private files were copied into the staging tree. Nothing was installed."
  fi
  # The kernel executes the sbox symlink, so these three must be executable
  # even when the checkout itself was not marked executable.
  printf '%s\n' local >"${CLEAN_DIR}/VERSION"
  chmod 0644 "${CLEAN_DIR}/VERSION"
  chmod 0755 "${CLEAN_DIR}/install.sh" "${CLEAN_DIR}/scripts/sbox" "${CLEAN_DIR}/scripts/bootstrap.sh"
  commit_staging "${CLEAN_DIR}"
  log "Copied the checkout to /opt/sbox-pack (VERSION=local)."
}

# --- tag-mode preflight. Same rules as the functions in common.sh. ---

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

preflight_mirror() {
  local f line uri
  shopt -s nullglob
  local -a files=(/etc/apt/sources.list.d/*.sources /etc/apt/sources.list)
  shopt -u nullglob
  for f in "${files[@]+"${files[@]}"}"; do
    [[ -f "${f}" ]] || continue
    while IFS= read -r line || [[ -n "${line}" ]]; do
      if [[ "${line}" =~ ^[[:space:]]*URIs:[[:space:]]*(https?://[^[:space:]]+) ]]; then
        uri=${BASH_REMATCH[1]}
        if [[ "${uri}" == *debian* ]]; then
          printf '%s\n' "${uri%/}"
          return 0
        fi
      fi
      if [[ "${line}" =~ ^deb(-src)?[[:space:]]+ ]] && [[ "${line}" =~ (https?://[^[:space:]]+) ]]; then
        uri=${BASH_REMATCH[1]}
        if [[ "${uri}" == *debian* ]]; then
          printf '%s\n' "${uri%/}"
          return 0
        fi
      fi
    done <"${f}"
  done
  printf '%s\n' "https://deb.debian.org/debian"
}

preflight_network() {
  command -v curl >/dev/null 2>&1 || die "curl is required to download a release. Nothing was changed."
  local mirror
  mirror=$(preflight_mirror)
  log "Checking the Debian mirror (${mirror})."
  if ! curl -fsSL --connect-timeout 15 --max-time 30 -o /dev/null "${mirror}/dists/trixie/Release"; then
    die "Cannot reach the Debian mirror at ${mirror}. Nothing was changed."
  fi
  log "Checking GitHub (${SBOX_REPO})."
  if ! curl -fsSL --connect-timeout 15 --max-time 30 -o /dev/null "https://github.com/${SBOX_REPO}"; then
    die "Cannot reach GitHub. Nothing was changed."
  fi
}

core_mode() {
  case "$1" in
    install.sh | scripts/sbox | scripts/bootstrap.sh)
      printf '%s\n' 0755
      ;;
    *)
      printf '%s\n' 0644
      ;;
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
  install -d -m 0755 "$(dirname "${dest}")"
  if ! curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 15 --max-time 180 -o "${dest}.part" "${url}"; then
    rm -f "${dest}.part"
    die "download failed: ${url}"
  fi
  mv -f "${dest}.part" "${dest}"
}

fetch_release() {
  local ref=$1
  shift
  local rel url mode actual
  command -v sha256sum >/dev/null 2>&1 || die "sha256sum is required to check a release. Nothing was changed."
  install -d -m 0755 /opt
  CLEAN_DIR=$(mktemp -d /opt/sbox-pack.staging.XXXXXX)
  log "Fetching SHA256SUMS for ${ref}."
  download_to "https://raw.githubusercontent.com/${SBOX_REPO}/${ref}/SHA256SUMS" "${CLEAN_DIR}/SHA256SUMS"
  actual=$(sha256sum "${CLEAN_DIR}/SHA256SUMS" | awk '{ print $1 }')
  actual=${actual,,}
  if [[ "${actual}" != "${SBOX_SUMS_PINNED,,}" ]]; then
    die "SHA256SUMS does not match the pin in install.sh. Nothing was installed."
  fi
  for rel in "${CORE_FILES[@]}"; do
    [[ "${rel}" == SHA256SUMS ]] && continue
    url="https://raw.githubusercontent.com/${SBOX_REPO}/${ref}/${rel}"
    log "Fetching ${rel}."
    download_to "${url}" "${CLEAN_DIR}/${rel}"
    verify_core_file "${rel}" "${CLEAN_DIR}/${rel}" "${CLEAN_DIR}/SHA256SUMS"
    mode=$(core_mode "${rel}")
    chmod "${mode}" "${CLEAN_DIR}/${rel}"
  done
  if [[ "${DRY}" == 1 ]]; then
    rm -rf "${CLEAN_DIR}"
    CLEAN_DIR=""
    log "Checksums match ${ref}. --dry-run did not install the tree or any packages."
    exit 0
  fi
  commit_staging "${CLEAN_DIR}"
  log "Fetched ${ref} into /opt/sbox-pack."
  exec bash /opt/sbox-pack/install.sh --stage2 "$@"
}

# --- stage 2, after the tree is on disk (or, for --local --dry-run, the checkout) ---

source_tree() {
  export SBOX_ROOT="${SCRIPT_DIR}"
  # shellcheck source=scripts/lib/common.sh
  source "${SBOX_ROOT}/scripts/lib/common.sh"
}

default_tui_ids() {
  sbox_apps_load
  local id
  for id in "${SBOX_APP_ORDER[@]}"; do
    [[ "$(sbox_app_field "${id}" tui)" == yes ]] || continue
    [[ "$(sbox_app_field "${id}" default)" == on ]] || continue
    printf '%s\n' "${id}"
  done
}

choose_apps() {
  local -a chosen=()
  if sbox_noninteractive; then
    [[ -v SBOX_APPS ]] || die "non-interactive mode needs SBOX_APPS. Set it empty for no optional apps, or to a comma- or space-separated list."
    sbox_capture_lines chosen sbox_split_apps "${SBOX_APPS}"
  elif sbox_dry_run; then
    log "Would open the checklist. Jellyfin stays off unless it is ticked."
    sbox_capture_lines chosen default_tui_ids
  else
    sbox_capture_lines chosen ask_checklist first
  fi
  if ((${#chosen[@]} > 0)); then
    printf '%s\n' "${chosen[@]}"
  fi
}

prompt_master_name() {
  local name=""
  while true; do
    ask name "Master user name. Lowercase, starting with a letter. The account joins group sudo, and sudo still asks for this password."
    if ! sbox_username_valid "${name}"; then
      warn "That name is not valid. Start with a lowercase letter, then lowercase letters, digits, _ or -, at most 32 characters."
      continue
    fi
    if sbox_username_reserved "${name}"; then
      warn "The name ${name} is reserved."
      continue
    fi
    if getent passwd "${name}" >/dev/null 2>&1; then
      warn "User ${name} already exists."
      continue
    fi
    if getent group "${name}" >/dev/null 2>&1; then
      warn "Group ${name} already exists. Remove that empty group if an earlier attempt stopped halfway."
      continue
    fi
    printf '%s\n' "${name}"
    return 0
  done
}

# pw is passed by name into ask_password (a nameref). It is never expanded,
# so shellcheck cannot see the use.
# shellcheck disable=SC2034
create_master() {
  local user=$1
  local pw=""
  ask_password pw
  sbox_hold_password pw
  sbox_create_master_user "${user}" pw
  pw=""
  unset pw
}

first_run() {
  local -a selected=() resolved=() skipped=()
  local app script user existing="" skipped_base=0
  sbox_capture_lines selected choose_apps
  sbox_capture_lines resolved sbox_apps_resolve "${selected[@]+"${selected[@]}"}"
  for app in "${resolved[@]+"${resolved[@]}"}"; do
    script="${SBOX_ROOT}/scripts/install/${app}.sh"
    if [[ ! -f "${script}" ]]; then
      skipped+=("${app}")
    fi
  done
  if sbox_dry_run; then
    log "Install order:"
    for app in "${resolved[@]+"${resolved[@]}"}"; do
      log "  ${app}"
    done
  fi
  if [[ -f "${SBOX_CONF}" ]]; then
    existing=$(sbox_conf_get SBOX_MASTER || true)
  fi
  if [[ -n "${existing}" ]]; then
    if [[ -n "${SBOX_MASTER:-}" && "${SBOX_MASTER}" != "${existing}" ]]; then
      die "This install already has master user ${existing}. Refusing to create ${SBOX_MASTER}."
    fi
    user=${existing}
    log "Master user ${user} is already configured. Not creating it again."
  elif sbox_dry_run; then
    if sbox_noninteractive; then
      [[ -n "${SBOX_MASTER:-}" ]] || die "non-interactive mode needs SBOX_MASTER."
      sbox_validate_new_username "${SBOX_MASTER}"
      user=${SBOX_MASTER}
      log "Would create master user ${user}. --dry-run does not read a password."
    else
      user="(asked at the prompt)"
      log "Would ask for the master user name and password (entered twice, at least ${SBOX_PASSWORD_MIN} characters). --dry-run does not read a password."
    fi
  elif sbox_noninteractive; then
    [[ -n "${SBOX_MASTER:-}" ]] || die "non-interactive mode needs SBOX_MASTER."
    user=${SBOX_MASTER}
    create_master "${user}"
  else
    user=$(prompt_master_name)
    create_master "${user}"
  fi
  # Link before app scripts so a later app failure still leaves `sbox` usable.
  # SBOX_SKIP_MISSING makes a missing dependency a skip, not a failed install.
  # The explicit `sbox install` command does not set it.
  sbox_link_manager
  export SBOX_SKIP_MISSING=1
  if ((${#selected[@]} > 0)); then
    sbox_install_apps "${selected[@]}"
  else
    sbox_install_apps
  fi
  unset SBOX_SKIP_MISSING
  log "Master user: ${user}"
  log "Log file: /var/log/sbox-pack/install.log"
  log "SSH was not changed. The sshd from the provider image is still what you log in with."
  for app in "${skipped[@]+"${skipped[@]}"}"; do
    [[ "${app}" == base ]] && skipped_base=1
  done
  if [[ "${skipped_base}" == 1 ]]; then
    log "The base app is not in this tree yet, so the sshd drop-in, RAID alerts and the health timer were not installed."
  fi
  if ((${#skipped[@]} > 0)); then
    log "No install script yet for:"
    for app in "${skipped[@]}"; do
      log "  ${app}"
    done
    log "Nothing was marked installed for those apps. When the script is in the tree, run: sudo sbox install <app>"
  fi
  log "Manage this machine with: sudo sbox"
  log "A later sudo ./install.sh --local only refreshes the scripts. It does not create the user again."
  bash "${SBOX_ROOT}/scripts/sbox" list
}

run_stage2() {
  source_tree
  sbox_assert_supported_os
  sbox_assert_amd64
  sbox_assert_clean_machine
  sbox_assert_network
  load_answers_if_any
  finalize_import
  reject_password_channel_clash
  if declare -F sbox_password_reject_env >/dev/null 2>&1; then
    sbox_password_reject_env
  fi
  if ! sbox_noninteractive && ! sbox_dry_run; then
    if [[ ! -t 0 ]]; then
      die "No terminal is available for questions. Re-run with --answers FILE and a mode 0600 password file, or --password-stdin."
    fi
  fi
  sbox_prepare_log
  log "sbox-pack install. Tree ${SBOX_ROOT}. Version $(sbox_installed_tag)."
  if sbox_dry_run; then
    bash "${SBOX_ROOT}/scripts/bootstrap.sh" --dry-run
  else
    bash "${SBOX_ROOT}/scripts/bootstrap.sh"
  fi
  first_run
}

run_local_stage1() {
  source_tree
  sbox_assert_supported_os
  sbox_assert_amd64
  sbox_assert_clean_machine
  sbox_assert_network
  load_answers_if_any
  finalize_import
  reject_password_channel_clash
  if install_finished; then
    if sbox_dry_run; then
      log "Would refresh /opt/sbox-pack from this checkout and relink /usr/local/sbin/sbox."
      log "The master user would be left as it is. Nothing was changed."
      exit 0
    fi
    log "sbox-pack is already installed. Refreshing /opt/sbox-pack from this checkout."
    log "The master user stays as it is. SSH is not changed. App installers are not run; use sbox install."
    publish_tree "${SCRIPT_DIR}"
    install -d -m 0755 /usr/local/sbin
    ln -sfn /opt/sbox-pack/scripts/sbox /usr/local/sbin/sbox
    log "Scripts refreshed (VERSION=local). Use sbox to manage apps."
    exit 0
  fi
  if sbox_dry_run; then
    run_stage2
    return 0
  fi
  publish_tree "${SCRIPT_DIR}"
  exec bash /opt/sbox-pack/install.sh --stage2 "$@"
}

run_tag_stage1() {
  if pin_is_placeholder; then
    die "This install.sh has no release pin yet. From a checkout on the test VM run: sudo ./install.sh --local"
  fi
  ref_valid "${SBOX_REF_PINNED}" || die "pinned ref is not a release tag: ${SBOX_REF_PINNED}"
  [[ "${SBOX_SUMS_PINNED}" =~ ^[0-9a-fA-F]{64}$ ]] || die "pinned SHA256SUMS digest is not 64 hex characters."
  load_answers_if_any
  if [[ -n "${SBOX_REF:-}" && "${SBOX_REF}" != "${SBOX_REF_PINNED}" ]]; then
    die "SBOX_REF=${SBOX_REF} does not match the pinned tag ${SBOX_REF_PINNED}. A baked pin cannot be overridden."
  fi
  finalize_import
  reject_password_channel_clash
  preflight_os
  preflight_arch
  preflight_clean
  preflight_network
  if install_finished; then
    die "sbox-pack is already installed. Use sbox to manage it. Nothing was changed."
  fi
  fetch_release "${SBOX_REF_PINNED}" "$@"
}

reexec_root() {
  if [[ -z "${SCRIPT_FILE}" ]]; then
    die "install.sh is not a file on disk, so it cannot re-run itself with sudo. Re-run as: sudo bash <(curl -fsSL https://raw.githubusercontent.com/${SBOX_REPO}/<tag>/install.sh)"
  fi
  command -v sudo >/dev/null 2>&1 || die "install.sh needs root, and sudo is not installed. Log in as root and run it again."
  # The password is not in this list. sudo would otherwise copy it into root's environment.
  exec sudo --preserve-env=SBOX_REF,SBOX_NONINTERACTIVE,SBOX_MASTER,SBOX_APPS,SBOX_IMPORT,SBOX_MASTER_PASSWORD_FILE,SBOX_LE_HOSTNAME,SBOX_LE_EMAIL,SBOX_LE_STAGING,SBOX_F2B_IGNORE,SBOX_HOSTNAME,SBOX_DRY_RUN \
    bash "${SCRIPT_FILE}" "$@"
}

parse_args() {
  HELP=0
  LOCAL=0
  DRY=0
  STAGE2=0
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
      --stage2)
        STAGE2=1
        shift
        ;;
      --password-stdin)
        PASSWORD_STDIN=1
        shift
        ;;
      --password | --password=*)
        usage_error "do not pass the password on the command line. Use a prompt, --password-stdin, or SBOX_MASTER_PASSWORD_FILE."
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
  if [[ "${LOCAL}" == 1 && -z "${SCRIPT_DIR}" ]]; then
    die "--local reads the checkout that contains install.sh. Copy the repository onto the VM and run: sudo ./install.sh --local"
  fi
  if [[ "${LOCAL}" == 0 && "${STAGE2}" == 0 ]] && pin_is_placeholder; then
    die "This install.sh has no release pin yet. From a checkout on the test VM run: sudo ./install.sh --local"
  fi
  if [[ "${STAGE2}" == 1 && "${LOCAL}" == 0 && "${SCRIPT_DIR}" != /opt/sbox-pack ]]; then
    die "--stage2 is only for the copy in /opt/sbox-pack. From a checkout run: sudo ./install.sh --local"
  fi
  reject_password_channel_clash
  if [[ "$(id -u)" -ne 0 ]]; then
    reexec_root "$@"
  fi
  trap on_exit EXIT
  export_mode_flags
  if [[ "${STAGE2}" == 1 ]]; then
    run_stage2
    return 0
  fi
  if [[ "${LOCAL}" == 1 ]]; then
    run_local_stage1 "$@"
    return 0
  fi
  run_tag_stage1 "$@"
}

SCRIPT_FILE=""
SCRIPT_DIR=""
if [[ -n "${BASH_SOURCE[0]:-}" && -f "${BASH_SOURCE[0]}" ]]; then
  SCRIPT_FILE=$(readlink -f "${BASH_SOURCE[0]}")
  # A process substitution is /dev/fd or /proc, not a checkout we can re-exec.
  case "${SCRIPT_FILE}" in
    /dev/fd/* | /proc/* | /dev/fd* )
      SCRIPT_FILE=""
      SCRIPT_DIR=""
      ;;
    *)
      SCRIPT_DIR=$(cd "$(dirname "${SCRIPT_FILE}")" && pwd)
      ;;
  esac
fi

main "$@"
