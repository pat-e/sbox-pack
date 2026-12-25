#!/usr/bin/env bash
# update-docker.sh — new images for the master user's ~/docker project.
#
# Re-renders docker-compose.yml (sbox-compose install), then asks the image
# servers which enabled apps (COMPOSE_PROFILES) have a new image (a digest
# check, nothing downloaded) and pulls only those. Per app: only an app with
# a new image is stopped, saved as ~/backup/docker/<app>-before-update.7z
# and started on the new image (sbox_docker_update_apps); containers whose
# settings changed are recreated, the rest keep running. An app you stopped
# is never started: its container is recreated on the new image (saved
# first) or the changed settings, and stays stopped. Removes containers
# no longer in the file and deletes dangling images. A pull the image
# server refuses is tried twice more (20 s, 60 s); then the apps whose image
# arrived are updated and the run ends with an error.
# With app names, only those apps are checked, pulled and updated.
# --check only shows which apps have a new image and changes nothing.
# sbox update runs it (sbox update <app>, sbox update --check too); by hand:
# sudo update-docker.sh. Compose runs as the master user.
#
# Usage: update-docker.sh [--check] [--dry-run] [app...]
# Exit codes: 0 ok, 1 error, 2 usage.

set -Eeuo pipefail

script_path=$(readlink -f "${BASH_SOURCE[0]}")
SBOX_ROOT="${SBOX_ROOT:-$(cd "$(dirname "${script_path}")/.." && pwd)}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"

check=0
apps=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) export SBOX_DRY_RUN=1 ;;
    --check) check=1 ;;
    -h | --help)
      sed -n '2,/^# Exit codes/p' "${script_path}" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    -*) usage_error "unknown argument: $1" ;;
    *)
      [[ "$1" =~ ^[a-z0-9][a-z0-9-]{0,31}$ ]] || usage_error "not an app name: $1"
      apps+=("$1")
      ;;
  esac
  shift
done

sbox_require_root "update-docker.sh"
if ((check || ${#apps[@]})); then
  _sbox_compose_config_prime
fi
if ((${#apps[@]})); then
  enabled=" $(_sbox_compose_images | cut -d' ' -f1 | tr '\n' ' ') "
  for app in "${apps[@]}"; do
    [[ "${enabled}" == *" ${app} "* ]] || die "${app} is not an enabled Docker app (sbox list shows the installed apps)."
  done
fi
if ((check)); then
  # The compose file as it is: --check changes nothing, not even that.
  sbox_docker_check_report "${apps[@]}"
  exit 0
fi
sbox_ipv6_keep_ra
bash "${SBOX_ROOT}/scripts/sbox-compose" install
_sbox_compose_config_cache_clear
# SBOX_DOCKER_IPV6 changed (migration 0014, or by hand): switch the network
# before the per-app update, which recreates single containers only.
sbox_docker_network_sync
_sbox_compose_config_prime
# Containers whose app moved to another network (docs/apps/network.md) are
# re-created on it; unused networks go.
sbox_docker_networks_apply
if [[ -z "$(sbox_compose_profiles_get)" ]]; then
  log "COMPOSE_PROFILES is empty: no Docker app is enabled, nothing to pull."
  exit 0
fi

# Which images to pull: a new one on the server, none here yet, or no
# answer to the check (then the pull itself finds out).
pull=()
same=()
unknown=()
log "Checking Docker images for updates..."
while read -r app image state; do
  case "${state}" in
    same) same+=("${app}") ;;
    new)
      log "${app}: the image server has a new image (${image})."
      pull+=("${app}")
      ;;
    missing) pull+=("${app}") ;;
    *)
      unknown+=("${app}")
      pull+=("${app}")
      ;;
  esac
done < <(sbox_docker_image_states "${apps[@]}")
((${#same[@]} == 0)) || log "Image check: up to date, not downloaded: ${same[*]}"
((${#unknown[@]} == 0)) || log "Image check: no answer for ${unknown[*]}; pulling them to see."

# Image servers limit how fast one address may download (lscr.io answers
# "error from registry: retry-after ..."), and such a refusal is gone
# seconds later. So: two more tries after a pause (SBOX_PULL_WAITS, seconds;
# the tests shorten it), then download what can be downloaded and update
# those apps. An app whose image did not come keeps running the one it has
# (sbox_docker_update_apps only switches apps whose image changed), and the
# run ends with an error that says so.
pulled=1
if ((${#pull[@]})); then
  pulled=0
  for wait in 0 ${SBOX_PULL_WAITS:-20 60}; do
    if ((wait > 0)); then
      warn "docker compose pull failed (see above); trying again in ${wait} s."
      sleep "${wait}"
    fi
    if sbox_compose pull "${pull[@]}"; then
      pulled=1
      break
    fi
  done
  if ((!pulled)); then
    warn "some images still cannot be downloaded. Updating the apps whose new image did arrive; the others keep the version they run."
    sbox_compose pull --ignore-pull-failures "${pull[@]}" || true
  fi
else
  log "No Docker image has an update on its image server: nothing to download."
fi
sbox_docker_update_apps "${apps[@]}"
sbox_run docker image prune -f
((pulled)) || die "not every Docker image could be downloaded (see docker compose pull above); those apps keep their current version. Run sudo sbox update again later."
if ((${#apps[@]})); then
  log "Docker apps ${apps[*]}: up to date."
else
  log "Docker apps are up to date."
fi
