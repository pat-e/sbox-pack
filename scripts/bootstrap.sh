#!/usr/bin/env bash
# bootstrap.sh — base stage of a fresh sbox-pack install.
#
# install.sh runs this after the core tree is on disk and before the checklist.
# It is safe to run again: package installs are no-ops when already present,
# and shipped files are replaced only when their contents differ (the previous
# file is kept as <file>.bak-YYYY-MM-DD).
#
# Usage: bootstrap.sh [--dry-run] [--only apt-fast|sources|unattended-upgrades|base-tools]
#
# Order when --only is omitted:
#   1. apt-fast, using plain apt-get for this step only
#   2. apt sources for eza and PowerShell (packages are installed later by cli-tools)
#   3. unattended-upgrades
#   4. base tools, including whiptail and sudo
#
# Exit codes: 0 ok, 1 error, 2 usage.

set -Eeuo pipefail

script_path=$(readlink -f "${BASH_SOURCE[0]}")
SBOX_ROOT=$(cd "$(dirname "${script_path}")/.." && pwd)
export SBOX_ROOT

# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"

usage() {
  cat <<'EOF'
Usage: bootstrap.sh [--dry-run] [--only SECTION]

Prepare a fresh Debian 13 system for the sbox-pack checklist.

Sections, in order: apt-fast, sources, unattended-upgrades, base-tools.
Without --only, all four run. Later sections need apt-fast.

--dry-run   print the commands and file installs without changing the system
--only      run one section
EOF
}

ONLY=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    -h | --help)
      usage
      exit 0
      ;;
    --dry-run)
      export SBOX_DRY_RUN=1
      shift
      ;;
    --only)
      [[ $# -ge 2 ]] || usage_error "--only needs a section name"
      ONLY=$2
      shift 2
      ;;
    *)
      usage_error "unknown argument: $1"
      ;;
  esac
done

case "${ONLY}" in
  "" | apt-fast | sources | unattended-upgrades | base-tools) ;;
  *)
    usage_error "unknown section: ${ONLY}"
    ;;
esac

# Fingerprints checked before a key is installed. These keys are what apt
# trusts for the third-party repositories below.
APT_FAST_FPR="BC5934FD3DEBD4DAEA544F791E2824A7F22B44BD"
APT_FAST_KEY_URL="https://keyserver.ubuntu.com/pks/lookup?op=get&search=0x${APT_FAST_FPR}"
EZA_FPR="1548BC8A4B4D2688F9B0DAF7EC29E2090CE3FD43"
EZA_KEY_URL="https://raw.githubusercontent.com/eza-community/eza/main/deb.asc"
MS_FPR="AA86F75E427A19DD33346403EE4D7792F748182B"
MS_KEY_URL="https://packages.microsoft.com/keys/microsoft-2025.asc"

sbox_require_root "bootstrap.sh"
sbox_assert_supported_os
sbox_assert_amd64

install_keyring() {
  local url=$1 dest=$2 expected=$3
  log "Key ${dest} (fingerprint ${expected})."
  if sbox_dry_run; then
    log "Would download ${url} and install ${dest}."
    return 0
  fi
  local work fpr
  work=$(mktemp -d)
  chmod 700 "${work}"
  mkdir -p "${work}/gnupg"
  chmod 700 "${work}/gnupg"
  if ! curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 15 --max-time 60 -o "${work}/key.asc" "${url}"; then
    rm -rf "${work}"
    die "download failed: ${url}"
  fi
  fpr=$(gpg --batch --homedir "${work}/gnupg" --show-keys --with-colons "${work}/key.asc" | awk -F: '$1 == "fpr" { print $10; exit }')
  if [[ "${fpr}" != "${expected}" ]]; then
    rm -rf "${work}"
    die "fingerprint mismatch for ${dest}: got ${fpr:-none}, expected ${expected}. The key was not installed."
  fi
  gpg --batch --homedir "${work}/gnupg" --dearmor --yes --output "${work}/key.gpg" "${work}/key.asc"
  install -d -m 0755 /etc/apt/keyrings
  if [[ -f "${dest}" ]] && cmp -s "${work}/key.gpg" "${dest}"; then
    log "Unchanged: ${dest}"
    rm -rf "${work}"
    return 0
  fi
  backup_file "${dest}"
  install -m 0644 -o root -g root "${work}/key.gpg" "${dest}"
  rm -rf "${work}"
  log "Installed ${dest}."
}

