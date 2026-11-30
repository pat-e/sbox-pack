#!/usr/bin/env bash
# install/rtorrent.sh — the rtorrent app: rTorrent built from the newest
# release of github.com/rakshasa/rtorrent, and ruTorrent from the newest
# release of github.com/Novik/ruTorrent, behind nginx at /rutorrent/.
# Debian 13's rtorrent package is 0.9.8 and there is no ruTorrent package.
#
# What it sets up, and who reads it:
#   - /usr/local/bin/rtorrent (libtorrent linked statically); the release
#     tarballs are checked against GitHub's SHA-256 digests (lib/rtorrent.sh)
#   - rtorrent@<master>.socket + .service (systemd): the SCGI socket
#     /run/rtorrent/<master>.sock (<master>:www-data 0660) and rTorrent as a
#     plain daemon of the master user, started at boot
#   - ~/.rtorrent.rc from rtorrent/rtorrent.rc, only if there is none:
#     downloads in ~/torrents/rtorrent, session ~/.sessions, watch dir
#     ~/rwatch, peers on SBOX_RTORRENT_PORTS (default 4196-5696, which the
#     firewall opens)
#   - /srv/rutorrent (release tree) with conf/config.local.php, profiles in
#     /var/lib/rutorrent; php-fpm (Debian's PHP, version detected)
#   - ACLs: www-data may pass through the home and read ~/torrents (ruTorrent's
#     save-path dialog, mediainfo, screenshots), nothing else in the home
#   - nginx: /rutorrent/ (basic auth, PHP) and = /<master> (rTorrent's XMLRPC,
#     basic auth; for Sonarr's rTorrent client)
#
# Pin a version with SBOX_RTORRENT_TAG=vX.Y.Z / SBOX_RUTORRENT_TAG=vX.Y.Z.
# Later updates: sudo sbox update rtorrent (scripts/update/rtorrent.sh).
#
# Usage: rtorrent.sh [--dry-run]
# Exit codes: 0 ok, 1 error, 2 usage.

set -Eeuo pipefail

SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"
# shellcheck source=scripts/lib/rtorrent.sh
source "${SBOX_ROOT}/scripts/lib/rtorrent.sh"

case "${1:-}" in
  "") ;;
  --dry-run) export SBOX_DRY_RUN=1 ;;
  -h | --help)
    sed -n '2,/^# Exit codes/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
    exit 0
    ;;
  *) usage_error "unknown argument: $1" ;;
esac

sbox_require_root "the rtorrent app"
user=$(master_user)
group=$(id -gn "${user}")
home=$(sbox_master_home)
ports=$(sbox_conf_get SBOX_RTORRENT_PORTS 2>/dev/null || true)
ports=${ports:-4196-5696}
[[ "${ports}" =~ ^[0-9]+-[0-9]+$ ]] || die "SBOX_RTORRENT_PORTS must be a range like 4196-5696, not ${ports}"
log "rtorrent app: rTorrent and ruTorrent from their GitHub releases, for ${user}."

pkg_install "${SBOX_RT_BUILD_DEPS[@]}" python3 acl \
  php-fpm php-cli php-curl php-mbstring php-xml php-zip \
  curl gzip unzip 7zip mediainfo ffmpeg

rt_tag=${SBOX_RTORRENT_TAG:-$(sbox_rt_latest_tag rakshasa/rtorrent)}
ru_tag=${SBOX_RUTORRENT_TAG:-$(sbox_rt_latest_tag Novik/ruTorrent)}
sbox_rt_tag_ok "${rt_tag}" || die "SBOX_RTORRENT_TAG must look like vX.Y.Z"
sbox_rt_tag_ok "${ru_tag}" || die "SBOX_RUTORRENT_TAG must look like vX.Y.Z"
log "rTorrent ${rt_tag}, ruTorrent ${ru_tag}."

if [[ -x "${SBOX_RT_BIN}" && "$(sbox_rt_installed_tag RTORRENT)" == "${rt_tag}" ]]; then
  log "rTorrent ${rt_tag} is already installed."
else
  sbox_rt_install "${rt_tag}"
fi

# ruTorrent: the release tree with sbox-pack's config.local.php.
if sbox_dry_run && ! command -v php >/dev/null 2>&1; then
  php_version=X.Y
