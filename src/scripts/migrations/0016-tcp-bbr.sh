#!/usr/bin/env bash
# 0016-tcp-bbr.sh — TCP congestion control BBR on existing servers, as the
# base app now sets up (maintainer's decision 2026-12-03): installs
# /etc/sysctl.d/60-sbox-tcp-bbr.conf and switches the running value, unless
# a file of the user's that sorts later says otherwise. Running containers
# keep their setting until their next start (the note says so).
set -Eeuo pipefail
SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"
sbox_marker_installed base || exit 0
sbox_tcp_bbr
