#!/usr/bin/env bash
# 0009-container-short-hostname.sh — containers get the server's short name
# (sbox-test, not sbox-test.example.com; maintainer's wish 2026-12-02).
# SBOX_HOSTNAME in ~/docker/.env is changed only while it still holds the
# full name sbox-pack wrote there (a name the user set stays). The update's
# next step, docker compose up -d, then recreates each container once with
# the new name; their data in ~/docker/<app> is untouched. An app that saved
# the old name keeps it (Syncthing's device name: Actions > Settings).
# No-op without the docker app.
set -Eeuo pipefail
SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"
sbox_marker_installed docker || exit 0
env_file=$(sbox_compose_env_file)
[[ -f "${env_file}" && ! -L "${env_file}" ]] || exit 0
cur=$(sbox_conf_get SBOX_HOSTNAME "${env_file}" 2>/dev/null || true)
short=$(sbox_container_hostname)
if [[ "${cur}" == *.* && "${cur%%.*}" == "${short}" && ! "${cur}" =~ ^[0-9.]+$ ]]; then
  sbox_conf_set SBOX_HOSTNAME "${short}" "${env_file}"
  sbox_note "Containers now carry the short host name ${short} (was ${cur}); each restarts once in this update. Syncthing keeps its device name until you change it (Actions > Settings > General)."
else
  log "Container host name ${cur:-unset} kept."
fi
