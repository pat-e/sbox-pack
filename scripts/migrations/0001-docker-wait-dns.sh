#!/usr/bin/env bash
# 0001-docker-wait-dns.sh — servers installed before the docker app had it
# get the docker.service drop-in that waits for an IPv4 DNS server at boot
# (see scripts/sbox-wait-dns). It takes effect at the next Docker start;
# nothing is restarted now. No-op without the docker app.
set -Eeuo pipefail
SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"
sbox_marker_installed docker || exit 0
sbox_docker_wait_dns_install
log "Docker now waits for an IPv4 DNS server when it starts (next boot or Docker restart)."
