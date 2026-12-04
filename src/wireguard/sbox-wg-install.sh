#!/usr/bin/env bash
# sbox-wg-install.sh — the WireGuard exit node and its peers.
#
# Run by the wireguard app (`sudo sbox install wireguard`), and afterwards as
# `sudo sbox wg <command>`. The server is an internet exit for its peers
# (another server, a VPN client container, a phone): their traffic comes in on wg1000 and leaves
# masqueraded through the WAN interface.
#
# setup [--import FILE|DIR]   (what the app runs)
#   1. WAN interface (from `ip route get`), endpoint (the WAN's IPv4 address),
#      port 51000/udp and subnet 10.100.0.0/24; SBOX_WG_WAN, SBOX_WG_ENDPOINT,
#      SBOX_WG_PORT, SBOX_WG_SUBNET override them. Stored in sbox.conf.
#   2. wireguard-tools and qrencode.
#   3. Keys. Fresh: a new server key (/etc/wireguard/wg1000.key, 0600) and a
#      first peer named after the master user. Import: an existing
#      wg1000.conf (Swizzin's, for example) gives the server key, port,
#      subnet and peers, so those peers keep working unchanged. Its
#      PostUp/PostDown iptables lines are dropped. A re-run keeps the keys
#      and peers it finds.
#   4. /etc/wireguard/wg1000.conf (0600), written whole from the key and the
#      peer files: SaveConfig = false, no PostUp; forwarding and NAT are
#      in /etc/sbox-pack/nftables.d/wireguard.nft (loaded with the firewall
#      at the end of the install run) and IPv4 forwarding in
#      /etc/sysctl.d/90-sbox-forward.conf.
#   5. wg-quick@wg1000 enabled and started; a running interface is updated
#      in place (wg syncconf), so connected peers stay connected.
#
# peer add <name> [--dns IP]    next free address, new keys and a preshared
#                               key; writes the peer's client config and a
#                               VPN client env file, both 0600 root, in
#                               /etc/sbox-pack/wireguard/, and the master
#                               user's own copies in ~/.wireguard/
# peer list                     peers, addresses, last handshake, transfer
# peer show <name> [--qr]       where the peer's files are; --qr shows the
#                               client config as a QR code (it holds the
#                               peer's private key)
# peer remove <name>            the peer and its files (copies included)
# peer sync                     re-create the master's copies in ~/.wireguard
#                               of every peer's client files
# --status                      interface, peers, forwarding, NAT, Docker
#
# Key material is never printed and never passed as a command argument.
#
# Usage: sbox-wg-install.sh setup [--import PATH] [--dry-run] | peer ... | --status
# Exit codes: 0 ok, 1 error, 2 usage.

set -Eeuo pipefail

SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"

# The interface name stays wg1000 (Swizzin's name for uid 1000): the
# dashboard's service whitelist and fail2ban's ignoreip refer to it.
WG_IF=wg1000
WG_DIR=/etc/wireguard
WG_CONF="${WG_DIR}/${WG_IF}.conf"
WG_KEY="${WG_DIR}/${WG_IF}.key"
WG_STATE=/etc/sbox-pack/wireguard
WG_PEERS="${WG_STATE}/peers"
WG_FRAGMENT="${SBOX_NFT_FRAGMENTS}/wireguard.nft"
WG_SYSCTL=/etc/sysctl.d/90-sbox-forward.conf
WG_UNIT="wg-quick@${WG_IF}.service"
WG_KEY_RE='^[A-Za-z0-9+/]{42}[AEIMQUYcgkosw480]=$'