require_apt_fast() {
  # A full --dry-run prints every section. apt-fast is not actually installed
  # between sections in that mode, so the presence check is for a real run.
  if sbox_dry_run; then
    return 0
  fi
  if ! command -v apt-fast >/dev/null 2>&1; then
    die "apt-fast is not installed yet. Run the apt-fast section first."
  fi
}

section_apt_fast() {
  log "Installing apt-fast with apt-get. Later package installs go through apt-fast."
  if ! sbox_run env DEBIAN_FRONTEND=noninteractive apt-get update; then
    die "apt-get update failed."
  fi
  # curl, gnupg and ca-certificates have to exist before the key download.
  # aria2 is apt-fast's downloader. This is the only plain apt-get install.
  if ! sbox_run env DEBIAN_FRONTEND=noninteractive apt-get install -y gnupg curl ca-certificates aria2; then
    die "installing gnupg, curl, ca-certificates and aria2 failed."
  fi
  install_keyring "${APT_FAST_KEY_URL}" /etc/apt/keyrings/apt-fast.gpg "${APT_FAST_FPR}"
  sbox_install_file "${SBOX_ROOT}/bootstrap/apt-fast.sources" /etc/apt/sources.list.d/sbox-apt-fast.sources
  if sbox_dry_run; then
    log "Would preseed apt-fast (10 connections, no extra download prompt, apt-get) and install it."
    return 0
  fi
  # Preseed before the package is unpacked so apt-get does not stop on debconf.
  printf '%s\n' \
    "apt-fast apt-fast/maxdownloads string 10" \
    "apt-fast apt-fast/dlflag boolean true" \
    "apt-fast apt-fast/aptmanager string apt-get" | debconf-set-selections
  if ! env DEBIAN_FRONTEND=noninteractive apt-get update; then
    die "apt-get update failed after adding the apt-fast source."
  fi
  if ! env DEBIAN_FRONTEND=noninteractive apt-get install -y apt-fast; then
    die "installing apt-fast failed. The PPA suite is set in bootstrap/apt-fast.sources."
  fi
  # A re-run finds the package already installed. Reconfigure applies the
  # preseed, which the first install's postinst already consumed.
  if ! env DEBIAN_FRONTEND=noninteractive dpkg-reconfigure -f noninteractive apt-fast; then
    die "dpkg-reconfigure apt-fast failed."
  fi
  log "apt-fast is installed. Further package installs use pkg_install."
}

section_sources() {
  require_apt_fast
  if ! sbox_dry_run; then
    command -v gpg >/dev/null 2>&1 || die "gpg is not installed. Run the apt-fast section first."
  fi
  log "Adding apt sources for eza and PowerShell. The packages themselves are installed by the cli-tools app."
  install_keyring "${EZA_KEY_URL}" /etc/apt/keyrings/gierens.gpg "${EZA_FPR}"
  install_keyring "${MS_KEY_URL}" /etc/apt/keyrings/microsoft-powershell.gpg "${MS_FPR}"
  sbox_install_file "${SBOX_ROOT}/bootstrap/eza.sources" /etc/apt/sources.list.d/sbox-eza.sources
  sbox_install_file "${SBOX_ROOT}/bootstrap/microsoft-powershell.sources" /etc/apt/sources.list.d/sbox-microsoft-powershell.sources
  if ! sbox_pkg_update; then
    die "apt-fast update failed after adding the eza and PowerShell sources."
  fi
}

section_unattended() {
  require_apt_fast
  log "Enabling unattended-upgrades. apt-daily.timer reads /etc/apt/apt.conf.d/20auto-upgrades."
  pkg_install unattended-upgrades
  sbox_install_file "${SBOX_ROOT}/bootstrap/20auto-upgrades" /etc/apt/apt.conf.d/20auto-upgrades
}

section_base_tools() {
  require_apt_fast
  log "Installing whiptail, sudo and the base tools the checklist needs."
  pkg_install whiptail sudo ca-certificates curl gnupg
}

case "${ONLY}" in
  apt-fast) section_apt_fast ;;
  sources) section_sources ;;
  unattended-upgrades) section_unattended ;;
  base-tools) section_base_tools ;;
  "")
    section_apt_fast
    section_sources
    section_unattended
    section_base_tools
    ;;
esac

log "Bootstrap section complete."
