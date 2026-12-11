#!/usr/bin/env bash
# install/website.sh — optional isolated web server (lscr.io/linuxserver/nginx:
# nginx + PHP-FPM + SQLite) serving ~/website at https://<host>/.
#
# What it sets up:
#   - ~/website (site files, mounted at /www inside the container; seeded once
#     with index.html when ~/website is empty, never recreated on restart)
#   - ~/docker/website (container config, seeded once with default.conf)
#   - the container on 127.0.0.1:8088 (isolated Docker network "website")
#   - host nginx: installs /etc/nginx/snippets/website.conf and updates
#     sbox.conf's `location /` to proxy to the container (all installed app
#     paths like /panel/ and /sonarr/ still take precedence)
#
# Usage: website.sh [--dry-run]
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
    sed -n '2,/^# Exit codes/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
    exit 0
    ;;
  *) usage_error "unknown argument: $1" ;;
esac

sbox_require_root "installing website"
home=$(sbox_master_home)
dir=$(sbox_docker_dir)

sbox_master_dir "${home}/website"
if [[ ! -d "${home}/website" ]] || [[ -z "$(ls -A "${home}/website" 2>/dev/null)" ]]; then
  sbox_master_seed "${SBOX_ROOT}/docker/seed/website/index.html" "${home}/website/index.html" 0644
fi
sbox_master_dir "${dir}/website"
sbox_master_dir "${dir}/website/nginx"
sbox_master_dir "${dir}/website/nginx/site-confs"
sbox_master_seed "${SBOX_ROOT}/docker/seed/website/default.conf" "${dir}/website/nginx/site-confs/default.conf"
sbox_master_seed "${SBOX_ROOT}/docker/seed/website/browsing.conf" "${dir}/website/nginx/browsing.conf"

sbox_docker_app_install website "${home}/website"
sbox_install_file "${SBOX_ROOT}/nginx/snippets/website.conf" /etc/nginx/snippets/website.conf 0644
SBOX_WEBSITE_INSTALLING=1 sbox_nginx_render_site "$(sbox_web_host)"
sbox_nginx_reload

sbox_note "website app done: put HTML/PHP files in ~/website to serve them at https://$(sbox_web_host)/ (~/website/index.html is seeded once when empty; delete it to return 404 on /; installed app paths always win)."
