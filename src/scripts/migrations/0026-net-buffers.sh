#!/usr/bin/env bash
# 0026-net-buffers.sh — socket buffers and fq on existing servers, as the
# base app now sets up (maintainer's wish 2026-12-06): installs
# /etc/sysctl.d/61-sbox-net-buffers.conf (buffer limits of 16 MB for TCP
# autotuning and SO_RCVBUF/SO_SNDBUF, queue discipline fq), applies it with
# `sysctl --system` (a later file of the user's still wins) and switches the
# default route's interface to fq at once. Connections that are open keep
# their buffers; new ones get the new limits. Containers take the host's
# values (net.core.* is global; tcp_rmem/tcp_wmem at their next start).
set -Eeuo pipefail
SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"
sbox_marker_installed base || exit 0
sbox_net_buffers
