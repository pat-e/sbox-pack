#!/usr/bin/env bash
# 0048-authelia-upload-size.sh — uploads over 1 MB to apps behind Authelia.
#
# nginx checks the size of a request again for the internal subrequest that
# asks Authelia (auth_request), against that location's own limit: nginx's
# default of 1 MB. A bigger upload then answered 500, whatever limit the app's
# location sets (.nzb files, .torrent batches, SFTPGo uploads). The new
# snippets/authelia-location.conf has no limit there; the apps' limits hold.
#
# A no-op without the nginx app.

set -Eeuo pipefail

SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"

sbox_marker_installed nginx || exit 0

sbox_install_file "$(sbox_root)/nginx/snippets/authelia-location.conf" /etc/nginx/snippets/authelia-location.conf 0644
sbox_nginx_reload
sbox_note "nginx: uploads over 1 MB to the apps behind the web login work again (each app's own limit applies)."
