#!/usr/bin/env bash
# 0034-authelia.sh — migrate existing servers from nginx HTTP Basic Auth to
# bare-metal Authelia (1FA mode by default; enable TOTP 2FA anytime with
# `sudo sbox authelia totp`).
#
# Preserves the existing master password without needing plaintext: reads the
# bcrypt digest from /etc/htpasswd.d/htpasswd.<master>, converts $2y$ to $2b$
# (identical bcrypt format accepted natively by Authelia), and writes
# /etc/authelia/users_database.yml. `sudo sbox passwd <master>` upgrades the
# hash to Argon2id on the next password change.
#
# No-op when the nginx app is not installed.

set -Eeuo pipefail

SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"

sbox_marker_installed nginx || exit 0

MASTER=$(master_user)
HOST=$(sbox_web_host)
HTFILE="/etc/htpasswd.d/htpasswd.${MASTER}"

log "Migration 0034: switching web authentication to bare-metal Authelia."

sbox_authelia_install_pkg
sbox_authelia_ensure_secrets

if [[ ! -f "${SBOX_AUTHELIA_USERS}" ]]; then
  [[ -f "${HTFILE}" ]] || die "${HTFILE} is missing; cannot migrate master web password to Authelia."
  ht_hash=$(awk -F: -v u="${MASTER}" '$1 == u { print $2; exit }' "${HTFILE}")
  [[ -n "${ht_hash}" ]] || die "user ${MASTER} not found in ${HTFILE}."
  if [[ "${ht_hash}" == \$2y\$* ]]; then
    ht_hash="\$2b\$${ht_hash#\$2y\$}"
  fi
  sbox_authelia_write_user_hash "${MASTER}" "${ht_hash}"
fi

sbox_authelia_render_config "${HOST}"
sbox_authelia_migrate_db
sbox_systemctl enable authelia.service
sbox_systemctl restart authelia.service

# Install Authelia nginx snippets and re-render the site.
for snippet in auth authelia-location; do
  sbox_install_file "${SBOX_ROOT}/nginx/snippets/${snippet}.conf" "/etc/nginx/snippets/${snippet}.conf" 0644
done
sbox_nginx_render_site "${HOST}"

# Dashboard: replace Basic Auth login form with Authelia session auth.
if sbox_marker_installed dashboard; then
  sbox_run rm -f /etc/nginx/apps/panel-login.conf /etc/nginx/apps/panel-logout.conf /etc/nginx/conf.d/sbox-panel.conf
  for f in panel.conf panel-redirect.conf; do
    sbox_install_file "${SBOX_ROOT}/nginx/apps/${f}" "/etc/nginx/apps/${f}" 0644
  done
fi

# rTorrent/ruTorrent: drop duplicate container Basic Auth on port 8080 while
# keeping rpc.htpasswd enabled for Sonarr/Prowlarr on rtorrent:8000/RPC2.
if sbox_marker_installed rtorrent; then
  rt_was_nonempty=0
  rt_pw="$(sbox_docker_dir)/rtorrent/passwd/rutorrent.htpasswd"
  if [[ -s "${rt_pw}" ]]; then
    rt_was_nonempty=1
  fi
  sbox_install_file "${SBOX_ROOT}/nginx/apps/rtorrent.conf" /etc/nginx/apps/rtorrent.conf 0644
  sbox_rtorrent_passwd_refresh
  if ((rt_was_nonempty)) && ! sbox_dry_run && command -v docker >/dev/null 2>&1 &&
    docker inspect -f '{{.State.Running}}' rtorrent 2>/dev/null | grep -qx true; then
    log "Restarting rtorrent container so it applies the empty rutorrent.htpasswd."
    sbox_docker_compose restart rtorrent || warn "could not restart rtorrent container; run: docker compose restart rtorrent"
  fi
fi

# fail2ban: install Authelia filter (sbox_finish refreshes jail.d/sbox.local).
if sbox_marker_installed fail2ban; then
  sbox_install_file "${SBOX_ROOT}/fail2ban/filter.d/authelia.conf" /etc/fail2ban/filter.d/authelia.conf 0644
fi

sbox_nginx_reload
sbox_note "Authelia is now active as the web login manager (https://${HOST}/authelia/, currently 1FA password-only). Enable TOTP 2FA (e.g. Bitwarden) anytime with: sudo sbox authelia totp"
