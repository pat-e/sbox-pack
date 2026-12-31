#!/usr/bin/env bash
# install/cli-tools.sh — terminal tools: glances, btop, htop, fastfetch, tmux,
# eza, PowerShell.
#
#   - btop, htop, fastfetch, tmux: Debian packages; no service.
#   - ~/.config/tmux/tmux.conf: seeded once for the master user from
#     cli-tools/tmux.conf (mouse, 50k history, 1-based windows, OSC 52
#     clipboard, renumber-windows); an existing file is never overwritten.
#   - glances: Debian package, installed WITHOUT its recommended packages
#     (a web stack, InfluxDB, SNMP, matplotlib ... nothing a terminal needs).
#     Picked by hand: lm-sensors (temperatures), python3-docker and
#     python3-dateutil (the containers list: CPU, memory, I/O per container).
#     /etc/modules-load.d/sbox-drivetemp.conf loads the kernel's drivetemp
#     module (when the kernel ships it) so SATA drive temperatures show up
#     in `sensors` and glances too.
#     Debian 13's python3-docker (7.x) negotiates the API version with
#     docker-ce and depends on nothing Docker-related; without the docker app
#     the list is just empty.
#     Debian enables a root glances.service (a web/XML-RPC server nothing
#     uses) on install; it is disabled and stopped right away. glances is
#     for the terminal: run `glances` over SSH.
#   - ll: `eza -laah --group-directories-first` (ls without eza), as a marked
#     block in the master user's ~/.bashrc (cli-tools/bashrc); new shells
#     have it. The same block runs fastfetch (a system summary) when the
#     master logs in over SSH.
#     /etc/glances/glances.conf: Debian's file (containers on, as Debian
#     ships it); installed whole so `sudo sbox update` can change it later.
#   - eza and PowerShell (pwsh): from the apt sources bootstrap.sh added
#     (deb.gierens.de, packages.microsoft.com); amd64 only.
#
# Usage: cli-tools.sh [--dry-run]
# Exit codes: 0 ok, 1 error, 2 usage.

set -Eeuo pipefail

SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"

case "${1:-}" in
  "") ;;
  --dry-run) export SBOX_DRY_RUN=1 ;;
  -h | --help)
    sed -n '2,/^# Exit codes/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
    exit 0
    ;;
  *) usage_error "unknown argument: $1" ;;
esac

sbox_require_root "the cli-tools app"
log "cli-tools app: glances, btop, htop, fastfetch, tmux, eza, PowerShell."

pkg_install btop htop fastfetch tmux lm-sensors
pkg_install --no-install-recommends glances python3-docker python3-dateutil
sbox_systemctl disable --now glances.service
sbox_install_file "${SBOX_ROOT}/cli-tools/glances.conf" /etc/glances/glances.conf 0644
sbox_drivetemp

if [[ "$(dpkg --print-architecture)" == amd64 ]]; then
  [[ -f /etc/apt/sources.list.d/sbox-eza.sources && -f /etc/apt/sources.list.d/sbox-microsoft-powershell.sources ]] ||
    die "the eza/PowerShell apt sources are missing; run: sudo bash ${SBOX_ROOT}/scripts/bootstrap.sh --only sources"
  pkg_install eza powershell
else
  warn "eza and PowerShell come from amd64-only repositories; skipped on $(dpkg --print-architecture)."
fi

# Seed default ~/.config/tmux/tmux.conf for the master user (never overwrites
# an existing file).
home=$(sbox_master_home)
sbox_master_dir "${home}/.config" 0755
sbox_master_dir "${home}/.config/tmux" 0755
sbox_master_seed "${SBOX_ROOT}/cli-tools/tmux.conf" "${home}/.config/tmux/tmux.conf" 0644

# Add ll alias and SSH-login fastfetch block to the master user's ~/.bashrc.
sbox_bashrc_block cli-tools "${SBOX_ROOT}/cli-tools/bashrc"
sbox_note "cli-tools app done: glances, btop, htop, fastfetch, tmux$([[ "$(dpkg --print-architecture)" == amd64 ]] && printf ', eza, pwsh')."
sbox_note "New shells have the alias ll (eza -laah --group-directories-first); an SSH login shows fastfetch."
