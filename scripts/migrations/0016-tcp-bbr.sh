#!/usr/bin/env bash
# 0016-tcp-bbr.sh — enables TCP BBR on existing servers: installs
# /etc/sysctl.d/60-sbox-tcp-bbr.conf and applies it unless overridden by a
# later sysctl file. Running containers keep their setting until restarted.
set -Eeuo pipefail
SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"
sbox_marker_installed base || exit 0
sbox_tcp_bbr
