#!/usr/bin/env bash
# bootstrap.sh — base stage of a fresh sbox-pack install.
#
# install-stage2.sh runs this before the master user and the checklist. It is
# safe to run again: package installs are no-ops when already present, and
# shipped files are replaced only when their contents differ (no .bak copies;
# a copy edited by hand goes to the master user's ~/backup first).
#
# Usage: bootstrap.sh [--dry-run] [--only base-tools|sources|unattended-upgrades]
#
# Order when --only is omitted:
#   1. base-tools: apt-get update, then ca-certificates, curl, gnupg (to
#      fetch and verify repository keys), git, whiptail (TUI dialogs), and
#      sudo (for the master user). A minimal Debian 13 may lack some of these.
#   2. sources: the eza and PowerShell repositories as deb822 .sources files,
#      keys in /etc/apt/keyrings/. Their packages come later, with cli-tools.
#   3. unattended-upgrades: Debian's security updates install themselves daily,
#      and needrestart restarts the daemons that still use an old copy of an
#      updated shared library (/etc/needrestart/conf.d/50-autorestart.conf).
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
# Checked by sbox_install_keyring (common.sh) before anything is installed.
EZA_FPR="1548BC8A4B4D2688F9B0DAF7EC29E2090CE3FD43"
EZA_KEY_URL="https://raw.githubusercontent.com/eza-community/eza/main/deb.asc"
MS_FPR="AA86F75E427A19DD33346403EE4D7792F748182B"
MS_KEY_URL="https://packages.microsoft.com/keys/microsoft-2025.asc"

sbox_require_root "bootstrap.sh"
sbox_assert_supported_os
sbox_assert_amd64

section_base_tools() {
  log "Installing the base tools: ca-certificates, curl and gnupg (repository keys), whiptail (dialogs), sudo (the master user's group), git (sbox-pack's local copy of its releases)."
  sbox_pkg_update || die "apt-get update failed. Check the network and the files in /etc/apt/sources.list.d/."
  pkg_install ca-certificates curl gnupg whiptail sudo git || die "installing the base tools failed."
}

section_sources() {
  if ! sbox_dry_run; then
    command -v curl >/dev/null 2>&1 || die "curl is not installed. Run the base-tools section first."
    command -v gpg >/dev/null 2>&1 || die "gpg is not installed. Run the base-tools section first."
  fi
  log "Adding apt sources for eza and PowerShell. The packages themselves are installed by the cli-tools app."
  sbox_install_keyring "${EZA_KEY_URL}" /etc/apt/keyrings/gierens.gpg "${EZA_FPR}"
  sbox_install_keyring "${MS_KEY_URL}" /etc/apt/keyrings/microsoft-powershell.gpg "${MS_FPR}"
  sbox_install_file "${SBOX_ROOT}/bootstrap/eza.sources" /etc/apt/sources.list.d/sbox-eza.sources
  sbox_install_file "${SBOX_ROOT}/bootstrap/microsoft-powershell.sources" /etc/apt/sources.list.d/sbox-microsoft-powershell.sources
  sbox_pkg_update || die "apt-get update failed after adding the eza and PowerShell sources."
}

section_unattended() {
  log "Enabling unattended-upgrades and needrestart. apt-daily.timer reads /etc/apt/apt.conf.d/20auto-upgrades; needrestart restarts daemons after library updates (/etc/needrestart/conf.d/50-autorestart.conf)."
  pkg_install unattended-upgrades || die "installing unattended-upgrades failed."
  sbox_install_file "${SBOX_ROOT}/bootstrap/20auto-upgrades" /etc/apt/apt.conf.d/20auto-upgrades
  # --no-install-recommends: needrestart's Recommends (systemd-timesyncd,
  # systemd-cryptsetup, dbus-user-session via libpam-systemd) add nothing a
  # real Debian 13 host lacks; its Depends (Perl modules, procps, xz-utils)
  # are all it needs.
  pkg_install --no-install-recommends needrestart || die "installing needrestart failed."
  sbox_install_file "${SBOX_ROOT}/bootstrap/50-autorestart.conf" /etc/needrestart/conf.d/50-autorestart.conf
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
