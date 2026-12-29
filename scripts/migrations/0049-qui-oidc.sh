#!/usr/bin/env bash
# 0049-qui-oidc.sh — qui signs in through Authelia (OpenID Connect), as SFTPGo
# does since 0035, instead of its own master-password login.
#
# nginx installed (Authelia):
#   - qui's client secret and its PBKDF2 digest are appended to
#     /etc/sbox-pack/authelia-secrets.conf (existing ones stay);
#   - /etc/authelia/configuration.yml is rendered again with the qui client,
#     validated and Authelia restarted;
#   - a self-signed placeholder certificate of a dot-less host name gets the
#     <host>.local name qui checks, when it still lacks it.
# qui installed:
#   - /etc/nginx/apps/qui.conf (its comment names the new sign-in);
#   - ~/docker/docker-compose.yml with the env_file and extra_hosts of the new
#     fragment, ~/docker/qui/oidc.env and ca-bundle.pem, SBOX_AUTHELIA_HOST in
#     ~/docker/.env;
#   - the local account in qui.db gets a random password nobody knows (the
#     instances, API keys and settings stay), the container is recreated; a
#     stopped qui stays stopped.
#
# A no-op without the nginx app.

set -Eeuo pipefail

SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"

sbox_marker_installed nginx || exit 0
[[ -f "${SBOX_AUTHELIA_CONF}" ]] || exit 0

HOST=$(sbox_web_host)

log "Migration 0049: OpenID Connect client for qui in Authelia."
sbox_authelia_ensure_secrets
sbox_authelia_render_config "${HOST}"
sbox_systemctl restart authelia.service
reload=0
if sbox_nginx_selfsigned_san_fix "${HOST}"; then
  reload=1
fi
if sbox_marker_installed qui; then
  sbox_install_file "${SBOX_ROOT}/nginx/apps/qui.conf" /etc/nginx/apps/qui.conf 0644
  reload=1
fi
((reload == 0)) || sbox_nginx_reload

if sbox_marker_installed qui; then
  log "Migration 0049: qui signs in through Authelia."
  bash "${SBOX_ROOT}/scripts/sbox-compose" install
  sbox_qui_oidc_setup
  {
    printf 'Return qui to its own master-password login (previous release):\n\n'
    printf '  sudo rm -f /var/lib/sbox-pack/migrations/0049-qui-oidc.sh\n'
    printf '  sudo sbox install qui --reinstall\n\n'
    cat <<'EOT'
That asks for the master password and sets it as qui's login again (the older
release restores its own docker-compose fragment without OpenID).
Notes:
- ~/docker/qui/qui.db stays: your instances, API keys and settings are kept.
  The password of its local account was replaced by a random one, so until the
  reinstall above sets it again, only the Authelia sign-in opens qui. API keys
  work all the time.
- ~/docker/qui/oidc.env and ca-bundle.pem stay on disk; the older release
  ignores them. Delete them if you no longer want them.
- Authelia keeps its (unused) OpenID Connect client; its secret stays in
  /etc/sbox-pack/authelia-secrets.conf.
EOT
  } | sbox_rollback_add "Undo 0049-qui-oidc.sh (qui's own login again)"
else
  sbox_note "Authelia now also has an OpenID Connect client for qui (used when you install qui: no second password)."
fi
