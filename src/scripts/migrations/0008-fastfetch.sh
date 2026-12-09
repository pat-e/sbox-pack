#!/usr/bin/env bash
# 0008-fastfetch.sh — installs fastfetch for cli-tools and updates the
# cli-tools block in the master's ~/.bashrc to show fastfetch on SSH login. The block is replaced in place between its marker lines; the rest of
# ~/.bashrc is not touched. No-op without the cli-tools app.
set -Eeuo pipefail
SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"
sbox_marker_installed cli-tools || exit 0
pkg_install fastfetch
sbox_bashrc_block cli-tools "${SBOX_ROOT}/cli-tools/bashrc"
sbox_note "cli-tools: fastfetch installed; it shows a system summary when you log in over SSH (new logins)."
