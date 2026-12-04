#!/usr/bin/env bash
# test-firewall.sh — sbox_firewall_refresh (common.sh) against stubs.
#
# nft, systemctl, systemd-run, sshd, whiptail, ip and install are stubs on
# PATH; nothing touches this machine's firewall. The nft stub keeps the
# "loaded" ruleset in a file, and "start sbox-nft-revert.service" runs the
# revert command systemd-run was given. Scenarios: first activation kept,
# undone (it must delete our table, never load Debian's flush-ruleset file),
# unattended without consent, a later refresh without a dialog, the SSH port
# missing from the loaded rules, nft -c rejecting, an unchanged ruleset.
# The real rules are loaded with the real nft in test-container.sh --full.
#
# No root, no network. Exit codes: 0 ok, 1 a test failed.

set -Eeuo pipefail

script_path=$(readlink -f "${BASH_SOURCE[0]}")
ROOT=$(cd "$(dirname "${script_path}")/../.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "${work}"' EXIT

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

ok() {
  printf 'ok: %s\n' "$*"
}

bin="${work}/bin"
mkdir -p "${bin}"
stub() {
  printf '#!/usr/bin/env bash\n%s\n' "$2" >"${bin}/$1"
  chmod 0755 "${bin}/$1"
}
# shellcheck disable=SC2016 # the stub bodies run later, inside the stubs
{
  stub nft 'printf "nft %s\n" "$*" >>"${STUB_LOG}"
loaded="${STUB_DIR}/loaded"
case "$*" in
  "list table inet sbox") [[ -f "${loaded}" ]] ;;
  "list chain inet sbox input") [[ -f "${loaded}" ]] && grep "dport" "${loaded}" | sed "s/^ *//" | sed "s/2222/${DROP_PORT:-2222}/" ;;
  "delete table inet sbox") rm -f "${loaded}" ;;
  -c\ -f\ *) [[ "${NFT_C_FAIL:-0}" != 1 ]] || { echo "syntax error" >&2; exit 1; } ;;
  -f\ *) grep -Eq "^[[:space:]]*flush[[:space:]]+ruleset" "$2" && echo FLUSHED >"${STUB_DIR}/flushed"; cp "$2" "${loaded}" ;;
esac'
  stub systemctl 'printf "systemctl %s\n" "$*" >>"${STUB_LOG}"
case "$*" in
  "is-enabled --quiet nftables.service") [[ "${NFT_ENABLED:-no}" == yes ]] ;;
  "is-active --quiet sbox-nft-revert.timer") [[ "${TIMER_ACTIVE:-yes}" == yes ]] ;;
  "start sbox-nft-revert.service") /bin/sh -c "$(cat "${STUB_DIR}/revert-cmd")" ;;
  *) exit 0 ;;
esac'
  stub systemd-run 'printf "systemd-run %s\n" "$*" >>"${STUB_LOG}"; printf "%s" "${@: -1}" >"${STUB_DIR}/revert-cmd"'
  stub sshd 'echo "port 2222"'
  stub whiptail 'printf "whiptail %s\n" "$1" >>"${STUB_LOG}"; exit "${WHIPTAIL_ANSWER:-0}"'
  stub ip 'echo "2: eth0    inet 192.0.2.10/24 brd 192.0.2.255 scope global eth0"'
  stub install 'args=(); while (($#)); do case "$1" in -o|-g) shift 2 ;; *) args+=("$1"); shift ;; esac; done; exec /usr/bin/install "${args[@]}"'
}

