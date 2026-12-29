#!/usr/bin/env bash
# sbox-le-install.sh — a Let's Encrypt certificate for the sbox-pack website.
#
# Run by the nginx app, and again at any time with: sudo sbox install letsencrypt
# (no marker: it can be re-run, e.g. for another host name).
#
# The secondary web host name (SBOX_WEB_ALIAS, sudo sbox hostname alias) is
# added to the same certificate as a second name (SAN). The certificate's
# name, lineage and folder stay the host's.
#
# Steps:
#   1. host name (default: the current web host), the alias and an optional
#      email
#   2. pre-flight: a public DNS name that resolves (a warning when it does
#      not point at this machine's addresses: NAT is possible; an alias may
#      well point at a CDN or proxy, so that is only reported); nginx serves
#      /.well-known/acme-challenge/ from /var/www/acme for each name
#   3. Debian's certbot package; the deploy hook into
#      /etc/letsencrypt/renewal-hooks/deploy/sbox-deploy
#   4. a staging dry run first (no rate limits), then the real certificate:
#      certbot certonly --webroot -w /var/www/acme --key-type ecdsa
#   5. the deploy hook once (certbot runs it by itself only on renewals): it
#      copies the certificate to /etc/nginx/ssl/<host>/ and reloads nginx
#   6. the site switched to that host (server_name, certificate paths)
#   7. certbot.timer (Debian's, twice a day) and a `certbot renew --dry-run`
#
# Unattended: SBOX_LE_HOSTNAME (required), SBOX_LE_EMAIL (optional),
# SBOX_LE_STAGING=1 (the staging CA's untrusted certificate, for test VMs).
# --hostname HOST and --email ADDR give the same values on the command line
# (sudo sbox hostname set --letsencrypt passes them): the host is then not
# asked for; the email still is in a terminal when neither gives one, unless
# HOST already has a Let's Encrypt certificate (the account exists).
# --alias HOST names the secondary name to cover, --no-alias leaves it out of
# the certificate; without either it is SBOX_WEB_ALIAS, when that is a public
# name.
#
# Usage: sbox-le-install.sh [--hostname HOST] [--email ADDR]
#                           [--alias HOST | --no-alias] [--dry-run]
#        sbox-le-install.sh --status | --test
# Exit codes: 0 ok, 1 error, 2 usage.

set -Eeuo pipefail

SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"

WEBROOT=/var/www/acme
HOOK=/etc/letsencrypt/renewal-hooks/deploy/sbox-deploy

