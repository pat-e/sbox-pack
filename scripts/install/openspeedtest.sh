#!/usr/bin/env bash
# install/openspeedtest.sh — the public speed test at /speedtest/.
#
# OpenSpeedTest (github.com/openspeedtest/Speed-Test) is static HTML/JS:
# the browser downloads a 30 MB file and uploads data, and measures both.
# nginx serves it directly from /srv/openspeedtest; no container, no PHP.
#
#   - files: the pinned commit below, checked against the archive's SHA-256
#     (upstream has no releases or tags); speedtest/README.md says how to
#     move the pin
#   - nginx: snippets/speedtest.conf, conf.d/sbox-speedtest.conf (rate-limit
#     zones, the upload target on a unix socket), and four locations:
#     /speedtest/ (page, rate-limited), = /speedtest/downloading and
#     = /speedtest/upload (connection-limited), = /speedtest (redirect)
#   - public, no basic auth (docs/apps/nginx.md); fail2ban's nginx-limit-req
#     jail bans addresses that keep hitting the rate limit
#
# Usage: openspeedtest.sh [--dry-run]
# Exit codes: 0 ok, 1 error, 2 usage.

set -Eeuo pipefail

SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"

# The pin (2026-04-22, "Updated"; app-2.5.4).
OST_COMMIT=f4263546f50694a154fdd27a03000390949068df
OST_SHA256=f8d239bc4183c214c0747ec1a1c418fd33773683f82e7ee8327cf734ea6a4987
OST_DIR=/srv/openspeedtest

case "${1:-}" in
  "") ;;
  --dry-run) export SBOX_DRY_RUN=1 ;;
  -h | --help)
    sed -n '2,/^# Exit codes/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
    exit 0
    ;;
  *) usage_error "unknown argument: $1" ;;
esac

sbox_require_root "the openspeedtest app"
[[ -f /etc/nginx/sites-available/sbox.conf ]] || die "the nginx app is not installed. Run: sudo sbox install nginx"
log "openspeedtest app: OpenSpeedTest ${OST_COMMIT:0:12} at /speedtest/."

if [[ -f "${OST_DIR}/.sbox-commit" && "$(<"${OST_DIR}/.sbox-commit")" == "${OST_COMMIT}" ]]; then
  log "OpenSpeedTest ${OST_COMMIT:0:12} is already in ${OST_DIR}."
elif sbox_dry_run; then
  log "Would download OpenSpeedTest ${OST_COMMIT:0:12}, check its SHA-256 and install it into ${OST_DIR}."
else
  work=$(mktemp -d)
  trap 'rm -rf -- "${work}"' EXIT
  curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 15 --max-time 300 -o "${work}/ost.tar.gz" \
    "https://codeload.github.com/openspeedtest/Speed-Test/tar.gz/${OST_COMMIT}" ||
    die "download of OpenSpeedTest ${OST_COMMIT:0:12} failed."
  got=$(sha256sum "${work}/ost.tar.gz" | cut -d' ' -f1)
  [[ "${got}" == "${OST_SHA256}" ]] || die "OpenSpeedTest archive: SHA-256 ${got}, expected ${OST_SHA256}. Nothing was installed."
  log "OpenSpeedTest archive matches the pinned SHA-256."
  tar -xzf "${work}/ost.tar.gz" -C "${work}" --no-same-owner
  top="${work}/Speed-Test-${OST_COMMIT}"
  [[ -f "${top}/index.html" && -f "${top}/downloading" && -d "${top}/assets" ]] || die "the archive does not look like OpenSpeedTest."
  # Only what the page needs: index.html, assets/, the two test files, the
  # license. hosted.html (their hosted variant) and the README stay out.
  install -d -m 0755 "${work}/srv"
  cp -a "${top}/index.html" "${top}/assets" "${top}/downloading" "${top}/upload" "${top}/License.md" "${work}/srv/"
  printf '%s\n' "${OST_COMMIT}" >"${work}/srv/.sbox-commit"
  chown -R root:root "${work}/srv"
  chmod -R u=rwX,go=rX "${work}/srv"
  rm -rf -- "${OST_DIR}.new"
  mv -- "${work}/srv" "${OST_DIR}.new"
  rm -rf -- "${OST_DIR}"
  mv -- "${OST_DIR}.new" "${OST_DIR}"
  log "Installed OpenSpeedTest into ${OST_DIR}."
fi

sbox_install_file "${SBOX_ROOT}/nginx/snippets/speedtest.conf" /etc/nginx/snippets/speedtest.conf 0644
sbox_install_file "${SBOX_ROOT}/nginx/conf.d/sbox-speedtest.conf" /etc/nginx/conf.d/sbox-speedtest.conf 0644
for f in speedtest speedtest-download speedtest-upload speedtest-redirect; do
  sbox_install_file "${SBOX_ROOT}/nginx/apps/${f}.conf" "/etc/nginx/apps/${f}.conf" 0644
done
sbox_nginx_reload

sbox_note "openspeedtest app done: https://$(sbox_web_host)/speedtest/ (public, rate-limited)."
