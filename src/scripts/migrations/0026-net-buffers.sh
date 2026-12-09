#!/usr/bin/env bash
# 0026-net-buffers.sh — installs /etc/sysctl.d/61-sbox-net-buffers.conf (16 MB
# socket buffer ceilings and fq queueing) on existing servers, applies it via
# `sysctl --system`, and switches the default-route interface to fq immediately. Connections that are open keep
# their buffers; new ones get the new limits. Containers take the host's
# values (net.core.* is global; tcp_rmem/tcp_wmem at their next start).
set -Eeuo pipefail
SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"
sbox_marker_installed base || exit 0
sbox_net_buffers