status() {
  local cert
  shopt -s nullglob
  for cert in "${SBOX_NGINX_SSL}"/*/fullchain.pem; do
    printf '%s\n' "${cert%/fullchain.pem}:"
    openssl x509 -noout -subject -issuer -enddate -in "${cert}" | sed 's/^/  /'
  done
  shopt -u nullglob
  if command -v certbot >/dev/null 2>&1; then
    certbot certificates 2>/dev/null | sed -n '/Certificate Name/,/Private Key Path/p'
  fi
  if sbox_systemd_running; then
    systemctl list-timers --no-pager certbot.timer || true
  fi
}

arg_host="" arg_email="" arg_alias="" no_alias=0
case "${1:-}" in
  --status)
    [[ $# -eq 1 ]] || usage_error "--status takes no other arguments"
    status
    exit 0
    ;;
  --test)
    [[ $# -eq 1 ]] || usage_error "--test takes no other arguments"
    sbox_require_root "certbot renew --dry-run"
    exec certbot renew --dry-run
    ;;
esac
while (($#)); do
  case "$1" in
    --dry-run) export SBOX_DRY_RUN=1 ;;
    --hostname)
      [[ $# -ge 2 && -n "$2" ]] || usage_error "--hostname needs a host name"
      arg_host=$2
      shift
      ;;
    --email)
      [[ $# -ge 2 && -n "$2" ]] || usage_error "--email needs an address"
      arg_email=$2
      shift
      ;;
    --alias)
      [[ $# -ge 2 && -n "$2" ]] || usage_error "--alias needs a host name"
      ((no_alias == 0)) || usage_error "--alias and --no-alias exclude each other"
      arg_alias=$2
      shift
      ;;
    --no-alias)
      [[ -z "${arg_alias}" ]] || usage_error "--alias and --no-alias exclude each other"
      no_alias=1
      ;;
    -h | --help)
      sed -n '2,/^# Exit codes/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *) usage_error "unknown argument: $1" ;;
  esac
  shift
done

sbox_require_root "Let's Encrypt"
[[ -f "${SBOX_NGINX_DIR}/sites-available/sbox.conf" ]] || die "the nginx app is not installed. Run: sudo sbox install nginx"

# --- 1. host and email ------------------------------------------------------
current=$(sbox_web_host)
email=${arg_email:-${SBOX_LE_EMAIL:-}}
if [[ -n "${arg_host}" ]]; then
  host=${arg_host}
  # A certificate for this host already exists, so the ACME account does too:
  # no email prompt (it would stop sudo sbox hostname alias for nothing).
  if ! sbox_noninteractive && [[ -z "${email}" ]] && ! sbox_letsencrypt_installed "${arg_host,,}"; then
    ask email "Email for Let's Encrypt (optional; it only receives account notices). Leave empty for none." "${email}"
  fi
elif sbox_noninteractive; then
  [[ -n "${SBOX_LE_HOSTNAME:-}" ]] || die "non-interactive mode needs SBOX_LE_HOSTNAME."
  host=${SBOX_LE_HOSTNAME}
else
  host=${SBOX_LE_HOSTNAME:-${current}}
  ask host "Host name for the certificate. Its DNS A/AAAA record must point at this server." "${host}"
  if [[ -z "${arg_email}" ]]; then
    ask email "Email for Let's Encrypt (optional; it only receives account notices). Leave empty for none." "${email}"
  fi
fi
sbox_public_hostname_ok "${host}" || die "${host} is not a public DNS name (it needs a dot and a real top-level domain; an IP address does not work)."
if [[ -n "${email}" && ! "${email}" =~ ^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$ ]]; then
  die "${email} does not look like an email address."
fi
host=${host,,}

web_alias=""
if ((no_alias == 0)); then
  if [[ -n "${arg_alias}" ]]; then
    web_alias=${arg_alias,,}
  else
    web_alias=$(sbox_web_alias "${host}")
    if [[ -n "${web_alias}" ]] && ! sbox_public_hostname_ok "${web_alias}"; then
      log "The secondary web hostname ${web_alias} is not a public DNS name, so the certificate is for ${host} only."
      web_alias=""
    fi
  fi
fi
if [[ -n "${web_alias}" ]]; then
  sbox_public_hostname_ok "${web_alias}" || die "${web_alias} is not a public DNS name (it needs a dot and a real top-level domain; an IP address does not work)."
  if sbox_authelia_domains_overlap "${web_alias}" "${host}"; then
    die "the secondary name ${web_alias} must not be ${host}, a parent or a subdomain of it."
  fi
fi

# --- 2. pre-flight -----------------------------------------------------------
mapfile -t resolved < <(getent ahosts "${host}" | awk '{ print $1 }' | sort -u)
((${#resolved[@]} > 0)) || die "${host} does not resolve in DNS. Create its A (and AAAA) record first. Nothing was changed."
mapfile -t local_addrs < <(ip -o addr show scope global 2>/dev/null | awk '{ split($4, a, "/"); print a[1] }')
# 0 when one of the given addresses is one of this machine's.
points_here() {
  local addr mine
  for addr in "$@"; do
    for mine in "${local_addrs[@]+"${local_addrs[@]}"}"; do
      if [[ "${addr}" == "${mine}" ]]; then
        return 0
      fi
    done
  done
  return 1
}
if ! points_here "${resolved[@]}"; then
  warn "${host} resolves to ${resolved[*]}, which is not an address of this machine. That is fine behind NAT; otherwise Let's Encrypt will not reach this server."
  if ! sbox_noninteractive && ! ask_yesno "${host} resolves to ${resolved[*]}, not to an address of this machine. Continue anyway (e.g. behind NAT)?"; then
    die "cancelled. Nothing was changed."
  fi
fi

if [[ -n "${web_alias}" ]]; then
  mapfile -t alias_resolved < <(getent ahosts "${web_alias}" | awk '{ print $1 }' | sort -u)
  ((${#alias_resolved[@]} > 0)) || die "${web_alias} does not resolve in DNS. Create its record first. Nothing was changed."
  # No question here: behind a CDN or proxy (e.g. Cloudflare) the alias
  # resolves to the proxy, which passes the challenge on.
  if ! points_here "${alias_resolved[@]}"; then
    warn "${web_alias} resolves to ${alias_resolved[*]}, which is not an address of this machine. That is expected behind a CDN or proxy (and NAT)."
  fi
fi

if sbox_dry_run; then
  log "Would install certbot and the deploy hook, run a staging dry run, then request an ECDSA certificate for ${host}${web_alias:+ and ${web_alias}} (webroot ${WEBROOT}), copy it to ${SBOX_NGINX_SSL}/${host}/ and switch the site to ${host}."
  exit 0
fi

token="sbox-check-$(head -c 12 /dev/urandom | od -An -tx1 | tr -d ' \n')"
install -d -m 0755 "${WEBROOT}/.well-known/acme-challenge"
printf '%s\n' "${token}" >"${WEBROOT}/.well-known/acme-challenge/${token}"
unserved=""
for name in "${host}" ${web_alias:+"${web_alias}"}; do
  got=$(curl -fsS --max-time 10 -H "Host: ${name}" "http://127.0.0.1/.well-known/acme-challenge/${token}" 2>&1) || got=""
  if [[ "${got}" != "${token}" ]]; then
    unserved=${name}
    break
  fi
done
rm -f -- "${WEBROOT}/.well-known/acme-challenge/${token}"
[[ -z "${unserved}" ]] || die "nginx does not serve /.well-known/acme-challenge/ on port 80 for ${unserved}. Is nginx running (sudo systemctl status nginx)? Nothing was changed."

# --- 3. certbot and the hook -------------------------------------------------
pkg_install certbot
sbox_install_file "${SBOX_ROOT}/letsencrypt/sbox-deploy" "${HOOK}" 0755

certbot_args=(certonly --webroot -w "${WEBROOT}" -d "${host}" --cert-name "${host}"
  --key-type ecdsa --non-interactive --agree-tos --keep-until-expiring)
# A second name in the same certificate. With --cert-name, certbot replaces
# the certificate when the set of names differs from the current one.
if [[ -n "${web_alias}" ]]; then
  certbot_args+=(-d "${web_alias}")
fi
if [[ -n "${email}" ]]; then
  certbot_args+=(-m "${email}")
else
  certbot_args+=(--register-unsafely-without-email)
fi
if [[ "${SBOX_LE_STAGING:-0}" == 1 ]]; then
  certbot_args+=(--test-cert)
  warn "SBOX_LE_STAGING=1: the certificate comes from Let's Encrypt's staging CA, which browsers do not trust. For test machines only."
fi

# --- 4. staging dry run, then the real one ------------------------------------
log "Staging dry run (Let's Encrypt's test CA; it does not count against the rate limits)."
if ! certbot "${certbot_args[@]}" --dry-run; then
  die "the staging dry run failed, so no real certificate was requested. The reason is above; the full log is /var/log/letsencrypt/letsencrypt.log."
fi
log "Requesting the certificate for ${host}${web_alias:+ and ${web_alias}}."
certbot "${certbot_args[@]}" || die "certbot could not get the certificate; see /var/log/letsencrypt/letsencrypt.log."

# --- 5. first deploy, 6. site -------------------------------------------------
RENEWED_LINEAGE="/etc/letsencrypt/live/${host}" RENEWED_DOMAINS="${host}${web_alias:+ ${web_alias}}" "${HOOK}"
if [[ "${host}" != "${current}" ]]; then
  log "Switching the site from ${current} to ${host}."
fi
sbox_nginx_render_site "${host}"
sbox_conf_set SBOX_WEB_HOST "${host}"
# Authelia's cookie domain and portal URL must match the web host.
if [[ -f "${SBOX_AUTHELIA_CONF}" ]]; then
  sbox_authelia_render_config "${host}"
  sbox_systemctl restart authelia.service
fi
# The dashboard accepts POSTs only from the web host.
sbox_dash_refresh
sbox_nginx_reload
# The OpenID Connect settings of SFTPGo and qui name the host and trust its
# certificate (the system CAs now cover Let's Encrypt, so the placeholder drops
# out of their bundles): rewrite them and restart both on the new host, after
# nginx serves the new certificate (they fetch Authelia's discovery document at
# start). A stopped one stays stopped. The guide loses its "switch to a real
# certificate" step.
oidc_apps=0
for app in sftpgo qui; do
  sbox_marker_installed "${app}" || continue
  oidc_apps=1
  if "sbox_${app}_oidc_refresh" "${host}"; then
    if [[ "$(docker inspect -f '{{.State.Running}}' "${app}" 2>/dev/null || true)" == true ]]; then
      sbox_compose up -d --no-deps --force-recreate "${app}"
    else
      sbox_compose up --no-start --no-deps --force-recreate "${app}"
    fi
  fi
done
((oidc_apps == 0)) || sbox_guide_write
# vsftpd names the same certificate; it reads it only at start.
if sbox_marker_installed vsftpd; then
  sbox_vsftpd_render "${host}"
  sbox_systemctl restart vsftpd.service
fi
# The placeholder made for an earlier host name is no longer used.
sbox_nginx_drop_placeholders

# --- 7. renewal ---------------------------------------------------------------
sbox_systemctl enable --now certbot.timer
log "Checking that renewal works (certbot renew --dry-run against the staging CA)."
certbot renew --dry-run --cert-name "${host}" >/dev/null 2>&1 || warn "certbot renew --dry-run failed; look at /var/log/letsencrypt/letsencrypt.log. The current certificate is in place."

expires=$(openssl x509 -noout -enddate -in "${SBOX_NGINX_SSL}/${host}/fullchain.pem" | cut -d= -f2)
log "Certificate for ${host}${web_alias:+ and ${web_alias}} installed; it expires ${expires}. certbot.timer renews it when a third of its lifetime is left (about 30 days for a 90-day certificate), and the deploy hook reloads nginx and restarts vsftpd."
log "Status any time: sudo /opt/sbox-pack/letsencrypt/sbox-le-install.sh --status"
