#!/usr/bin/env bash
# remove/nginx.sh — stop serving the sbox-pack website.
#
# sbox remove nginx runs this only when no installed app needs nginx any
# more. It stops and disables nginx and unlinks the site. The nginx package
# stays (sbox-pack does not remove software). Config, the password file and
# certificates stay unless --purge, which deletes sbox-pack's nginx files,
# /etc/htpasswd.d/htpasswd.<master>, /etc/nginx/ssl and the deploy hook.
# Let's Encrypt's own copy of the certificate and its account stay in
# /etc/letsencrypt; `sudo certbot delete --cert-name <host>` removes them.
# Your own web page in /srv/www always stays (even with --purge): it holds
# your files, not sbox-pack's.
#
# Usage: nginx.sh [--purge] [--dry-run]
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
      sed -n '2,15p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *) usage_error "unknown argument: ${arg}" ;;
  esac
done

sbox_require_root "removing nginx"
MASTER=$(master_user)

sbox_systemctl disable --now nginx.service
sbox_run rm -f /etc/nginx/sites-enabled/sbox.conf

if ((purge)); then
  log "Purging sbox-pack's nginx files, the web password file and the certificate copies."
  sbox_run rm -f /etc/nginx/sites-available/sbox.conf \
    /etc/nginx/snippets/ssl-params.conf /etc/nginx/snippets/proxy.conf \
    /etc/nginx/snippets/auth.conf /etc/nginx/snippets/acme-challenge.conf \
    /etc/nginx/conf.d/sbox-websocket.conf /etc/nginx/conf.d/sbox-cloudflare.conf \
    "/etc/htpasswd.d/htpasswd.${MASTER}" \
    /etc/letsencrypt/renewal-hooks/deploy/sbox-deploy
  sbox_run rm -rf -- "${SBOX_NGINX_SSL}" /var/www/acme
  log "Let's Encrypt's certificate and account stay in /etc/letsencrypt (sudo certbot delete --cert-name <host>)."
else
  log "nginx is stopped. Its config, the password file and the certificates stay; --purge removes them."
fi
if [[ -d "${SBOX_WWW}" ]]; then
  log "Your web page files stay in ${SBOX_WWW} (sbox-pack never deletes them)."
fi
