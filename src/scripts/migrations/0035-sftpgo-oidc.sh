#!/usr/bin/env bash
# 0035-sftpgo-oidc.sh — SFTPGo signs in through Authelia (OpenID Connect)
# instead of its own master-password login behind a second prompt.
#
# nginx installed (Authelia):
#   - the OpenID Connect secrets (hmac secret, SFTPGo client secret and its
#     PBKDF2 digest) are appended to /etc/sbox-pack/authelia-secrets.conf
#     (existing ones stay) and the signing key /etc/authelia/oidc-jwks.pem is
#     made once;
#   - /etc/authelia/configuration.yml is rendered again, validated and Authelia
#     restarted;
#   - a self-signed placeholder certificate of a dot-less host name gets the
#     <host>.local name SFTPGo checks (Authelia's cookie domain needs a dot).
# sftpgo installed:
#   - ~/docker/sftpgo/oidc.env and ca-bundle.pem, SBOX_AUTHELIA_HOST in
#     ~/docker/.env, ~/docker/docker-compose.yml with the env_file and
#     extra_hosts of the new fragment;
#   - the master user's record in sftpgo.db gets a random password nobody
#     knows (shares and everything else stay), the container is recreated.
#
# A no-op without the nginx app.

set -Eeuo pipefail

SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"

sbox_marker_installed nginx || exit 0
[[ -f "${SBOX_AUTHELIA_CONF}" ]] || exit 0

MASTER=$(master_user)
HOST=$(sbox_web_host)

log "Migration 0035: OpenID Connect provider in Authelia (SFTPGo's sign-in)."
sbox_authelia_ensure_secrets
sbox_authelia_render_config "${HOST}"
sbox_systemctl restart authelia.service
if sbox_nginx_selfsigned_san_fix "${HOST}"; then
  sbox_nginx_reload
fi

if sbox_marker_installed sftpgo; then
  log "Migration 0035: SFTPGo signs in through Authelia."
  bash "${SBOX_ROOT}/scripts/sbox-compose" install
  sbox_sftpgo_oidc_setup
  {
    printf 'Return SFTPGo to its own master-password login (previous release):\n\n'
    printf '  sudo rm -f /var/lib/sbox-pack/migrations/0035-sftpgo-oidc.sh\n'
    printf '  sudo sbox install sftpgo --reinstall\n\n'
    cat <<EOT
That asks for the master password and sets it as SFTPGo's login again (the
older release restores its own docker-compose fragment without OpenID).
Notes:
- ~/docker/sftpgo/sftpgo.db stays: your shares and the user record are kept.
  ${MASTER}'s password there was replaced by a random one, so until the
  reinstall above sets it again, only the Authelia sign-in opens SFTPGo.
- ~/docker/sftpgo/oidc.env and ca-bundle.pem stay on disk; the older release
  ignores them. Delete them if you no longer want them.
- Authelia keeps its (unused) OpenID Connect client; the signing key is
  /etc/authelia/oidc-jwks.pem and the secrets stay in
  /etc/sbox-pack/authelia-secrets.conf.
EOT
  } | sbox_rollback_add "Undo 0035-sftpgo-oidc.sh (SFTPGo's own login again)"
else
  sbox_note "Authelia is now an OpenID Connect provider (for SFTPGo; client secret and signing key made)."
fi
