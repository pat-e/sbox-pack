#!/usr/bin/env bash
# install/dashboard.sh — the dashboard at /panel.
#
# What it sets up:
#   - the system user sboxdash (no shell, no home, no login)
#   - vnstat (traffic statistics; vnstat.service collects them), with
#     /etc/vnstat.conf from sbox-pack (MaxBandwidth for links over 1 Gbit/s)
#   - sbox-docker-status.timer: a root job that writes the container list to
#     /run/sbox-pack/docker-status.json every 30 s (the dashboard never gets
#     the Docker socket)
#   - /etc/sbox-dash/config.toml and /etc/sudoers.d/sbox-dash, generated from
#     the installed apps (sbox_dash_refresh; re-generated after every
#     install/remove run): the service buttons and the exact command lines
#     sboxdash may run with sudo
#   - sbox-dash.service (dashboard/sbox_dash.py as sboxdash on 127.0.0.1:8333)
#   - sbox-container@.service: the container buttons (start, stop, restart of
#     an installed Docker app), a root oneshot per button press; installed by
#     sbox_dash_refresh
#   - nginx: /panel (basic auth), its login form /panel/login/ (static files
#     from dashboard/login/, the one part without a login) and the map in
#     conf.d/sbox-panel.conf that sends a browser without a login to the form
# The health data (RAID, SMART, disks, certificates, WireGuard, fail2ban) comes
# from sbox-health.timer of the base app.
#
# Usage: dashboard.sh [--dry-run]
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

sbox_require_root "the dashboard app"
[[ -f /etc/nginx/sites-available/sbox.conf ]] || die "the nginx app is not installed. Run: sudo sbox install nginx"
log "dashboard app: /panel."

pkg_install python3 sudo vnstat
if ! getent passwd sboxdash >/dev/null; then
  sbox_run useradd --system --user-group --no-create-home --home-dir /nonexistent \
    --shell /usr/sbin/nologin --comment "sbox-pack dashboard" sboxdash
fi
# vnstat.conf: MaxBandwidth above Debian's 1000 Mbit (why: in the file). The
# package started vnstatd already, so restart it to read the file.
sbox_install_file "${SBOX_ROOT}/vnstat/vnstat.conf" /etc/vnstat.conf 0644
sbox_systemctl enable vnstat.service
sbox_systemctl restart vnstat.service
iface=$(sbox_default_iface)
if [[ -n "${iface}" ]] && ! sbox_dry_run && command -v vnstat >/dev/null; then
  # vnstatd adds the interfaces it finds when its database is new; adding the
  # default route's interface here does not depend on that.
  vnstat --add -i "${iface}" >/dev/null 2>&1 || true
fi

for unit in sbox-docker-status.service sbox-docker-status.timer sbox-dash.service; do
  sbox_install_file "${SBOX_ROOT}/systemd/${unit}" "/etc/systemd/system/${unit}" 0644
done
sbox_systemctl daemon-reload
if ! sbox_dry_run; then
  install -d -m 0755 /run/sbox-pack
  "${SBOX_ROOT}/scripts/sbox-docker-status" || warn "sbox-docker-status failed; the timer tries again."
fi
SBOX_DASH_INSTALLING=1 sbox_dash_refresh
sbox_systemctl enable --now sbox-docker-status.timer
sbox_systemctl enable sbox-dash.service
sbox_systemctl restart sbox-dash.service

sbox_dash_nginx_install
sbox_note "dashboard app done: https://$(sbox_web_host)/panel/ (your web login)."
