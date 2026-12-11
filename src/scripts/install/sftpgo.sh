#!/usr/bin/env bash
# install/sftpgo.sh — the sftpgo app (drakkan/sftpgo:latest,
# docker/compose.d/sftpgo.yml), started with profile "sftpgo" in the master
# user's ~/docker project.
#
# What it sets up:
#   - ~/docker/sftpgo (SQLite database with the master user's argon2id login
#     and share records; managed by sbox logins / sbox passwd)
#   - the container on 127.0.0.1:8089, WebClient + public shares only (SFTP,
#     FTP, WebDAV, WebAdmin, and REST API disabled), mounting ~ as /srv/home
#     on the isolated "browser" Docker network
#   - nginx: /sftpgo behind the web login (plus SFTPGo WebClient's own); only
#     public shares (/sftpgo/web/client/pubshares/) and static UI assets
#     (/sftpgo/static/) bypass basic auth (docs/apps/sftpgo.md)
#
# Usage: sftpgo.sh [--dry-run]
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

sbox_require_root "the sftpgo app"
log "sftpgo app: SFTPGo WebClient in ~/docker."

sbox_docker_app_install sftpgo
sbox_app_login sftpgo fresh
sbox_note "sftpgo app done: https://$(sbox_web_host)/sftpgo/ (master user and password: nginx web login, then SFTPGo WebClient's own; public shares at /sftpgo/web/client/pubshares/<id>/browse)"
