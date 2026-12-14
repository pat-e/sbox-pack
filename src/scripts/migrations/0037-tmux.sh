#!/usr/bin/env bash
# 0037-tmux.sh — installs tmux for cli-tools and seeds the master user's
# ~/.config/tmux/tmux.conf (mouse, 50k scrollback, 1-based windows, clipboard,
# renumber-windows). An existing ~/.config/tmux/tmux.conf is left untouched.
# No-op without the cli-tools app.

set -Eeuo pipefail

SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"

sbox_marker_installed cli-tools || exit 0

pkg_install tmux

home=$(sbox_master_home)
sbox_master_dir "${home}/.config" 0755
sbox_master_dir "${home}/.config/tmux" 0755
sbox_master_seed "${SBOX_ROOT}/cli-tools/tmux.conf" "${home}/.config/tmux/tmux.conf" 0644

sbox_note "cli-tools: tmux installed (default config seeded at ~/.config/tmux/tmux.conf if not already present)."
{
  printf 'Remove tmux if you do not want it:\n\n'
  printf '  sudo apt-get remove -y tmux\n'
  printf '  rm -f ~/.config/tmux/tmux.conf\n'
  printf '  sudo rm -f /var/lib/sbox-pack/migrations/0037-tmux.sh\n'
} | sbox_rollback_add "Undo 0037-tmux.sh (remove tmux and default tmux.conf)"
