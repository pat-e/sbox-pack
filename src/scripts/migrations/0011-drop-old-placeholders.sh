#!/usr/bin/env bash
# 0011-drop-old-placeholders.sh — removes the self-signed placeholder
# certificate made for an earlier host name, which stayed in
# /etc/nginx/ssl/<old name>/ after Let's Encrypt switched the site to its
# real name. The dashboard listed it, and its "self-signed" alert never went
# away. Only folders with a self-signed certificate that no config file in
# /etc/nginx or /etc/vsftpd.conf names are removed (sbox_nginx_drop_placeholders).
# No-op without nginx.
set -Eeuo pipefail
SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"
sbox_marker_installed nginx || exit 0
sbox_nginx_drop_placeholders
