#!/usr/bin/env bash
# bootstrap.sh — base stage of a fresh sbox-pack install.
#
# install-stage2.sh runs this before the master user and the checklist. It is
# safe to run again: package installs are no-ops when already present, and
# shipped files are replaced only when their contents differ (the previous
# file is kept as <file>.bak-YYYY-MM-DD).
#
# Usage: bootstrap.sh [--dry-run] [--only base-tools|sources|unattended-upgrades]
#
# Order when --only is omitted:
#   1. base-tools: apt-get update, then ca-certificates, curl and gnupg (to
#      fetch and check repository keys), whiptail (the dialogs) and sudo (the
#      master user's group). A minimal Debian 13 may have none of them.
#   2. sources: the eza and PowerShell repositories as deb822 .sources files,
#      keys in /etc/apt/keyrings/. Their packages come later, with cli-tools.
#   3. unattended-upgrades: Debian's security updates install themselves daily.
#
# Every package goes through pkg_install (apt-get, non-interactive, waits for
# the dpkg lock).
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

Sections, in order: base-tools, sources, unattended-upgrades.
Without --only, all three run. sources needs base-tools (curl, gnupg).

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
  "" | base-tools | sources | unattended-upgrades) ;;
  *)
    usage_error "unknown section: ${ONLY}"
    ;;
esac

# Fingerprints of the keys apt will trust for the two extra repositories.
# Checked by install_keyring before anything is installed.
EZA_FPR="1548BC8A4B4D2688F9B0DAF7EC29E2090CE3FD43"
EZA_KEY_URL="https://raw.githubusercontent.com/eza-community/eza/main/deb.asc"
MS_FPR="AA86F75E427A19DD33346403EE4D7792F748182B"
MS_KEY_URL="https://packages.microsoft.com/keys/microsoft-2025.asc"

sbox_require_root "bootstrap.sh"
sbox_assert_supported_os
sbox_assert_amd64

# Download a repository key and install only the key with the expected
# fingerprint. The download is imported into a throwaway keyring and that one
# key (with its subkeys) is exported again, so extra keys in the download can
# never become keys apt trusts.
install_keyring() {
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
  backup_file "${dest}"
  install -m 0644 -o root -g root "${work}/key.gpg" "${dest}"
  rm -rf "${work}"
  log "Installed ${dest}."
}

section_base_tools() {
  log "Installing the base tools: ca-certificates, curl and gnupg (repository keys), whiptail (dialogs), sudo (the master user's group)."
  sbox_pkg_update || die "apt-get update failed. Check the network and the files in /etc/apt/sources.list.d/."
  pkg_install ca-certificates curl gnupg whiptail sudo || die "installing the base tools failed."
}

section_sources() {
  if ! sbox_dry_run; then
    command -v curl >/dev/null 2>&1 || die "curl is not installed. Run the base-tools section first."
    command -v gpg >/dev/null 2>&1 || die "gpg is not installed. Run the base-tools section first."
  fi
  log "Adding apt sources for eza and PowerShell. The packages themselves are installed by the cli-tools app."
  install_keyring "${EZA_KEY_URL}" /etc/apt/keyrings/gierens.gpg "${EZA_FPR}"
  install_keyring "${MS_KEY_URL}" /etc/apt/keyrings/microsoft-powershell.gpg "${MS_FPR}"
  sbox_install_file "${SBOX_ROOT}/bootstrap/eza.sources" /etc/apt/sources.list.d/sbox-eza.sources
  sbox_install_file "${SBOX_ROOT}/bootstrap/microsoft-powershell.sources" /etc/apt/sources.list.d/sbox-microsoft-powershell.sources
  sbox_pkg_update || die "apt-get update failed after adding the eza and PowerShell sources."
}

section_unattended() {
  log "Enabling unattended-upgrades. apt-daily.timer reads /etc/apt/apt.conf.d/20auto-upgrades."
  pkg_install unattended-upgrades || die "installing unattended-upgrades failed."
  sbox_install_file "${SBOX_ROOT}/bootstrap/20auto-upgrades" /etc/apt/apt.conf.d/20auto-upgrades
}

case "${ONLY}" in
  base-tools) section_base_tools ;;
  sources) section_sources ;;
  unattended-upgrades) section_unattended ;;
  "")
    section_base_tools
    section_sources
    section_unattended
    ;;
esac

log "Bootstrap complete."
