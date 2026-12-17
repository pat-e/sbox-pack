#!/usr/bin/env bash
# install/fail2ban.sh — the fail2ban app: ban addresses that attack SSH,
# nginx and FTP, with nftables.
#
# What it sets up, and who reads it (fail2ban.service, on start or reload):
#   - jail.d/00-sbox-defaults.local: nftables ban actions, 1 h first ban,
#     growing for repeat offenders up to 4 weeks
#   - jail.d/sbox.local: sshd (journal, aggressive, the SSH port), the nginx
#     jails (stock filters plus nginx-sbox-probe and nginx-sbox-applogin),
#     vsftpd, recidive. Re-rendered at the end of every install run, so a
#     jail is on only for an installed app.
#   - filter.d/nginx-sbox-{probe,applogin}.conf (sample logs in fail2ban/tests/)
#   - filter.d + action.d/sbox-blacklist.conf: the [sbox-blacklist] jail, a
#     permanent ban (bantime = -1, nftables drop) for addresses and networks
#     added with `sudo sbox f2b blacklist add`
#   - jail.d/00-ignoreip.local (managed by `sbox f2b whitelist`; the old
#     /usr/local/sbin/sbox-f2b-ignore still works): addresses never banned.
#     Asked for here (unattended: SBOX_F2B_IGNORE, a space- or
#     comma-separated list; empty for none).
#
# Usage: fail2ban.sh [--dry-run]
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
    sed -n '2,22p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
    exit 0
    ;;
  *) usage_error "unknown argument: $1" ;;
esac

sbox_require_root "the fail2ban app"
log "fail2ban app: SSH, nginx and FTP jails with nftables bans."
pkg_install fail2ban python3-systemd

sbox_install_file "${SBOX_ROOT}/fail2ban/jail.d/00-sbox-defaults.local" /etc/fail2ban/jail.d/00-sbox-defaults.local 0644
for filter in authelia nginx-sbox-probe nginx-sbox-applogin sbox-blacklist; do
  sbox_install_file "${SBOX_ROOT}/fail2ban/filter.d/${filter}.conf" "/etc/fail2ban/filter.d/${filter}.conf" 0644
done
sbox_install_file "${SBOX_ROOT}/fail2ban/action.d/sbox-blacklist.conf" /etc/fail2ban/action.d/sbox-blacklist.conf 0644
sbox_link_tool sbox-f2b-ignore

# Addresses never banned: your home, a second server, ...
if sbox_noninteractive; then
  [[ -v SBOX_F2B_IGNORE ]] || die "non-interactive mode needs SBOX_F2B_IGNORE (set it empty for none)."
  ignore=${SBOX_F2B_IGNORE}
else
  ignore=${SBOX_F2B_IGNORE:-}
  ask ignore "Addresses fail2ban must never ban (your home IP, another server). Space-separated IPs or networks; empty for none. More later with: sudo sbox f2b whitelist add." "${ignore}"
fi
SBOX_F2B_INSTALLING=1
export SBOX_F2B_INSTALLING
if ! sbox_dry_run; then
  python3 "${SBOX_ROOT}/scripts/sbox-f2b" whitelist init
fi
for addr in ${ignore//,/ }; do
  if sbox_dry_run; then
    log "Would add ${addr} to the fail2ban ignore list."
  else
    python3 "${SBOX_ROOT}/scripts/sbox-f2b" whitelist add "${addr}" "added at install"
  fi
done

sbox_fail2ban_refresh
sbox_systemctl enable --now fail2ban.service
sbox_note "fail2ban app done. Status: sudo sbox f2b status; banned: sudo sbox f2b banned; never banned: sudo sbox f2b whitelist list; banned for good: sudo sbox f2b blacklist list"
