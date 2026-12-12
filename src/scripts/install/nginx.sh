#!/usr/bin/env bash
# install/nginx.sh — the nginx app: the web front door, bare-metal Authelia
# authentication (username + password + optional TOTP 2FA), and Let's Encrypt.
#
# What it sets up, and who reads it (details in docs/apps/nginx.md):
#   - Debian's nginx package, with one site: /etc/nginx/sites-available/sbox.conf
#     (port 80: ACME challenge and a redirect; 443: TLS, Authelia portal and
#     auth_request endpoint, every app's location from /etc/nginx/apps/, and
#     404 at / unless the optional website app is installed). Debian's default
#     site is disabled.
#   - snippets/{ssl-params,proxy,auth,authelia-location,acme-challenge}.conf
#     and conf.d/{sbox-websocket,sbox-cloudflare}.conf
#   - bare-metal authelia.service from apt.authelia.com (127.0.0.1:9091 under
#     /authelia): /etc/authelia/configuration.yml (0440 authelia:authelia),
#     /etc/authelia/users_database.yml (Argon2id hash of the master password),
#     and /var/lib/authelia/db.sqlite3 (encrypted TOTP store)
#   - /etc/htpasswd.d/htpasswd.<master> (0640 root:www-data): kept for
#     internal rTorrent XMLRPC (rpc.htpasswd) and password verification
#   - a self-signed placeholder certificate in /etc/nginx/ssl/<host>/, so
#     HTTPS works before Let's Encrypt
#   - letsencrypt/sbox-le-install.sh (interactive: asks first; unattended:
#     only when SBOX_LE_HOSTNAME is set). If it fails, nginx keeps the
#     placeholder and `sudo sbox install letsencrypt` tries again.
#   - optional immediate TOTP (2FA) enrollment via `sbox authelia totp`
#     (interactive: asks now vs later, default Yes; unattended: stays in
#     one_factor unless SBOX_AUTHELIA_TOTP=cli).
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
    sed -n '2,29p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
    exit 0
    ;;
  *) usage_error "unknown argument: $1" ;;
esac

sbox_require_root "the nginx app"
MASTER=$(master_user)
HOST=$(sbox_web_host)
sbox_hostname_ok "${HOST}" || die "the web host name '${HOST}' is not valid. Set SBOX_HOSTNAME in the answers file or fix the hostname."

log "nginx app: one site for ${HOST}, bare-metal Authelia auth for ${MASTER}, then Let's Encrypt."
pkg_install nginx apache2-utils openssl ca-certificates curl
sbox_authelia_install_pkg

for dir in /etc/nginx/apps /var/www/acme; do
  [[ -d "${dir}" ]] || sbox_run install -d -m 0755 "${dir}"
done
if [[ ! -d /etc/htpasswd.d ]]; then
  sbox_run install -d -m 0750 -o root -g www-data /etc/htpasswd.d
fi

for snippet in ssl-params proxy auth authelia-location acme-challenge; do
  sbox_install_file "${SBOX_ROOT}/nginx/snippets/${snippet}.conf" "/etc/nginx/snippets/${snippet}.conf" 0644
done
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

# Web login credentials: Authelia Argon2id users_database.yml + htpasswd copy
# (still used for rTorrent internal XMLRPC and password verification).
htfile="/etc/htpasswd.d/htpasswd.${MASTER}"
if sbox_dry_run; then
  log "Would write ${SBOX_AUTHELIA_USERS} (Argon2id) and ${htfile} (0640 root:www-data) with the master password."
else
  # pw is filled by ask_password through a nameref.
  # shellcheck disable=SC2034
  pw=""
  ask_password pw
  tmp=$(mktemp)
  printf '%s\n' "${pw}" | htpasswd -i -B -c "${tmp}" "${MASTER}" >/dev/null 2>&1 || {
    rm -f -- "${tmp}"
    pw=""
    die "htpasswd could not write the password file."
  }
  install -m 0640 -o root -g www-data "${tmp}" "${htfile}"
  rm -f -- "${tmp}"
  sbox_authelia_set_password "${MASTER}" pw
  pw=""
  sbox_note "Web login (every app behind nginx): ${MASTER} (https://${HOST}/authelia/, same password as the Linux account)."
fi

sbox_authelia_render_config "${HOST}"
sbox_authelia_migrate_db
sbox_systemctl enable authelia.service
sbox_systemctl restart authelia.service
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

# TOTP (2FA) setup after Let's Encrypt so the TOTP issuer and portal URL use
# the real domain when LE succeeded. Default Yes interactively; Later keeps
# one_factor and documents `sudo sbox authelia totp` in ~/step_by_step_guide.txt.
if sbox_dry_run; then
  log "Would ask whether to set up Authelia TOTP (2FA) now or later (default: now)."
elif sbox_noninteractive; then
  if [[ "${SBOX_AUTHELIA_TOTP:-skip}" == cli ]]; then
    bash "${SBOX_ROOT}/authelia/sbox-authelia" totp --method cli --no-verify
  else
    sbox_note "Authelia TOTP (2FA) is not enabled yet (one_factor mode). Enable anytime with: sudo sbox authelia totp"
  fi
else
  if [[ "$(sbox_authelia_policy)" != two_factor ]]; then
    if ask_yesno "Set up TOTP (2FA, e.g. Bitwarden / Authenticator app) for Authelia now?

Choose Yes (recommended) to enroll TOTP right away via Terminal or Browser.
Choose No to stay on username + password only for now — you can set up TOTP anytime later with: sudo sbox authelia totp"; then
      if ! bash "${SBOX_ROOT}/authelia/sbox-authelia" totp; then
        warn "TOTP setup did not complete; Authelia stays in one_factor mode. Run anytime: sudo sbox authelia totp"
      fi
    else
      sbox_note "Authelia TOTP (2FA) skipped for now (one_factor mode). Enable anytime with: sudo sbox authelia totp"
    fi
  fi
fi

sbox_note "nginx + Authelia app done: https://$(sbox_web_host)/ (portal: https://$(sbox_web_host)/authelia/)."
