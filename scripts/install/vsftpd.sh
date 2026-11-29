#!/usr/bin/env bash
# install/vsftpd.sh — the vsftpd app: FTP over TLS for the master user and
# for FTP-only accounts (sbox adduser).
#
# What it sets up, and who reads it (vsftpd.service, at start):
#   - /etc/vsftpd.conf from vsftpd/vsftpd.conf: TLS required for logins and
#     data with the web host's certificate (/etc/nginx/ssl/<host>/), passive
#     ports 40000-40100, local_umask 007, every user chrooted to their home
#     except the master user
#   - /etc/vsftpd.chroot_list: the master user only (not chrooted)
#   - group ftponly: every FTP-only account is in it, and sshd's drop-in
#     (base app) has DenyGroups ftponly, so those accounts never get SSH,
#     not even a port-forwarding tunnel
#   - /usr/sbin/nologin in /etc/shells (via add-shell): vsftpd's PAM stack
#     checks the shell with pam_shells, and FTP-only accounts have nologin
#   - /var/log/vsftpd.log, which fail2ban's vsftpd jail watches
# The firewall opens 21 and 40000-40100 and fail2ban enables its vsftpd jail
# at the end of the install run (sbox_finish), once this app is marked.
#
# Usage: vsftpd.sh [--dry-run]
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

sbox_require_root "the vsftpd app"
user=$(master_user)
host=$(sbox_web_host)
log "vsftpd app: FTPS on port 21 (passive 40000-40100) with the certificate of ${host}."
if ! sbox_dry_run; then
  [[ -f "/etc/nginx/ssl/${host}/fullchain.pem" && -f "/etc/nginx/ssl/${host}/key.pem" ]] ||
    die "no certificate in /etc/nginx/ssl/${host}/. The nginx app creates one; install it first."
fi

pkg_install vsftpd

if getent group ftponly >/dev/null 2>&1; then
  log "Group ftponly exists."
else
  sbox_run groupadd --system ftponly
fi
if grep -qx /usr/sbin/nologin /etc/shells; then
  log "/usr/sbin/nologin is already in /etc/shells."
else
  backup_file /etc/shells
  sbox_run add-shell /usr/sbin/nologin
fi

sbox_vsftpd_render "${host}"
sbox_render_template "${SBOX_ROOT}/vsftpd/vsftpd.chroot_list" /etc/vsftpd.chroot_list 0644 "MASTER=${user}"
if [[ ! -e /var/log/vsftpd.log ]]; then
  # fail2ban does not start a jail whose log file is missing.
  sbox_run install -m 0640 -o root -g adm /dev/null /var/log/vsftpd.log
fi

sbox_systemctl enable vsftpd.service
sbox_systemctl restart vsftpd.service
log "vsftpd app done. Connect with explicit FTP over TLS (FileZilla: \"Require explicit FTP over TLS\") to ${host}:21 as ${user}. FTP-only accounts: sudo sbox adduser <name>."
