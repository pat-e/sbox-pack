#!/usr/bin/env bash
# install/copyparty.sh — the copyparty app (copyparty/min:latest,
# docker/compose.d/copyparty.yml), started with profile "copyparty" in the
# master user's ~/docker project.
#
# What it sets up:
#   - ~/docker/copyparty/cfg/copyparty.conf (seeded once before the first start:
#     rp-loc /copyparty, shares under /shares, master user as admin)
#   - ~/docker/copyparty/cfg/accounts.conf (scrypt password hash for the master
#     user, managed by sbox logins / sbox passwd)
#   - the container on 127.0.0.1:3923, mounting ~ as /w (network: browser)
#   - nginx: /copyparty behind the web login (plus copyparty's own); only public
#     shares (/copyparty/shares/) and static UI assets (/copyparty/.cpr/) bypass
#     basic auth (docs/apps/copyparty.md)
#
# Usage: copyparty.sh [--dry-run]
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

sbox_require_root "the copyparty app"
log "copyparty app: copyparty/min in ~/docker."

sbox_copyparty_seed
sbox_docker_app_install copyparty
sbox_app_login copyparty fresh
sbox_note "copyparty app done: https://$(sbox_web_host)/copyparty/ (master user and password: nginx web login, then copyparty's own; public folder shares at /copyparty/shares/<key>/)"