usage() {
  sed -n '2,/^# Exit codes/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

# --- settings ----------------------------------------------------------------

# A stored setting, or the default.
wg_setting() {
  local v
  v=$(sbox_conf_get "$1" 2>/dev/null || true)
  printf '%s\n' "${v:-$2}"
}

wg_port_ok() {
  [[ "$1" =~ ^[0-9]{1,5}$ ]] || return 1
  (($1 >= 1 && $1 <= 65535))
}

# A private IPv4 network with room for peers; prints it normalised.
wg_subnet_check() {
  python3 -I -c '
import ipaddress, sys
try:
    n = ipaddress.IPv4Network(sys.argv[1], strict=True)
except ValueError:
    sys.exit(1)
if not n.is_private or not 16 <= n.prefixlen <= 29:
    sys.exit(1)
print(n)
' "$1"
}

# The server's address in the subnet: the first host.
wg_server_ip() {
  python3 -I -c 'import ipaddress, sys; print(next(ipaddress.IPv4Network(sys.argv[1]).hosts()))' "$1"
}

wg_prefix() {
  printf '%s\n' "${1#*/}"
}

wg_ifname_ok() {
  [[ "$1" =~ ^[A-Za-z0-9_.-]{1,15}$ ]]
}

wg_endpoint_ok() {
  [[ "$1" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || sbox_public_hostname_ok "$1"
}

wg_name_ok() {
  [[ "$1" =~ ^[a-z0-9][a-z0-9_-]{0,31}$ ]]
}

wg_detect_wan() {
  ip -4 route get 1.1.1.1 2>/dev/null | awk '{ for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit } }'
}

wg_wan_ipv4() {
  ip -4 -o addr show dev "$1" scope global 2>/dev/null | awk '{ split($4, a, "/"); print a[1]; exit }'
}

# Loads WAN, ENDPOINT, PORT, SUBNET from sbox.conf (after setup).
wg_load_settings() {
  WAN=$(wg_setting SBOX_WG_WAN "")
  ENDPOINT=$(wg_setting SBOX_WG_ENDPOINT "")
  PORT=$(wg_setting SBOX_WG_PORT 51000)
  SUBNET=$(wg_setting SBOX_WG_SUBNET 10.100.0.0/24)
}

# --- keys and files -----------------------------------------------------------

# A file only root can read, written atomically: content on stdin.
wg_write_secret() {
  local dest=$1 tmp
  tmp=$(umask 077 && mktemp "$(dirname -- "${dest}")/.sbox-wg.XXXXXX")
  cat >"${tmp}"
  chmod 0600 "${tmp}"
  chown root:root "${tmp}"
  mv -f -- "${tmp}" "${dest}"
}

wg_genkey() {
  (umask 077 && wg genkey >"$1")
}

wg_pubkey_of() {
  wg pubkey <"$1"
}

wg_state_dirs() {
  install -d -m 0700 -o root -g root "${WG_DIR}" "${WG_STATE}" "${WG_PEERS}"
}

# Peer names, sorted by address.
wg_peer_names() {
  local f
  shopt -s nullglob
  for f in "${WG_PEERS}"/*.peer; do
    printf '%s %s\n' "$(sbox_conf_get ADDRESS "${f}")" "$(basename -- "${f}" .peer)"
  done | sort -t. -k1,1n -k2,2n -k3,3n -k4,4n | awk '{ print $2 }'
  shopt -u nullglob
}

wg_peer_get() {
  sbox_conf_get "$2" "${WG_PEERS}/$1.peer"
}

# The next address in the subnet that neither the server nor a peer uses.
wg_next_ip() {
  local used=() name
  while IFS= read -r name; do
    used+=("$(wg_peer_get "${name}" ADDRESS)")
  done < <(wg_peer_names)
  python3 -I -c '
import ipaddress, sys
net = ipaddress.IPv4Network(sys.argv[1])
hosts = net.hosts()
next(hosts)  # the server
used = set(sys.argv[2:])
for h in hosts:
    if str(h) not in used:
        print(h)
        break
else:
    sys.exit(1)
' "$1" "${used[@]+"${used[@]}"}"
}

# /etc/wireguard/wg1000.conf, whole, from the server key and the peer files.
wg_render_conf() {
  local server_ip name psk
  server_ip=$(wg_server_ip "${SUBNET}")
  {
    printf '%s\n' \
      "# /etc/wireguard/${WG_IF}.conf, written by sbox-pack (wireguard/sbox-wg-install.sh)." \
      "# Rewritten from ${WG_KEY} and ${WG_PEERS}/ on every change:" \
      "# use sudo sbox wg peer add|remove, do not edit this file." \
      "# No PostUp/PostDown: forwarding and NAT are in ${WG_FRAGMENT}." \
      "[Interface]" \
      "Address = ${server_ip}/$(wg_prefix "${SUBNET}")" \
      "ListenPort = ${PORT}" \
      "SaveConfig = false" \
      "PrivateKey = $(<"${WG_KEY}")"
    while IFS= read -r name; do
      printf '\n[Peer]\n# Name = %s\nPublicKey = %s\n' "${name}" "$(wg_peer_get "${name}" PUBLIC_KEY)"
      psk="${WG_PEERS}/${name}.psk"
      if [[ -f "${psk}" ]]; then
        printf 'PresharedKey = %s\n' "$(<"${psk}")"
      fi
      printf 'AllowedIPs = %s/32\n' "$(wg_peer_get "${name}" ADDRESS)"
    done < <(wg_peer_names)
  } | wg_write_secret "${WG_CONF}"
}

wg_iface_up() {
  ip link show dev "${WG_IF}" >/dev/null 2>&1
}

# Apply the rewritten conf to a running interface without dropping peers.
wg_apply_live() {
  if wg_iface_up; then
    wg syncconf "${WG_IF}" <(wg-quick strip "${WG_IF}")
    log "${WG_IF} updated in place."
  fi
}

# --- Docker --------------------------------------------------------------------

# Docker sets the ip filter FORWARD policy to DROP when it enables
# forwarding itself, unless daemon.json has "ip-forward-no-drop": true (the
# docker app's daemon.json has it). With DROP the peers' packets are lost
# there, whatever our own forward chain says.
wg_docker_check() {
  command -v iptables >/dev/null 2>&1 || return 0
  if iptables -S FORWARD 2>/dev/null | grep -qx -- '-P FORWARD DROP'; then
    warn "iptables' FORWARD policy is DROP (set by Docker), so the peers' traffic is dropped there. /etc/docker/daemon.json needs \"ip-forward-no-drop\": true (the docker app installs it); then: sudo systemctl restart docker"
    return 1
  fi
  return 0
}

# --- import ------------------------------------------------------------------

# Reads a wg-quick server conf into IMP_KEY, IMP_PORT, IMP_SUBNET and the
# IMP_PEERS array ("pub|psk|address|name" per peer). Only reads values;
# PostUp/PostDown, DNS and the like are dropped.
wg_parse_import() {
  local file=$1 line section="" k v
  local pub="" psk="" addr="" name="" peers_raw=()
  IMP_KEY="" IMP_PORT="" IMP_ADDR="" IMP_PEERS=()
  flush_peer() {
    if [[ -n "${pub}" ]]; then
      peers_raw+=("${pub}|${psk}|${addr}|${name}")
    fi
    pub="" psk="" addr="" name=""
  }
  while IFS= read -r line || [[ -n "${line}" ]]; do
    line=$(sbox_trim "${line}")
    if [[ "${line}" =~ ^#[[:space:]]*Name[[:space:]]*=[[:space:]]*(.+)$ && "${section}" == peer ]]; then
      name=$(sbox_trim "${BASH_REMATCH[1]}")
      continue
    fi
    [[ -z "${line}" || "${line}" == \#* ]] && continue
    case "${line,,}" in
      "[interface]")
        flush_peer
        section=interface
        continue
        ;;
      "[peer]")
        flush_peer
        section=peer
        continue
        ;;
    esac
    [[ "${line}" == *=* ]] || continue
    k=$(sbox_trim "${line%%=*}")
    v=$(sbox_trim "${line#*=}")
    case "${section}:${k,,}" in
      interface:privatekey) IMP_KEY=${v} ;;
      interface:listenport) IMP_PORT=${v} ;;
      interface:address) IMP_ADDR=${v%%,*} ;;
      peer:publickey) pub=${v} ;;
      peer:presharedkey) psk=${v} ;;
      peer:allowedips) addr=${v} ;;
    esac
  done <"${file}"
  flush_peer
  unset -f flush_peer
  [[ "${IMP_KEY}" =~ ${WG_KEY_RE} ]] || die "${file} has no valid [Interface] PrivateKey."
  if [[ -n "${IMP_PORT}" ]]; then
    wg_port_ok "${IMP_PORT}" || die "${file}: ListenPort ${IMP_PORT} is not a port."
  fi
  # Swizzin writes "Address = 10.100.0.1" (a /32); its peers are a /24.
  IMP_SUBNET=$(python3 -I -c '
import ipaddress, sys
i = ipaddress.IPv4Interface(sys.argv[1] if "/" in sys.argv[1] else sys.argv[1] + "/32")
print(i.network if i.network.prefixlen < 32 else ipaddress.IPv4Interface(str(i.ip) + "/24").network)
' "${IMP_ADDR}" 2>/dev/null) || die "${file}: [Interface] Address ${IMP_ADDR:-(none)} is not an IPv4 address."
  local p rest a
  for p in "${peers_raw[@]+"${peers_raw[@]}"}"; do
    IFS='|' read -r pub psk rest name <<<"${p}"
    [[ "${pub}" =~ ${WG_KEY_RE} ]] || die "${file}: a peer's PublicKey is not a WireGuard key."
    [[ -z "${psk}" || "${psk}" =~ ${WG_KEY_RE} ]] || die "${file}: a peer's PresharedKey is not a WireGuard key."
    # The peer's own address: the first /32 (or bare address) in AllowedIPs.
    a=""
    local entry entries=()
    IFS=',' read -ra entries <<<"${rest}"
    for entry in "${entries[@]}"; do
      entry=$(sbox_trim "${entry}")
      if [[ "${entry}" =~ ^([0-9]{1,3}(\.[0-9]{1,3}){3})(/32)?$ ]]; then
        a=${BASH_REMATCH[1]}
        break
      fi
    done
    if [[ -z "${a}" ]]; then
      warn "${file}: skipping a peer whose AllowedIPs (${rest}) has no single address; add it again with sudo sbox wg peer add."
      continue
    fi
    IMP_PEERS+=("${pub}|${psk}|${a}|${name}")
  done
}

# Writes the parsed import into the state directory.
wg_store_import() {
  local p pub psk addr name n=0 master
  master=$(master_user)
  printf '%s\n' "${IMP_KEY}" | wg_write_secret "${WG_KEY}"
  for p in "${IMP_PEERS[@]+"${IMP_PEERS[@]}"}"; do
    IFS='|' read -r pub psk addr name <<<"${p}"
    n=$((n + 1))
    if [[ -z "${name}" ]] || ! wg_name_ok "${name}" || [[ -e "${WG_PEERS}/${name}.peer" ]]; then
      if ((n == 1)) && [[ ! -e "${WG_PEERS}/${master}.peer" ]]; then
        name=${master}
      else
        name="imported${n}"
      fi
    fi
    wg_ip_in_subnet "${addr}" "${SUBNET}" || die "imported peer ${name} has ${addr}, which is outside ${SUBNET}."
    printf '%s\n' "# WireGuard peer ${name}, imported $(date -I)." "PUBLIC_KEY=${pub}" "ADDRESS=${addr}" "SOURCE=import" |
      wg_write_secret "${WG_PEERS}/${name}.peer"
    if [[ -n "${psk}" ]]; then
      printf '%s\n' "${psk}" | wg_write_secret "${WG_PEERS}/${name}.psk"
    fi
    log "Imported peer ${name} (${addr}). Its own config stays as it is; it needs no change."
  done
}

wg_ip_in_subnet() {
  python3 -I -c 'import ipaddress, sys; sys.exit(0 if ipaddress.IPv4Address(sys.argv[1]) in ipaddress.IPv4Network(sys.argv[2]) else 1)' "$1" "$2"
}

# --- peers ---------------------------------------------------------------------

wg_server_pub() {
  wg_pubkey_of "${WG_KEY}"
}

# The endpoint as an IPv4 address (VPN client containers want an IP).
wg_endpoint_ip() {
  if [[ "${ENDPOINT}" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then
    printf '%s\n' "${ENDPOINT}"
  else
    getent ahostsv4 "${ENDPOINT}" | awk '{ print $1; exit }'
  fi
}

# The master user's own copies of the client files (maintainer's wish,
# 2026-11-30, as Swizzin keeps them): ~/.wireguard/<peer>.conf and
# <peer>.vpn-client.env, 0600 in a 0700 directory, owned by the master, so
# `~/.wireguard/qr.sh <peer>` or copying a config off
# the server needs no sudo. Unlike Swizzin, the server's private key never
# goes there: it stays in /etc/wireguard (root). The root copies in
# /etc/sbox-pack/wireguard stay the source. Written as the master user, so a
# link planted in the home cannot make root write anywhere else.
wg_user_dir() {
  printf '%s/.wireguard\n' "$(sbox_master_home)"
}

wg_user_copy() {
  local name=$1 user dir f
  user=$(master_user)
  dir=$(wg_user_dir)
  for f in "${name}.conf" "${name}.vpn-client.env"; do
    [[ -f "${WG_STATE}/${f}" ]] || continue
    # shellcheck disable=SC2016 # expanded by the inner sh, as the master user
    runuser -u "${user}" -- sh -c '
      set -eu
      umask 077
      mkdir -p "$1"
      chmod 0700 "$1"
      cat >"$1/.$2.tmp"
      mv -f "$1/.$2.tmp" "$1/$2"
    ' sh "${dir}" "${f}" <"${WG_STATE}/${f}"
  done
  wg_user_extras
}

# ~/.wireguard/README.txt (the commands, and which peers have files there)
# and ~/.wireguard/qr.sh (QR code of a config), next to the copies, where
# one looks for them. Rewritten whenever the copies change; written as the
# master user like the copies.
wg_user_extras() {
  local user dir name peers=""
  user=$(master_user)
  dir=$(wg_user_dir)
  while IFS= read -r name; do
    [[ -f "${WG_STATE}/${name}.conf" ]] && peers+="  ${name}: ${name}.conf, ${name}.vpn-client.env"$'\n'
  done < <(wg_peer_names)
  # shellcheck disable=SC2016 # $1 is expanded by the inner sh, as the master user
  {
    printf '%s\n' \
      "WireGuard client files for this server: copies made by sbox-pack, for you." \
      "They hold the peers' private keys: keep them to yourself." \
      "" \
      "QR code for the WireGuard app on a phone (\"Scan from QR code\"):" \
      "  ~/.wireguard/qr.sh <peer>" \
      "  (the same as: grep -v '^#' ~/.wireguard/<peer>.conf | qrencode -t ansiutf8)" \
      "" \
      "Use on a computer: copy <peer>.conf off the server (scp, SFTP) and import it" \
      "into the WireGuard app. <peer>.vpn-client.env holds the same as settings for a" \
      "VPN client container (custom WireGuard provider)." \
      "" \
      "Peers with files here:"
    if [[ -n "${peers}" ]]; then
      printf '%s' "${peers}"
    else
      printf '%s\n' "  (none yet)"
    fi
    printf '%s\n' \
      "" \
      "More peers:       sudo sbox wg peer add <name>" \
      "Remove a peer:    sudo sbox wg peer remove <name>" \
      "Files missing?    sudo sbox wg peer sync" \
      "Status:           sudo sbox wg --status"
  } | runuser -u "${user}" -- sh -c '
      set -eu
      umask 077
      mkdir -p "$1"
      cat >"$1/.README.txt.tmp"
      mv -f "$1/.README.txt.tmp" "$1/README.txt"
    ' sh "${dir}"
  # shellcheck disable=SC2016 # expanded by the inner sh, as the master user
  runuser -u "${user}" -- sh -c '
    set -eu
    umask 077
    cat >"$1/.qr.sh.tmp"
    chmod 0700 "$1/.qr.sh.tmp"
    mv -f "$1/.qr.sh.tmp" "$1/qr.sh"
  ' sh "${dir}" <"${SBOX_ROOT}/wireguard/qr.sh"
}

wg_user_uncopy() {
  local name=$1
  runuser -u "$(master_user)" -- rm -f -- "$(wg_user_dir)/${name}.conf" "$(wg_user_dir)/${name}.vpn-client.env"
  wg_user_extras
}

peer_sync() {
  local name n=0
  if sbox_dry_run; then
    log "Would copy every peer's client files to $(wg_user_dir)."
    return 0
  fi
  while IFS= read -r name; do
    if [[ -f "${WG_STATE}/${name}.conf" ]]; then
      wg_user_copy "${name}"
      n=$((n + 1))
    fi
  done < <(wg_peer_names)
  wg_user_extras
  log "Copied the client files of ${n} peer(s) to $(wg_user_dir), with README.txt and qr.sh (imported peers have no client files on this server)."
}

peer_add() {
  local name=$1 dns=$2 addr ckey pub psk conf env ep_ip
  wg_name_ok "${name}" || usage_error "a peer name is 1-32 of a-z, 0-9, - and _, not ${name}"
  [[ ! -e "${WG_PEERS}/${name}.peer" ]] || die "peer ${name} exists already."
  [[ "${dns}" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}(,[0-9]{1,3}(\.[0-9]{1,3}){3})*$ ]] || usage_error "--dns takes IPv4 addresses (comma-separated), not ${dns}"
  addr=$(wg_next_ip "${SUBNET}") || die "no free address left in ${SUBNET}."
  if sbox_dry_run; then
    log "Would add peer ${name} at ${addr}, with its client config in ${WG_STATE}/${name}.conf."
    return 0
  fi
  ckey="${WG_PEERS}/.${name}.key"
  wg_genkey "${ckey}"
  pub=$(wg_pubkey_of "${ckey}")
  (umask 077 && wg genpsk >"${WG_PEERS}/${name}.psk")
  chmod 0600 "${WG_PEERS}/${name}.psk"
  psk="${WG_PEERS}/${name}.psk"
  printf '%s\n' "# WireGuard peer ${name}, added $(date -I)." "PUBLIC_KEY=${pub}" "ADDRESS=${addr}" "SOURCE=sbox" |
    wg_write_secret "${WG_PEERS}/${name}.peer"

  conf="${WG_STATE}/${name}.conf"
  env="${WG_STATE}/${name}.vpn-client.env"
  {
    # Commented like Swizzin's client files (maintainer's wish 2026-12-04):
    # the lines a user may change say what they do. No BlockDNS line: only
    # the old TunSafe client knew it; wg-quick and the official apps refuse
    # a file with it, even though it looks harmless.
    printf '%s\n' \
      "# WireGuard client config for ${name}, from sbox-pack." \
      "# It holds this device's private key: keep the file private." \
      "[Interface]" \
      "# This device's address inside the VPN." \
      "Address = ${addr}/32" \
      "PrivateKey = $(<"${ckey}")" \
      "# The DNS server used while the tunnel is up. It may be changed if you" \
      "# have a personal preference (for example 9.9.9.9)." \
      "DNS = ${dns//,/, }" \
      "# DNS leaks: with all traffic in the tunnel (AllowedIPs below), the" \
      "# official WireGuard apps send DNS through it too; on Windows that is" \
      "# \"Block untunneled traffic (kill-switch)\" in the tunnel's settings." \
      "# Other guides' \"BlockDNS = true\" was for the old TunSafe client only:" \
      "# the official apps refuse a file with that line." \
      "" \
      "[Peer]" \
      "# The server." \
      "PublicKey = $(wg_server_pub)" \
      "PresharedKey = $(<"${psk}")" \
      "Endpoint = ${ENDPOINT}:${PORT}" \
      "# All IPv4 traffic goes through the server." \
      "AllowedIPs = 0.0.0.0/0" \
      "" \
      "# This is for when you are behind a NAT (a home router, mobile data) and" \
      "# want the connection kept alive while idle: uncomment it to send a" \
      "# small packet every 25 seconds." \
      "#PersistentKeepalive = 25"
  } | wg_write_secret "${conf}"
  ep_ip=$(wg_endpoint_ip) || ep_ip=""
  [[ -n "${ep_ip}" ]] || ep_ip="SERVER-IPV4-ADDRESS"
  {
    printf '%s\n' \
      "# Environment for a VPN client container (custom WireGuard provider) as ${name}, from sbox-pack." \
      "# Holds the peer's private key." \
      "VPN_SERVICE_PROVIDER=custom" \
      "VPN_TYPE=wireguard" \
      "WIREGUARD_ENDPOINT_IP=${ep_ip}" \
      "WIREGUARD_ENDPOINT_PORT=${PORT}" \
      "WIREGUARD_PUBLIC_KEY=$(wg_server_pub)" \
      "WIREGUARD_PRIVATE_KEY=$(<"${ckey}")" \
      "WIREGUARD_PRESHARED_KEY=$(<"${psk}")" \
      "WIREGUARD_ADDRESSES=${addr}/32"
  } | wg_write_secret "${env}"
  rm -f -- "${ckey}"
  wg_user_copy "${name}"

  wg_render_conf
  wg_apply_live
  sbox_note "Peer ${name}: ${addr}. Client config: ~/.wireguard/${name}.conf, VPN client env: ~/.wireguard/${name}.vpn-client.env (yours, 0600; they hold the peer's private key). QR code: ~/.wireguard/qr.sh ${name} (see ~/.wireguard/README.txt)"
  log "The VPN client env file is (private and preshared key not shown):"
  grep -v -e '^WIREGUARD_PRIVATE_KEY=' -e '^WIREGUARD_PRESHARED_KEY=' -e '^#' "${env}" | sed 's/^/  /' >&2
  log "  WIREGUARD_PRIVATE_KEY=... and WIREGUARD_PRESHARED_KEY=... : see ${env}"
}

peer_remove() {
  local name=$1 f
  wg_name_ok "${name}" || usage_error "not a peer name: ${name}"
  [[ -f "${WG_PEERS}/${name}.peer" ]] || die "no peer ${name}. See: sudo sbox wg peer list"
  if sbox_dry_run; then
    log "Would remove peer ${name} and its files."
    return 0
  fi
  for f in "${WG_PEERS}/${name}.peer" "${WG_PEERS}/${name}.psk" "${WG_STATE}/${name}.conf" "${WG_STATE}/${name}.vpn-client.env"; do
    rm -f -- "${f}"
  done
  wg_user_uncopy "${name}"
  wg_render_conf
  wg_apply_live
  log "Peer ${name} removed."
}

# Handshake age and transfer from `wg show dump`, keyed by public key.
peer_list() {
  local name pub addr hs rx tx now line
  declare -A shake=() recv=() sent=()
  if wg_iface_up; then
    while IFS=$'\t' read -r pub _ _ _ hs rx tx _; do
      shake[${pub}]=${hs}
      recv[${pub}]=${rx}
      sent[${pub}]=${tx}
    done < <(wg show "${WG_IF}" dump | tail -n +2)
  fi
  now=$(date +%s)
  printf '%-16s %-15s %-22s %s\n' NAME ADDRESS "LAST HANDSHAKE" "RECEIVED / SENT"
  while IFS= read -r name; do
    pub=$(wg_peer_get "${name}" PUBLIC_KEY)
    addr=$(wg_peer_get "${name}" ADDRESS)
    hs=${shake[${pub}]:-}
    if [[ -z "${hs}" ]]; then
      line="(interface down)"
      wg_iface_up && line="never"
    elif ((hs == 0)); then
      line="never"
    else
      line="$(((now - hs) / 60)) min ago"
    fi
    printf '%-16s %-15s %-22s %s\n' "${name}" "${addr}" "${line}" \
      "$(numfmt --to=iec "${recv[${pub}]:-0}") / $(numfmt --to=iec "${sent[${pub}]:-0}")"
  done < <(wg_peer_names)
}

peer_show() {
  local name=$1 qr=$2 conf
  wg_name_ok "${name}" || usage_error "not a peer name: ${name}"
  [[ -f "${WG_PEERS}/${name}.peer" ]] || die "no peer ${name}. See: sudo sbox wg peer list"
  conf="${WG_STATE}/${name}.conf"
  printf 'peer %s: address %s, public key %s\n' "${name}" "$(wg_peer_get "${name}" ADDRESS)" "$(wg_peer_get "${name}" PUBLIC_KEY)"
  if [[ -f "${conf}" ]]; then
    printf 'client config:  %s\nVPN client env: %s\nyour copies:    %s/%s.conf, .vpn-client.env\n' "${conf}" "${WG_STATE}/${name}.vpn-client.env" "$(wg_user_dir)" "${name}"
    if ((qr)); then
      warn "The QR code holds the peer's private key. Do not show it to anyone else."
      # Without the comment lines, as qr.sh: they would make the code too
      # big for a terminal.
      grep -v '^#' "${conf}" | qrencode -t ansiutf8
    fi
  else
    printf 'imported peer: its client config was made elsewhere and is not on this server.\n'
  fi
}

# --- status --------------------------------------------------------------------

status() {
  wg_load_settings
  printf 'interface %s, port %s/udp, subnet %s, WAN %s, endpoint %s\n' "${WG_IF}" "${PORT}" "${SUBNET}" "${WAN:-?}" "${ENDPOINT:-?}"
  if sbox_systemd_running; then
    printf '%s: %s\n' "${WG_UNIT}" "$(systemctl is-active "${WG_UNIT}" 2>/dev/null || true)"
  fi
  if wg_iface_up; then
    wg show "${WG_IF}"
  else
    printf '%s is down.\n' "${WG_IF}"
  fi
  printf '\n'
  peer_list
  printf '\nnet.ipv4.ip_forward = %s\n' "$(sysctl -n net.ipv4.ip_forward 2>/dev/null || printf '?')"
  if nft list chain inet sbox forward >/dev/null 2>&1; then
    printf 'firewall: forward chain loaded\n'
  else
    printf 'firewall: no forward chain loaded (is the nftables app installed and the firewall on?)\n'
  fi
  if nft list chain inet sbox postrouting 2>/dev/null | grep -q masquerade; then
    printf 'firewall: masquerade for %s loaded\n' "${SUBNET}"
  else
    printf 'firewall: no masquerade rule loaded\n'
  fi
  if wg_docker_check; then
    printf 'Docker: does not block forwarding\n'
  fi
}

# --- setup ---------------------------------------------------------------------

setup() {
  local import=$1 existing=0 master server_ip
  master=$(master_user)
  [[ -f "${WG_KEY}" ]] && existing=1
  if ((existing)) && [[ -n "${import}" ]]; then
    warn "WireGuard is set up already (${WG_KEY} exists), so ${import} is not imported. To replace it: sudo sbox remove wireguard --purge, then install again."
    import=""
  fi
  if [[ -n "${import}" && -d "${import}" ]]; then
    [[ -f "${import}/${WG_IF}.conf" ]] || die "${import} has no ${WG_IF}.conf."
    import="${import}/${WG_IF}.conf"
  fi
  if [[ -n "${import}" ]]; then
    [[ -f "${import}" ]] || die "import file not found: ${import}"
    wg_parse_import "${import}"
    log "Importing ${import}: server key, port ${IMP_PORT:-51000}, subnet ${IMP_SUBNET}, ${#IMP_PEERS[@]} peer(s)."
  fi

  # Settings: answers/environment, then what is stored, then the import,
  # then detection and defaults.
  local stored_subnet
  stored_subnet=$(sbox_conf_get SBOX_WG_SUBNET 2>/dev/null || true)
  WAN=${SBOX_WG_WAN:-$(wg_setting SBOX_WG_WAN "$(wg_detect_wan)")}
  PORT=${SBOX_WG_PORT:-$(wg_setting SBOX_WG_PORT "${IMP_PORT:-51000}")}
  SUBNET=${SBOX_WG_SUBNET:-${stored_subnet:-${IMP_SUBNET:-10.100.0.0/24}}}
  ENDPOINT=${SBOX_WG_ENDPOINT:-$(wg_setting SBOX_WG_ENDPOINT "")}
  if ! sbox_noninteractive && ((existing == 0)); then
    ask WAN "Network interface to the internet (the peers' traffic leaves through it):" "${WAN}"
  fi
  [[ -n "${WAN}" ]] || die "no WAN interface found (ip route get 1.1.1.1). Set SBOX_WG_WAN."
  wg_ifname_ok "${WAN}" || die "${WAN} is not an interface name."
  ip link show dev "${WAN}" >/dev/null 2>&1 || die "there is no interface ${WAN}."
  if [[ -z "${ENDPOINT}" ]]; then
    ENDPOINT=$(wg_wan_ipv4 "${WAN}")
    if ! sbox_noninteractive && ((existing == 0)); then
      ask ENDPOINT "Address the peers connect to (this server's public IPv4 address or host name):" "${ENDPOINT}"
    fi
  fi
  [[ -n "${ENDPOINT}" ]] || die "${WAN} has no IPv4 address. Set SBOX_WG_ENDPOINT to this server's public address."
  wg_endpoint_ok "${ENDPOINT}" || die "${ENDPOINT} is neither an IPv4 address nor a host name."
  wg_port_ok "${PORT}" || die "SBOX_WG_PORT must be a port, not ${PORT}"
  case " 21 22 80 443 $(sbox_ssh_current_port) " in
    *" ${PORT} "*) die "port ${PORT} is used by another service; choose another SBOX_WG_PORT." ;;
  esac
  SUBNET=$(wg_subnet_check "${SUBNET}") || die "SBOX_WG_SUBNET must be a private IPv4 network from /16 to /29, like 10.100.0.0/24."
  if ((existing)) && [[ -n "${stored_subnet}" && "${SUBNET}" != "${stored_subnet}" ]]; then
    die "the subnet is ${stored_subnet} and peers have addresses in it; it cannot change to ${SUBNET}. Remove with --purge first."
  fi
  server_ip=$(wg_server_ip "${SUBNET}")
  sbox_note "WireGuard ${WG_IF}: ${server_ip}/$(wg_prefix "${SUBNET}"), port ${PORT}/udp, out through ${WAN}, peers connect to ${ENDPOINT}:${PORT}."
  case "${ENDPOINT}" in
    10.* | 192.168.* | 172.1[6-9].* | 172.2[0-9].* | 172.3[01].*)
      warn "${ENDPOINT} is a private address. Behind NAT, set SBOX_WG_ENDPOINT to the public address and forward ${PORT}/udp here."
      ;;
  esac

  if sbox_dry_run; then
    log "Would install wireguard-tools and qrencode, $( ((existing)) && printf 'keep the existing keys and peers' || { [[ -n "${import}" ]] && printf 'import %s' "${import}"; } || printf 'create a server key and a first peer %s' "${master}"), write ${WG_CONF}, ${WG_SYSCTL} and ${WG_FRAGMENT}, and enable ${WG_UNIT}."
    return 0
  fi

  pkg_install wireguard-tools qrencode
  sbox_conf_set SBOX_WG_WAN "${WAN}"
  sbox_conf_set SBOX_WG_ENDPOINT "${ENDPOINT}"
  sbox_conf_set SBOX_WG_PORT "${PORT}"
  sbox_conf_set SBOX_WG_SUBNET "${SUBNET}"
  wg_state_dirs

  local first=0
  if ((existing)); then
    log "Keeping the server key ${WG_KEY} and $(wg_peer_names | wc -l) peer(s)."
  elif [[ -n "${import}" ]]; then
    wg_store_import
  else
    wg_genkey "${WG_KEY}"
    log "New server key in ${WG_KEY} (0600)."
    first=1
  fi
  wg_render_conf
  if ((first)); then
    peer_add "${master}" "${SBOX_WG_DNS:-1.1.1.1}"
  fi

  sbox_install_file "${SBOX_ROOT}/wireguard/90-sbox-forward.conf" "${WG_SYSCTL}" 0644
  if ! sysctl -q -p "${WG_SYSCTL}" >/dev/null 2>&1; then
    if sbox_systemd_running; then
      die "could not switch on IPv4 forwarding (sysctl -p ${WG_SYSCTL})."
    fi
    log "sysctl is read-only here (no systemd: a container); ${WG_SYSCTL} applies at boot."
  fi
  [[ -d "${SBOX_NFT_FRAGMENTS}" ]] || install -d -m 0755 "${SBOX_NFT_FRAGMENTS}"
  sbox_render_template "${SBOX_ROOT}/wireguard/wireguard.nft" "${WG_FRAGMENT}" 0644 \
    "IF=${WG_IF}" "WAN=${WAN}" "SUBNET=${SUBNET}"
  sbox_marker_installed nftables ||
    warn "the nftables app is not installed, so nothing forwards or masquerades the peers' traffic. Install it: sudo sbox install nftables"

  if sbox_systemd_running; then
    if systemctl is-active --quiet "${WG_UNIT}"; then
      wg_apply_live
    else
      sbox_systemctl enable --now "${WG_UNIT}"
    fi
    systemctl is-enabled --quiet "${WG_UNIT}" || sbox_systemctl enable "${WG_UNIT}"
  else
    log "systemd is not running here; skipped: systemctl enable --now ${WG_UNIT}"
  fi
  wg_docker_check || true
  log "WireGuard is set up. The firewall opens ${PORT}/udp and loads forwarding and NAT at the end of this run."
  log "Peers: sudo sbox wg peer list | add <name> | show <name> [--qr] | remove <name>. Status: sudo sbox wg --status"
}

# --- main ----------------------------------------------------------------------

main() {
  local cmd=${1:-}
  [[ $# -gt 0 ]] && shift
  case "${cmd}" in
    setup)
      local import=""
      while (($#)); do
        case "$1" in
          --import)
            [[ $# -ge 2 ]] || usage_error "--import needs a file or directory"
            import=$2
            shift 2
            ;;
          --dry-run) export SBOX_DRY_RUN=1; shift ;;
          *) usage_error "unknown argument: $1" ;;
        esac
      done
      sbox_require_root "WireGuard setup"
      setup "${import}"
      ;;
    peer)
      local sub=${1:-}
      [[ $# -gt 0 ]] && shift
      sbox_require_root "sbox wg peer"
      [[ -f "${WG_KEY}" ]] || die "WireGuard is not set up. Run: sudo sbox install wireguard"
      wg_load_settings
      case "${sub}" in
        add)
          local name="" dns=${SBOX_WG_DNS:-1.1.1.1}
          while (($#)); do
            case "$1" in
              --dns)
                [[ $# -ge 2 ]] || usage_error "--dns needs an address"
                dns=$2
                shift 2
                ;;
              --dry-run) export SBOX_DRY_RUN=1; shift ;;
              -*) usage_error "unknown argument: $1" ;;
              *)
                [[ -z "${name}" ]] || usage_error "one peer name only"
                name=$1
                shift
                ;;
            esac
          done
          [[ -n "${name}" ]] || usage_error "usage: sbox wg peer add <name> [--dns IP]"
          peer_add "${name}" "${dns}"
          ;;
        list)
          [[ $# -eq 0 ]] || usage_error "sbox wg peer list takes no arguments"
          peer_list
          ;;
        show)
          local name="" qr=0
          while (($#)); do
            case "$1" in
              --qr) qr=1; shift ;;
              -*) usage_error "unknown argument: $1" ;;
              *) name=$1; shift ;;
            esac
          done
          [[ -n "${name}" ]] || usage_error "usage: sbox wg peer show <name> [--qr]"
          peer_show "${name}" "${qr}"
          ;;
        remove)
          [[ $# -ge 1 ]] || usage_error "usage: sbox wg peer remove <name>"
          [[ "${2:-}" != --dry-run ]] || export SBOX_DRY_RUN=1
          peer_remove "$1"
          ;;
        sync)
          [[ "${1:-}" != --dry-run ]] || export SBOX_DRY_RUN=1
          peer_sync
          ;;
        *) usage_error "usage: sbox wg peer add|list|show|remove|sync ..." ;;
      esac
      ;;
    --status | status)
      sbox_require_root "sbox wg --status"
      status
      ;;
    -h | --help | help | "")
      usage
      ;;
    *) usage_error "unknown command: ${cmd}. See --help" ;;
  esac
}

main "$@"
