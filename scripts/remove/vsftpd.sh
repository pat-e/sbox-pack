#!/usr/bin/env bash
# remove/vsftpd.sh — stop the FTP server.
#
# Stops and disables vsftpd.service; at the end of the run the firewall
# closes 21 and 40000-40100 and fail2ban drops its vsftpd jail. The package
# and the FTP-only accounts stay (delete those with sbox deluser first if you
# want them gone). /etc/vsftpd.conf and /etc/vsftpd.chroot_list stay unless
# --purge, which puts back Debian's vsftpd.conf from the oldest backup.
#
# Usage: vsftpd.sh [--purge] [--dry-run]
# Exit codes: 0 ok, 1 error, 2 usage.

set -Eeuo pipefail

SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"

purge=0
for arg in "$@"; do
  case "${arg}" in
    --purge) purge=1 ;;
    --dry-run) export SBOX_DRY_RUN=1 ;;
    -h | --help)
      sed -n '2,/^# Exit codes/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *) usage_error "unknown argument: ${arg}" ;;
  esac
done

sbox_require_root "removing vsftpd"
sbox_systemctl disable --now vsftpd.service
members=$(getent group ftponly | cut -d: -f4)
if [[ -n "${members}" ]]; then
  warn "FTP-only accounts stay: ${members//,/ }. They cannot log in while vsftpd is stopped; sbox deluser removes them."
fi
if ((purge)); then
  sbox_run rm -f /etc/vsftpd.chroot_list
  oldest=$(find /etc -maxdepth 1 -name 'vsftpd.conf.bak-*' | sort | head -n 1)
  if [[ -n "${oldest}" ]]; then
    sbox_run cp -a -- "${oldest}" /etc/vsftpd.conf
    log "Put back ${oldest} as /etc/vsftpd.conf."
  fi
fi
log "vsftpd stopped.$( ((purge)) || printf ' Its config stays; --purge restores the Debian default.')"
