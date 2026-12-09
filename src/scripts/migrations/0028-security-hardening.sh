#!/usr/bin/env bash
# 0028-security-hardening.sh — applies security config updates on existing servers:
#   - sonarr / prowlarr: strip Authorization on public API/feed locations so
#     browsers logged in to the web UI never forward the master password
#   - fail2ban: case-insensitive Jellyfin login and probe filters
#   - wireguard: block container-to-peer forwarding in wireguard.nft
#   (Jellyfin's move onto its own Docker network happens automatically in
#   update-docker.sh's sbox_docker_networks_apply.)
set -Eeuo pipefail
SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"

if sbox_marker_installed nginx; then
  if sbox_marker_installed sonarr; then
    sbox_app_nginx_refresh sonarr
  fi
  if sbox_marker_installed prowlarr; then
    sbox_app_nginx_refresh prowlarr
  fi
fi

if sbox_marker_installed fail2ban; then
  sbox_install_file "${SBOX_ROOT}/fail2ban/filter.d/nginx-sbox-applogin.conf" /etc/fail2ban/filter.d/nginx-sbox-applogin.conf 0644
  sbox_install_file "${SBOX_ROOT}/fail2ban/filter.d/nginx-sbox-probe.conf" /etc/fail2ban/filter.d/nginx-sbox-probe.conf 0644
fi

if sbox_marker_installed wireguard; then
  wan=$(sbox_conf_get SBOX_WG_WAN)
  subnet=$(sbox_conf_get SBOX_WG_SUBNET)
  if [[ -n "${wan}" && -n "${subnet}" ]]; then
    [[ -d "${SBOX_NFT_FRAGMENTS}" ]] || install -d -m 0755 "${SBOX_NFT_FRAGMENTS}"
    sbox_render_template "${SBOX_ROOT}/wireguard/wireguard.nft" "${SBOX_NFT_FRAGMENTS}/wireguard.nft" 0644 \
      "IF=wg1000" "WAN=${wan}" "SUBNET=${subnet}"
  fi
fi
