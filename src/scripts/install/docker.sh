#!/usr/bin/env bash
# install/docker.sh — the docker app: Docker Engine (docker-ce) from
# download.docker.com and the master user's Compose project in ~/docker.
# Every Docker app needs it; it is not a checklist row of its own.
#
# What it sets up, and who reads it:
#   - /etc/apt/keyrings/docker.gpg (only Docker's release key) and
#     /etc/apt/sources.list.d/sbox-docker.sources (apt)
#   - docker-ce, docker-ce-cli, containerd.io, docker-buildx-plugin,
#     docker-compose-plugin. Never Debian's docker.io or docker-compose (v1):
#     they conflict with docker-ce. (python3-docker, a client library that
#     the cli-tools app installs for glances, is fine.)
#   - /etc/docker/daemon.json (dockerd, at start): log rotation for every
#     container; ip-forward-no-drop, so the FORWARD policy stays ACCEPT and
#     WireGuard forwarding keeps working
#   - the master user in group docker, as in Docker's post-install guide:
#     docker and docker compose work without sudo. That group is
#     root-equivalent (docker/README.md). It applies from the next login.
#   - IPv6 for the containers when the server has a public IPv6 address
#     (SBOX_DOCKER_IPV6 in sbox.conf, decided once; unattended:
#     SBOX_DOCKER_IPV6=yes|no), plus /etc/sysctl.d/90-sbox-ipv6-ra.conf when
#     the uplink learns IPv6 from router advertisements (common.sh)
#   - ~/docker (0750, the master user's), with .env from docker/.env.example
#     (PUID, PGID, TZ; written once, then yours) and docker-compose.yml from
#     sbox-compose
#   - /usr/local/sbin/sbox-compose
#
# The time zone for the containers is asked for (unattended: SBOX_TZ,
# default the system's).
#
# Usage: docker.sh [--dry-run]
# Exit codes: 0 ok, 1 error, 2 usage.

set -Eeuo pipefail

SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"

case "${1:-}" in
  "") ;;
  --dry-run) export SBOX_DRY_RUN=1 ;;
  -h | --help)
    sed -n '2,/^# Exit codes/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
    exit 0
    ;;
  *) usage_error "unknown argument: $1" ;;
esac

DOCKER_FPR=9DC858229FC7DD38854AE2D88D81803C0EBFCD88
DOCKER_KEY_URL=https://download.docker.com/linux/debian/gpg
DOCKER_PACKAGES=(docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin)

sbox_require_root "the docker app"
sbox_read_os
[[ -n "${SBOX_OS_CODENAME}" ]] || die "no VERSION_CODENAME in /etc/os-release"
user=$(master_user)
group=$(id -gn "${user}")
home=$(sbox_master_home)
log "docker app: docker-ce from download.docker.com, ${user} in group docker, Compose project in ${home}/docker."

# Debian's engine packages would be swapped against docker-ce's by apt.
for pkg in docker.io docker-compose podman-docker; do
  if [[ "$(dpkg-query -W -f='${Status}' "${pkg}" 2>/dev/null || true)" == "install ok installed" ]]; then
    die "${pkg} is installed. sbox-pack uses docker-ce and changes nothing while Debian's ${pkg} is present."
  fi
done

# The time zone the containers use (TZ in ~/docker/.env).
system_tz() {
  local tz=""
  if command -v timedatectl >/dev/null 2>&1; then
    tz=$(timedatectl show -p Timezone --value 2>/dev/null || true)
  fi
  if [[ -z "${tz}" && -L /etc/localtime ]]; then
    tz=$(readlink /etc/localtime)
    tz=${tz#*zoneinfo/}
  fi
  printf '%s\n' "${tz:-Etc/UTC}"
}
tz=${SBOX_TZ:-$(system_tz)}
if ! sbox_noninteractive && [[ -z "${SBOX_TZ:-}" ]]; then
  ask tz "Time zone for the containers (TZ in ~/docker/.env), e.g. Europe/Berlin." "${tz}"
fi
[[ "${tz}" =~ ^[A-Za-z0-9_+-]+(/[A-Za-z0-9_+-]+)*$ && -f "/usr/share/zoneinfo/${tz}" ]] ||
  die "unknown time zone: ${tz} (see /usr/share/zoneinfo)"

# The repository, then the packages. daemon.json goes first, so dockerd's
# first start (by the package) already uses it.
sbox_install_keyring "${DOCKER_KEY_URL}" /etc/apt/keyrings/docker.gpg "${DOCKER_FPR}"
sbox_render_template "${SBOX_ROOT}/docker/docker.sources" /etc/apt/sources.list.d/sbox-docker.sources 0644 \
  "SUITE=${SBOX_OS_CODENAME}"
daemon_changed=0
if ! cmp -s "${SBOX_ROOT}/docker/daemon.json" /etc/docker/daemon.json 2>/dev/null; then
  daemon_changed=1
fi
sbox_install_file "${SBOX_ROOT}/docker/daemon.json" /etc/docker/daemon.json 0644
# Before the package starts dockerd: wait for an IPv4 DNS server at boot.
sbox_docker_wait_dns_install
sbox_pkg_update || die "apt-get update failed after adding Docker's repository."
pkg_install "${DOCKER_PACKAGES[@]}" || die "installing docker-ce failed."
# 7-Zip: sbox update saves ~/docker with it before the images are pulled.
pkg_install 7zip || die "installing 7zip failed."
sbox_systemctl enable --now containerd.service docker.service
if ((daemon_changed)) && sbox_systemd_running && ! sbox_dry_run; then
  # The package may have started dockerd before; it reads daemon.json only
  # at start.
  sbox_systemctl restart docker.service
fi

# docker without sudo for the master user (Docker's post-install guide).
if id -nG "${user}" | tr ' ' '\n' | grep -qx docker; then
  log "${user} is already in group docker."
else
  if ! sbox_dry_run; then
    getent group docker >/dev/null || die "group docker is missing; docker-ce should have created it."
  fi
  sbox_run usermod -aG docker "${user}"
  warn "${user} is now in group docker: docker works without sudo from the next login. That group is root-equivalent (a container can mount /), so protect this account like root."
  sbox_note "${user} is in group docker: docker works without sudo after logging in again. That group is root-equivalent, so protect this account like root."
fi

# The Compose project.
dir="${home}/docker"
sbox_master_dir "${dir}"
if [[ -e "${dir}/.env" || -L "${dir}/.env" ]]; then
  log "Keeping ${dir}/.env."
else
  sbox_render_template "${SBOX_ROOT}/docker/.env.example" "${dir}/.env" 0600 \
    "PUID=$(id -u "${user}")" "PGID=$(id -g "${user}")" "TZ=${tz}" "HOME=${home}" "HOSTNAME=$(sbox_container_hostname)"
  sbox_run chown "${user}:${group}" "${dir}/.env"
fi
sbox_run ln -sfn "${SBOX_ROOT}/scripts/sbox-compose" /usr/local/sbin/sbox-compose
sbox_docker_ipv6_decide
sbox_ipv6_keep_ra
bash "${SBOX_ROOT}/scripts/sbox-compose" install
sbox_docker_network_sync

sbox_note "docker app done. As ${user} (after logging in again): cd ~/docker && docker compose ps"
