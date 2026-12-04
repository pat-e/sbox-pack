#!/bin/sh
# ~/.wireguard/qr.sh — show a WireGuard client config from this folder as a
# QR code, for the WireGuard app on a phone ("Scan from QR code"). Put here
# by sbox-pack's wireguard app; `sudo sbox wg peer sync` puts it back.
# The comment lines are left out: they would make the code too big for a
# terminal, and the app ignores them anyway.
#
# Usage: ~/.wireguard/qr.sh [peer]
# Without a peer: the only one there is, or the list to choose from.
# Exit codes: 0 ok, 1 no such peer or no qrencode, 2 usage.
dir=$(dirname "$0")
name=${1:-}
if [ -z "${name}" ]; then
  set -- "${dir}"/*.conf
  if [ "$#" -eq 1 ] && [ -f "$1" ]; then
    name=$(basename "$1" .conf)
  else
    printf 'Usage: %s <peer>\nPeers here:' "$0"
    for f in "${dir}"/*.conf; do [ -f "${f}" ] && printf ' %s' "$(basename "${f}" .conf)"; done
    printf '\n'
    exit 2
  fi
fi
case "${name}" in
  */* | .*) printf 'not a peer name: %s\n' "${name}" >&2; exit 2 ;;
esac
f="${dir}/${name}.conf"
[ -f "${f}" ] || { printf 'no peer %s in %s\n' "${name}" "${dir}" >&2; exit 1; }
command -v qrencode >/dev/null 2>&1 || { printf 'qrencode is not installed (sudo apt install qrencode)\n' >&2; exit 1; }
printf 'WireGuard config %s as a QR code. It holds the peer'"'"'s private key: show it to nobody else.\n' "${name}"
grep -v '^#' "${f}" | qrencode -t ansiutf8
