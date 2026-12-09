#!/usr/bin/env bash
# install/nginx.sh — the nginx app: the web front door, basic auth, and
# Let's Encrypt.
#
# What it sets up, and who reads it (details in docs/apps/nginx.md):
#   - Debian's nginx package, with one site: /etc/nginx/sites-available/sbox.conf
#     (port 80: ACME challenge and a redirect; 443: TLS and every app's
#     location from /etc/nginx/apps/). Debian's default site is disabled.
#   - /srv/www (master:www-data, 2750, empty): your own web page at
#     https://<host>/, public; empty means 404 (docs/website.md)
#   - snippets/{ssl-params,proxy,auth,acme-challenge}.conf and
#     conf.d/{sbox-websocket,sbox-cloudflare}.conf
#   - /etc/htpasswd.d/htpasswd.<master> (0640 root:www-data): the master
#     user with the same password as the login, written with htpasswd -i
#     (bcrypt) from stdin. During install.sh the password is the copy stage 2
#     holds; later (sudo sbox install nginx) it is asked for.
#   - a self-signed placeholder certificate in /etc/nginx/ssl/<host>/, so
#     HTTPS works before Let's Encrypt
#   - then letsencrypt/sbox-le-install.sh (interactive: asks first;
#     unattended: only when SBOX_LE_HOSTNAME is set). If it fails, nginx keeps
#     the placeholder and `sudo sbox install letsencrypt` tries again.
#
# Usage: nginx.sh [--dry-run]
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
    sed -n '2,24p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
    exit 0
    ;;
  *) usage_error "unknown argument: $1" ;;
esac

sbox_require_root "the nginx app"
MASTER=$(master_user)
HOST=$(sbox_web_host)
sbox_hostname_ok "${HOST}" || die "the web host name '${HOST}' is not valid. Set SBOX_HOSTNAME in the answers file or fix the hostname."

log "nginx app: one site for ${HOST}, basic auth for ${MASTER}, then Let's Encrypt."
pkg_install nginx apache2-utils openssl ca-certificates curl

for dir in /etc/nginx/apps /var/www/acme; do
  [[ -d "${dir}" ]] || sbox_run install -d -m 0755 "${dir}"
done
if [[ ! -d /etc/htpasswd.d ]]; then
  sbox_run install -d -m 0750 -o root -g www-data /etc/htpasswd.d
fi

for snippet in ssl-params proxy acme-challenge; do
  sbox_install_file "${SBOX_ROOT}/nginx/snippets/${snippet}.conf" "/etc/nginx/snippets/${snippet}.conf" 0644
done
sbox_render_template "${SBOX_ROOT}/nginx/snippets/auth.conf" /etc/nginx/snippets/auth.conf 0644 "MASTER=${MASTER}"
sbox_install_file "${SBOX_ROOT}/nginx/conf.d/sbox-websocket.conf" /etc/nginx/conf.d/sbox-websocket.conf 0644
sbox_install_file "${SBOX_ROOT}/nginx/conf.d/sbox-cloudflare.conf" /etc/nginx/conf.d/sbox-cloudflare.conf 0644

sbox_nginx_selfsigned "${HOST}"
sbox_nginx_render_site "${HOST}"
if [[ -L /etc/nginx/sites-enabled/default ]]; then
  log "Disabling Debian's default site (its file stays in /etc/nginx/sites-available/)."
  sbox_run rm -f /etc/nginx/sites-enabled/default
fi
if ! sbox_dry_run; then
  sbox_conf_set SBOX_WEB_HOST "${HOST}"
fi

# Basic auth: the master user's login password, via stdin only.
htfile="/etc/htpasswd.d/htpasswd.${MASTER}"
if sbox_dry_run; then
  log "Would write ${htfile} (0640 root:www-data) with the master password."
else
  # pw is filled by ask_password through a nameref.
  # shellcheck disable=SC2034
  pw=""
  ask_password pw
  tmp=$(mktemp)
  printf '%s\n' "${pw}" | htpasswd -i -B -c "${tmp}" "${MASTER}" >/dev/null 2>&1 || {
    rm -f -- "${tmp}"
    die "htpasswd could not write the password file."
  }
  pw=""
  install -m 0640 -o root -g www-data "${tmp}" "${htfile}"
  rm -f -- "${tmp}"
  sbox_note "Web login (every app behind nginx): ${MASTER} with the same password as the Linux account."
fi

sbox_nginx_reload

# Let's Encrypt. A failure here leaves a working nginx with the placeholder.
le_run=0
if sbox_noninteractive; then
  if [[ -n "${SBOX_LE_HOSTNAME:-}" ]]; then
    le_run=1
  else
    sbox_note "No Let's Encrypt certificate yet: browsers warn about the self-signed one. Get one with: sudo sbox install letsencrypt"
  fi
elif ! sbox_dry_run; then
  if ask_yesno "Get a Let's Encrypt certificate now?

The host name must already point at this server in DNS, and port 80 must be reachable from the internet. If not, choose No; run sudo sbox install letsencrypt later."; then
    le_run=1
  else
    sbox_note "No Let's Encrypt certificate yet: browsers warn about the self-signed one. Get one with: sudo sbox install letsencrypt"
  fi
fi
if ((le_run)); then
  if ! bash "${SBOX_ROOT}/letsencrypt/sbox-le-install.sh"; then
    warn "Let's Encrypt did not finish. nginx keeps the self-signed certificate. Fix the cause shown above and run: sudo sbox install letsencrypt"
  fi
fi

sbox_note "nginx app done: https://$(sbox_web_host)/ (apps appear under their own paths as you install them)."
