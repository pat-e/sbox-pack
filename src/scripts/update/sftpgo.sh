#!/usr/bin/env bash
# update/sftpgo.sh — keep SFTPGo's OpenID Connect settings and its CA bundle
# current.
#
# Run by `sudo sbox update` (and `sudo sbox update sftpgo`) before the image
# step. SFTPGo fetches Authelia's discovery document when it starts, and
# trusts only the certificate authorities in ~/docker/sftpgo/ca-bundle.pem
# (SSL_CERT_FILE). That bundle is a copy of the system's, so it is made again
# here: after Debian's ca-certificates changed (apt just upgraded it), the
# next start of the container, e.g. on a new image, still trusts what the
# web host's certificate chains to. Rewrites ~/docker/sftpgo/oidc.env and
# ca-bundle.pem and SBOX_AUTHELIA_HOST in ~/docker/.env; it does not restart
# the container.
#
# Usage: sftpgo.sh [--dry-run]
# Exit codes: 0 ok, 1 error, 2 usage.

set -Eeuo pipefail

SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"

for arg in "$@"; do
  case "${arg}" in
    --dry-run) export SBOX_DRY_RUN=1 ;;
    --no-backup) ;; # sbox update's option for the image step
    -h | --help)
      sed -n '2,/^# Exit codes/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *) usage_error "unknown argument: ${arg}" ;;
  esac
done

sbox_require_root "the sftpgo update hook"
# Without Authelia (or before migration 0035 made the client) there is
# nothing to keep current; the migration does the first setup.
[[ -f "${SBOX_AUTHELIA_CONF}" ]] || exit 0
[[ -d "$(sbox_docker_dir)/sftpgo" ]] || exit 0
sbox_sftpgo_oidc_refresh || true
