#!/usr/bin/env bash
# 0041-f2b-blacklist.sh — adds the permanent blacklist to the fail2ban app:
# the filter + action files of the [sbox-blacklist] jail, the jail itself
# (sbox_fail2ban_refresh re-renders jail.d/sbox.local from the template and
# reloads fail2ban) and `sudo sbox f2b ...`, which reaches the server with the
# new scripts/. The old sbox-f2b-ignore keeps working as a wrapper.

set -Eeuo pipefail

SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"

sbox_marker_installed fail2ban || exit 0

sbox_install_file "${SBOX_ROOT}/fail2ban/filter.d/sbox-blacklist.conf" /etc/fail2ban/filter.d/sbox-blacklist.conf 0644
sbox_install_file "${SBOX_ROOT}/fail2ban/action.d/sbox-blacklist.conf" /etc/fail2ban/action.d/sbox-blacklist.conf 0644
sbox_fail2ban_refresh

sbox_note "fail2ban: new command 'sudo sbox f2b' (status, banned, ban, unban, whitelist, blacklist). 'sudo sbox f2b blacklist add <ip-or-cidr>' bans for good, also after a reboot."
{
  printf 'Remove the [sbox-blacklist] section from /etc/fail2ban/jail.d/sbox.local first, then:\n\n'
  printf '  sudo rm -f /etc/fail2ban/filter.d/sbox-blacklist.conf /etc/fail2ban/action.d/sbox-blacklist.conf\n'
  printf '  sudo rm -f /var/lib/sbox-pack/migrations/0041-f2b-blacklist.sh\n'
  printf '  sudo fail2ban-client -t && sudo systemctl reload fail2ban.service\n'
} | sbox_rollback_add "Undo 0041-f2b-blacklist.sh (remove the sbox-blacklist jail)"
