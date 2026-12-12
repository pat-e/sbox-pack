#!/usr/bin/env bash
# 0036-sftpgo-webclient.sh — SFTPGo's WebClient hides what Authelia replaces.
#
# SFTPGo signs in through Authelia only (migration 0035; SFTP, FTP, WebDAV
# and the REST API are off), so its own two-factor page, Change Password,
# SSH public keys, TLS certificate and API key controls do nothing. The
# master user's record in sftpgo.db gets filters.web_client (mfa-disabled,
# password-change-disabled, password-reset-disabled, publickey-change-disabled,
# tls-cert-change-disabled, api-key-auth-change-disabled), and its own TOTP
# switched off first (SFTPGo refuses mfa-disabled for a user who has it on).
# sbox_sftpgo_oidc_setup does it with the same loaddata run as a new install:
# shares and everything else in sftpgo.db stay, the container is recreated.
#
# A no-op without the sftpgo app or Authelia (the nginx app).

set -Eeuo pipefail

SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"

sbox_marker_installed sftpgo || exit 0
sbox_marker_installed nginx || exit 0
[[ -f "${SBOX_AUTHELIA_CONF}" ]] || exit 0

MASTER=$(master_user)

log "Migration 0036: SFTPGo's WebClient hides its own two-factor, password, key and API key controls."
sbox_sftpgo_oidc_setup
{
  printf 'Show SFTPGo'"'"'s own two-factor, Change Password, SSH key, TLS certificate and API key controls again:\n\n'
  printf '  sudo rm -f /var/lib/sbox-pack/migrations/0036-sftpgo-webclient.sh\n'
  printf '  sudo sbox logins sftpgo\n\n'
  cat <<EOT
That writes ${MASTER}'s record in ~/docker/sftpgo/sftpgo.db again with the
previous release's defaults, without the WebClient restrictions. Your shares
stay. Sign-in still goes through Authelia only.
EOT
} | sbox_rollback_add "Undo 0036-sftpgo-webclient.sh (SFTPGo's own WebClient controls shown again)"
