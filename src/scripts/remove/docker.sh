#!/usr/bin/env bash
# remove/docker.sh — stop Docker Engine.
#
# sbox remove refuses while a Docker app is installed (they need docker), so
# no container of the project is left running here. This stops and disables
# docker and containerd and takes the master user out of group docker. The
# packages, images (/var/lib/docker) and ~/docker stay.
#
# --purge also deletes daemon.json, Docker's apt source and key,
# /usr/local/sbin/sbox-compose, /etc/sysctl.d/90-sbox-ipv6-ra.conf (IPv6
# router advertisements; the running value stays until a reboot), and
# ~/docker/docker-compose.yml and .env.
# App directories in ~/docker and /var/lib/docker still stay: remove them by
# hand (apt purge docker-ce containerd.io && rm -rf /var/lib/docker
# /var/lib/containerd) if you want the space back.
#
# Usage: docker.sh [--purge] [--dry-run]
# Exit codes: 0 ok, 1 error, 2 usage.

set -Eeuo pipefail

SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"

purge=0
for arg in "$@"; do
  case "${arg}" in
    --purge) purge=1 ;;
    --dry-run) export SBOX_DRY_RUN=1 ;;
    -h | --help)
      sed -n '2,/^# Exit codes/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *) usage_error "unknown argument: ${arg}" ;;
  esac
done

sbox_require_root "removing docker"
user=$(master_user)
dir=$(sbox_docker_dir)

sbox_systemctl disable --now docker.socket docker.service containerd.service
if id -nG "${user}" | tr ' ' '\n' | grep -qx docker; then
  sbox_run gpasswd -d "${user}" docker
fi
if ((purge)); then
  for f in "${dir}/docker-compose.yml" "${dir}/.env"; do
    [[ ! -L "${f}" ]] || die "refusing to delete ${f}: it is a symlink"
  done
  sbox_run rm -f -- /etc/docker/daemon.json /etc/apt/sources.list.d/sbox-docker.sources "${SBOX_DOCKER_DROPIN}" "${SBOX_IPV6_RA_CONF}" \
    /etc/apt/keyrings/docker.gpg /usr/local/sbin/sbox-compose \
    "${dir}/docker-compose.yml" "${dir}/.env"
  sbox_systemctl daemon-reload
fi
log "Docker stopped; ${user} left group docker.$( ((purge)) || printf ' Packages, images and ~/docker stay; --purge removes the sbox-pack config.')"
