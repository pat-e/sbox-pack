#!/usr/bin/env bash
# 0046-sftpgo-share-uploads.sh — SFTPGo's Write and Read/Write public shares
# take uploads.
#
# nginx capped every POST under /sftpgo/web/client/pubshares/ at 64 KB, so
# uploading through such a share answered 413. The new location streams
# request bodies to SFTPGo, which checks the share's scope, expiry, password
# and IP mask before it reads them. /dirs and /login keep their limits.
#
# A no-op without the sftpgo app.

set -Eeuo pipefail

SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"

sbox_marker_installed sftpgo || exit 0

sbox_install_file "$(sbox_root)/nginx/apps/sftpgo-shares.conf" /etc/nginx/apps/sftpgo-shares.conf 0644
sbox_nginx_reload
sbox_note "SFTPGo: Write and Read/Write public shares now accept file uploads (streamed, no size limit from nginx)."