else
  php_version=$(sbox_php_fpm_version)
fi
php_sock="/run/php/php${php_version}-fpm.sock"
local_conf=$(mktemp)
sbox_ru_render_local_conf "${local_conf}"
if [[ -d "${SBOX_RU_DIR}" && "$(sbox_rt_installed_tag RUTORRENT)" == "${ru_tag}" ]]; then
  log "ruTorrent ${ru_tag} is already installed."
  if ! cmp -s "${local_conf}" "${SBOX_RU_DIR}/conf/config.local.php"; then
    sbox_run install -m 0640 -o root -g www-data "${local_conf}" "${SBOX_RU_DIR}/conf/config.local.php"
  fi
else
  sbox_ru_install "${ru_tag}" "${local_conf}"
fi
rm -f -- "${local_conf}"
sbox_run install -d -m 0770 -o www-data -g www-data "${SBOX_RU_PROFILES}" "${SBOX_RU_PROFILES}/tmp"

# The master's directories, and www-data's narrow view into them.
for d in "${home}/torrents" "${home}/torrents/rtorrent" "${home}/.sessions" "${home}/rwatch" \
  "${home}/.local" "${home}/.local/share" "${home}/.local/share/rtorrent"; do
  sbox_master_dir "${d}"
done
sbox_run setfacl -m u:www-data:--x "${home}"
sbox_run setfacl -R -m u:www-data:rX,d:u:www-data:rX "${home}/torrents"

# ~/.rtorrent.rc: written once, then the user's.
rc="${home}/.rtorrent.rc"
if [[ -e "${rc}" || -L "${rc}" ]]; then
  log "Keeping ${rc}."
  grep -q '^[[:space:]]*network.scgi.open_systemd' "${rc}" ||
    warn "${rc} has no 'network.scgi.open_systemd =' line, so ruTorrent cannot reach rTorrent. Compare it with ${SBOX_ROOT}/rtorrent/rtorrent.rc."
else
  sbox_render_template "${SBOX_ROOT}/rtorrent/rtorrent.rc" "${rc}" 0644 \
    "MASTER=${user}" "HOME=${home}" "PORTS=${ports}"
  sbox_run chown "${user}:${group}" "${rc}"
fi

# systemd units.
sbox_install_file "${SBOX_ROOT}/systemd/rtorrent@.socket" /etc/systemd/system/rtorrent@.socket 0644
sbox_install_file "${SBOX_ROOT}/systemd/rtorrent@.service" /etc/systemd/system/rtorrent@.service 0644
sbox_systemctl daemon-reload
sbox_systemctl enable --now "php${php_version}-fpm.service"
sbox_systemctl enable --now "rtorrent@${user}.socket"
sbox_systemctl enable "rtorrent@${user}.service"
sbox_systemctl restart "rtorrent@${user}.service"

# nginx.
sbox_render_template "${SBOX_ROOT}/nginx/apps/rutorrent.conf" /etc/nginx/apps/rutorrent.conf 0644 "PHP_SOCK=${php_sock}"
sbox_render_template "${SBOX_ROOT}/nginx/apps/rtorrent-scgi.conf" /etc/nginx/apps/rtorrent-scgi.conf 0644 "MASTER=${user}"
sbox_nginx_reload

# ruTorrent's own check: PHP, the programs its plugins use, and the
# connection to rTorrent through the socket.
if sbox_systemd_running && ! sbox_dry_run; then
  if (cd "${SBOX_RU_DIR}" && runuser -u www-data -- php env_check.php) >/tmp/sbox-rutorrent-check.$$ 2>&1; then
    log "ruTorrent's env_check.php passed."
  else
    warn "ruTorrent's env_check.php reports a problem:"
    cat "/tmp/sbox-rutorrent-check.$$" >&2
  fi
  rm -f "/tmp/sbox-rutorrent-check.$$"
fi

host=$(sbox_web_host)
log "rtorrent app done: https://${host}/rutorrent/ (rTorrent ${rt_tag}, ruTorrent ${ru_tag})."
log "Sonarr's rTorrent client: host ${host}, port 443, Use SSL, URL path ${user}, your login. Newer releases: sudo sbox update rtorrent"