# $1 = name; NFT_CONF=debian|ours|none; LOADED=yes|no; the rest VAR=value.
scenario() {
  local name=$1 conf=$2 loaded=$3
  shift 3
  local dir="${work}/${name}"
  mkdir -p "${dir}/pending" "${dir}/etc" "${dir}/markers"
  : >"${dir}/log"
  printf '%s\n' 'SBOX_MASTER=seed' 'SBOX_SSH_PORT=2222' >"${dir}/sbox.conf"
  touch "${dir}/markers/nftables" "${dir}/markers/nginx"
  case "${conf}" in
    debian) printf '%s\n' '#!/usr/sbin/nft -f' 'flush ruleset' 'table inet filter {}' >"${dir}/etc/nftables.conf" ;;
    ours) printf '%s\n' 'table inet sbox' 'delete table inet sbox' 'table inet sbox { chain input { tcp dport { 2222 } accept } }' >"${dir}/etc/nftables.conf" ;;
  esac
  if [[ "${loaded}" == yes ]]; then
    cp "${dir}/etc/nftables.conf" "${dir}/loaded"
  fi
  # shellcheck disable=SC2016 # the inner bash expands these
  env -i PATH="${bin}:/usr/bin:/bin" HOME="${dir}" STUB_LOG="${dir}/log" STUB_DIR="${dir}" SBOX_FILES_DB="${dir}/files.sha256" SBOX_EDITS_DIR="${dir}/backup" \
    SBOX_ROOT="${ROOT}" SBOX_CONF="${dir}/sbox.conf" SBOX_LOG="${dir}/install.log" \
    SBOX_PENDING="${dir}/pending" SBOX_MARKERS="${dir}/markers" SBOX_STATE="${dir}/state" \
    SBOX_NFT_CONF="${dir}/etc/nftables.conf" SBOX_NFT_DROPIN="${dir}/etc/nftables.service.d/10-sbox.conf" \
    SBOX_NFT_FRAGMENTS="${dir}/nftables.d" "$@" \
    bash -c 'source "${SBOX_ROOT}/scripts/lib/common.sh"
      sbox_systemd_running() { return 0; }
      sbox_firewall_refresh
      printf "%s\n" "${SBOX_FW_RESULT}" >"${STUB_DIR}/result"' >"${dir}/out" 2>&1
}

d() { printf '%s\n' "${work}/$1"; }
result() { cat "$(d "$1")/result" 2>/dev/null || printf 'died\n'; }

scenario keep debian no WHIPTAIL_ANSWER=0 || fail "keep: $(cat "$(d keep)/out")"
[[ "$(result keep)" == kept ]] || fail "keep: result $(result keep)"
grep -q 'tcp dport { 80, 443, 2222 } accept' "$(d keep)/etc/nftables.conf" || fail "keep: rules lack 80, 443 and the SSH port: $(grep dport "$(d keep)/etc/nftables.conf")"
grep -q '# no udp ports' "$(d keep)/etc/nftables.conf" || fail "keep: an empty UDP list must become a comment"
if grep -Eq '^[[:space:]]*flush[[:space:]]+ruleset' "$(d keep)/etc/nftables.conf"; then fail "keep: our file flushes the ruleset"; fi
if ls "$(d keep)"/etc/nftables.conf.bak-* >/dev/null 2>&1; then fail "keep: a .bak copy was made"; fi
grep -q '^#flush ruleset$' "$(d keep)/etc/nftables.conf" || fail "keep: Debian's original is not at the end, commented"
grep -q "  $(d keep)/etc/nftables.conf$" "$(d keep)/files.sha256" || fail "keep: the kept nftables.conf was not recorded"
[[ -f "$(d keep)/etc/nftables.service.d/10-sbox.conf" ]] || fail "keep: unit drop-in missing"
grep -q -- '--on-active=120s' "$(d keep)/log" || fail "keep: revert not armed for 120 s"
[[ "$(grep -n systemd-run "$(d keep)/log" | cut -d: -f1)" -lt "$(grep -n 'nft -f' "$(d keep)/log" | cut -d: -f1)" ]] || fail "keep: the revert must be armed before the rules load"
grep -q 'whiptail --title' "$(d keep)/log" || fail "keep: the first activation must ask"
grep -q '^systemctl stop sbox-nft-revert.timer$' "$(d keep)/log" || fail "keep: timer not stopped"
ok "first activation kept"

scenario undo debian no WHIPTAIL_ANSWER=1 || fail "undo: $(cat "$(d undo)/out")"
[[ "$(result undo)" == reverted ]] || fail "undo: result $(result undo)"
[[ ! -e "$(d undo)/flushed" ]] || fail "undo: Debian's flush-ruleset file was loaded (that would wipe Docker's rules)"
[[ ! -e "$(d undo)/loaded" ]] || fail "undo: our table is still loaded"
grep -q 'flush ruleset' "$(d undo)/etc/nftables.conf" || fail "undo: Debian's file was not put back"
grep -q 'systemctl disable --quiet nftables.service' "$(d undo)/revert-cmd" || fail "undo: a service that was disabled before stays enabled"
ok "first activation undone: our table deleted, Debian's file back but not loaded"

