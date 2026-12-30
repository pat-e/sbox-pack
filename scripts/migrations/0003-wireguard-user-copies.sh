#!/usr/bin/env bash
# 0003-wireguard-user-copies.sh — the master user gets copies of the peers'
# client files in ~/.wireguard (0600, dir 0700, owned by the master), as new
# installs do since this release. The server key stays in /etc/wireguard.
# No-op without the wireguard app.
set -Eeuo pipefail
SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"
sbox_marker_installed wireguard || exit 0
bash "${SBOX_ROOT}/wireguard/sbox-wg-install.sh" peer sync
