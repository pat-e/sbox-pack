#!/usr/bin/env bash
# lint-compose.sh — security rules for docker/compose.d/*.yml.
#
# check.sh runs it on every public fragment; test-compose.sh feeds it bad
# ones. Rules (docker/README.md):
#   - every item under ports: starts with 127.0.0.1: (Docker's DNAT runs
#     before the firewall's input chain), unless the line carries a
#     "# public:" comment (the P2P ports in docs/apps/ports.md)
#   - no network_mode: host, no privileged: true, no Docker socket
#   - restart: unless-stopped
#
# Usage: lint-compose.sh FILE...
# Exit codes: 0 ok, 1 a rule is broken (each one printed), 2 usage.

set -Eeuo pipefail

(($# > 0)) || {
  printf 'usage: lint-compose.sh FILE...\n' >&2
  exit 2
}

awk '
  function bad(msg) { printf "%s:%d: %s\n", FILENAME, FNR, msg; failed = 1 }
  function indent(s) { match(s, /^ */); return RLENGTH }
  FNR == 1 {
    if (NR > 1 && !restart) { printf "%s: needs restart: unless-stopped\n", prev; failed = 1 }
    in_ports = 0; restart = 0; prev = FILENAME
  }
  /^[[:space:]]*(#.*)?$/ { next }
  in_ports && indent($0) <= ports_indent { in_ports = 0 }
  in_ports && /^[[:space:]]*-/ {
    item = $0
    sub(/^[[:space:]]*-[[:space:]]*/, "", item)
    gsub(/["\047]/, "", item)
    if (item !~ /^127\.0\.0\.1:/ && $0 !~ /#[[:space:]]*public:/)
      bad("published port not on 127.0.0.1 (add a \"# public:\" comment only for the ports in docs/apps/ports.md)")
  }
  /^[[:space:]]+ports:[[:space:]]*$/ { in_ports = 1; ports_indent = indent($0) }
  /^[[:space:]]+ports:[[:space:]]*\[/ { bad("write ports as a list, one per line") }
  /network_mode:[[:space:]]*["\047]?host/ { bad("network_mode: host bypasses the 127.0.0.1 rule") }
  /privileged:[[:space:]]*true/ { bad("privileged containers are not allowed") }
  /docker\.sock/ { bad("no Docker socket in containers") }
  /^[[:space:]]+restart:[[:space:]]*["\047]?unless-stopped/ { restart = 1 }
  END {
    if (NR > 0 && !restart) { printf "%s: needs restart: unless-stopped\n", prev; failed = 1 }
    exit failed
  }
' "$@"
