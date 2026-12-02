#!/usr/bin/env bash
# 0014-docker-ipv6.sh — IPv6 for the containers on servers that have a public
# IPv6 address (sbox_docker_ipv6_decide writes SBOX_DOCKER_IPV6 to sbox.conf;
# servers without IPv6 get "no" and nothing else changes). With "yes": keep
# the uplink's router advertisements (accept_ra=2) where it uses them, write
# enable_ipv6 into ~/docker/docker-compose.yml and re-create the Docker
# network, so every container restarts once (stopped ones stay stopped).
# No-op without the docker app.
set -Eeuo pipefail
SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"
sbox_marker_installed docker || exit 0
sbox_docker_ipv6_decide
sbox_ipv6_keep_ra
bash "${SBOX_ROOT}/scripts/sbox-compose" install
sbox_docker_network_sync
