#!/usr/bin/env bash
# 0022-vnstat-max-bandwidth.sh — /etc/vnstat.conf from sbox-pack on servers
# with the dashboard: MaxBandwidth 50000 instead of Debian's 1000. vnStat
# falls back to MaxBandwidth when it cannot read the link speed at start (a
# 10 Gbit card that is not up yet at boot), and then dropped every sample of
# a download faster than 1 Gbit/s, so the dashboard's hour rows showed 0 B.
# The restart applies it (vnstatd saves its data when it stops) and also
# reads the link speed again. No-op without the dashboard app.
set -Eeuo pipefail
SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"
sbox_marker_installed dashboard || exit 0
sbox_install_file "$(sbox_root)/vnstat/vnstat.conf" /etc/vnstat.conf 0644
sbox_systemctl restart vnstat.service
log "vnStat: counts downloads faster than 1 Gbit/s again (MaxBandwidth 50000 in /etc/vnstat.conf). Traffic it dropped before is not recovered."