scenario quiet debian no SBOX_NONINTERACTIVE=1 || fail "quiet: $(cat "$(d quiet)/out")"
[[ "$(result quiet)" == staged && ! -e "$(d quiet)/loaded" ]] || fail "quiet: result $(result quiet)"
grep -q 'flush ruleset' "$(d quiet)/etc/nftables.conf" || fail "quiet: /etc/nftables.conf changed"
scenario consent debian no SBOX_NONINTERACTIVE=1 SBOX_FW_CONFIRM=yes || fail "consent: $(cat "$(d consent)/out")"
[[ "$(result consent)" == kept ]] || fail "consent: result $(result consent)"
ok "unattended: staged without SBOX_FW_CONFIRM, loaded with it"

scenario later ours yes NFT_ENABLED=yes || fail "later: $(cat "$(d later)/out")"
[[ "$(result later)" == kept ]] || fail "later: result $(result later)"
if grep -q whiptail "$(d later)/log"; then fail "later: a refresh must not ask"; fi
grep -q "nft -f '$(d later)/etc/nftables.conf'" "$(d later)/revert-cmd" || fail "later: the revert should reload our previous rules"
if grep -q 'systemctl disable' "$(d later)/revert-cmd"; then fail "later: the revert would disable an enabled service"; fi
ok "later refresh: no dialog, revert reloads our previous rules"

if scenario nossh debian no DROP_PORT=9999 WHIPTAIL_ANSWER=0; then fail "nossh: should have failed"; fi
[[ ! -e "$(d nossh)/loaded" ]] || fail "nossh: rules without the SSH port stayed loaded"
grep -q 'does not open the SSH port' "$(d nossh)/out" || fail "nossh: no message"
ok "loaded rules without the SSH port are reverted"

if scenario bad debian no NFT_C_FAIL=1; then fail "bad: should have failed"; fi
grep -q 'flush ruleset' "$(d bad)/etc/nftables.conf" || fail "bad: /etc/nftables.conf changed"
if grep -q systemd-run "$(d bad)/log"; then fail "bad: revert armed although nothing changed"; fi
ok "nft -c rejection changes nothing"

scenario same ours yes NFT_ENABLED=yes || fail "same: $(cat "$(d same)/out")"
cp "$(d same)/etc/nftables.conf" "$(d same)/prev-run"
scenario same ours yes NFT_ENABLED=yes || true
dir=$(d same)
# Second pass: render equals the installed file now.
cp "${dir}/etc/nftables.conf" "${dir}/loaded"
# shellcheck disable=SC2016 # the inner bash expands these
env -i PATH="${bin}:/usr/bin:/bin" HOME="${dir}" STUB_LOG="${dir}/log2" STUB_DIR="${dir}" SBOX_FILES_DB="${dir}/files.sha256" SBOX_EDITS_DIR="${dir}/backup" SBOX_ROOT="${ROOT}" \
  SBOX_CONF="${dir}/sbox.conf" SBOX_LOG="${dir}/install.log" SBOX_PENDING="${dir}/pending" SBOX_MARKERS="${dir}/markers" \
  SBOX_STATE="${dir}/state" SBOX_NFT_CONF="${dir}/etc/nftables.conf" SBOX_NFT_DROPIN="${dir}/etc/nftables.service.d/10-sbox.conf" \
  SBOX_NFT_FRAGMENTS="${dir}/nftables.d" \
  bash -c 'source "${SBOX_ROOT}/scripts/lib/common.sh"; sbox_systemd_running() { return 0; }; sbox_firewall_refresh
    printf "%s\n" "${SBOX_FW_RESULT}" >"${STUB_DIR}/result"' >"${dir}/out2" 2>&1 || fail "same: $(cat "${dir}/out2")"
[[ "$(result same)" == unchanged ]] || fail "same: result $(result same)"
if grep -q systemd-run "${dir}/log2"; then fail "same: an unchanged ruleset was re-armed"; fi
ok "unchanged ruleset: nothing done"

printf 'firewall tests passed\n'
