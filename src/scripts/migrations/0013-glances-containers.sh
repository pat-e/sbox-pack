#!/usr/bin/env bash
# 0013-glances-containers.sh — glances shows the containers (CPU,
# memory and I/O per container): installs python3-docker and
# python3-dateutil, which its containers plugin needs, and the new
# /etc/glances/glances.conf with that plugin on (Debian's value). A
# hand-edited glances.conf is copied to the master's ~/backup first
# (sbox_install_file). No-op without the cli-tools app.
set -Eeuo pipefail
SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"
sbox_marker_installed cli-tools || exit 0
pkg_install --no-install-recommends python3-docker python3-dateutil
sbox_install_file "${SBOX_ROOT}/cli-tools/glances.conf" /etc/glances/glances.conf 0644
sbox_note "cli-tools: glances now lists the containers (CPU, memory and I/O each); run it as $(master_user) or with sudo."
