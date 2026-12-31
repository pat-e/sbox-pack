#!/usr/bin/env bash
# 0055-docker-bridge-names.sh — the Docker networks' Linux interfaces get names
# (br-default, br-syncthing, ...) instead of br-<12 hex digits>: writes them
# into ~/docker/docker-compose.yml and re-creates the existing networks, so
# every running container restarts once (stopped ones stay stopped; app data
# is not touched). No-op without the docker app.

set -Eeuo pipefail

SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"

sbox_marker_installed docker || exit 0

bash "${SBOX_ROOT}/scripts/sbox-compose" install
sbox_docker_network_sync

{
  printf "Return to Docker's generated br-* bridge names:\n\n"
  printf '  # After Step 1, the earlier sbox-compose writes the file without bridge names:\n'
  printf '  sudo sbox-compose install\n'
  printf '  cd %q\n' "$(sbox_docker_dir)"
  printf '  docker compose ps --services --status running   # note these apps\n'
  printf '  docker compose stop\n'
  printf '  docker compose up --no-start --force-recreate   # re-creates the networks\n'
  printf '  docker compose start <the apps noted above>     # stopped apps stay stopped\n'
  printf '  sudo rm -f /var/lib/sbox-pack/migrations/0055-docker-bridge-names.sh\n'
} | sbox_rollback_add "Undo 0055-docker-bridge-names.sh (return to Docker's generated br-* bridge names)"
