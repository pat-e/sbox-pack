#!/usr/bin/env bash
# 0039-needrestart.sh — installs needrestart and
# /etc/needrestart/conf.d/50-autorestart.conf, as bootstrap.sh does on a fresh
# install. needrestart runs after every apt run (also unattended-upgrades) and,
# with that file, restarts daemons still using an old copy of an updated
# shared library instead of only listing them (Debian's default when no one
# is there to answer). A hand-edited copy of the file goes to the master's
# ~/backup first (sbox_install_file).

set -Eeuo pipefail

SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"

if ! dpkg-query -W -f='${Status}\n' needrestart 2>/dev/null | grep -qx 'install ok installed'; then
  # Migrations run before sbox update's own apt-get update: stale lists could
  # name package versions the mirror no longer has.
  sbox_pkg_update || die "apt-get update failed."
  pkg_install --no-install-recommends needrestart || die "installing needrestart failed."
fi
sbox_install_file "${SBOX_ROOT}/bootstrap/50-autorestart.conf" /etc/needrestart/conf.d/50-autorestart.conf 0644

sbox_note "needrestart: daemons using an updated shared library are restarted after apt runs (also unattended-upgrades); docker and containerd are never restarted. Config: /etc/needrestart/conf.d/50-autorestart.conf."
{
  printf 'Go back to list-only restarts (Debian default) or remove needrestart:\n\n'
  printf '  sudo rm -f /etc/needrestart/conf.d/50-autorestart.conf\n'
  printf '  sudo apt-get purge -y needrestart   # optional\n'
  printf '  sudo rm -f /var/lib/sbox-pack/migrations/0039-needrestart.sh\n'
} | sbox_rollback_add "Undo 0039-needrestart.sh (automatic daemon restarts after library updates)"
