#!/usr/bin/env bash
# test-ssh-apply.sh — sbox_ssh_apply_pending (common.sh) against stubs.
#
# The real thing reloads sshd and arms a transient systemd timer that puts
# the old settings back unless a new login is confirmed. Here systemctl,
# systemd-run, sshd, ss, passwd, whiptail, ip, timeout and install are stubs
# on PATH, so nothing touches this machine's sshd or systemd. The stubs log
# every call; "start sbox-sshd-revert.service" runs the revert command that
# systemd-run was given, which checks that command too. Scenarios: keep,
# undo, the timer firing first, sshd -t rejecting, another file overriding
# ours, socket activation, unattended with and without SBOX_SSH_CONFIRM.
# The VM test still has to show it with a real sshd.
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
# shellcheck disable=SC2016 # the stub bodies are run later, by the stubs
{
  stub systemctl 'printf "systemctl %s\n" "$*" >>"${STUB_LOG}"
case "$*" in
  "is-active --quiet ssh.socket") [[ "${SSH_SOCKET:-}" == active ]] ;;
  "is-active --quiet ssh.service") exit 0 ;;
  "is-active --quiet sbox-sshd-revert.timer") [[ "${TIMER_ACTIVE:-yes}" == yes ]] ;;
  "start sbox-sshd-revert.service") /bin/sh -c "$(cat "${STUB_DIR}/revert-cmd")" ;;
  *) exit 0 ;;
esac'
  stub systemd-run 'printf "systemd-run %s\n" "$*" >>"${STUB_LOG}"
printf "%s" "${@: -1}" >"${STUB_DIR}/revert-cmd"'
  stub sshd 'case "$1" in
  -t) [[ "${SSHD_T_FAIL:-0}" != 1 ]] || { echo "line 3: Bad configuration option: Prot" >&2; exit 255; } ;;
  -T) if [[ "${OVERRIDDEN:-0}" == 1 ]]; then port=22; else port=$(awk "\$1 == \"Port\" { print \$2 }" "${SBOX_SSHD_DROPIN}" 2>/dev/null); fi
      printf "port %s\npermitrootlogin no\nallowusers seed\n" "${port:-22}" ;;
esac'
  stub ss 'echo "LISTEN 0 128 0.0.0.0:2222 0.0.0.0:* users:((\"sshd\",pid=1,fd=3))"'
  stub passwd 'echo "seed P 2026-11-29 0 99999 7 -1"'
  stub whiptail 'printf "whiptail %s\n" "$1" >>"${STUB_LOG}"; exit "${WHIPTAIL_ANSWER:-0}"'
  stub ip 'echo "2: eth0    inet 192.0.2.10/24 brd 192.0.2.255 scope global eth0"'
  stub timeout 'printf "SSH-2.0-OpenSSH_10.0p2 Debian-7\n"'
  # install -o root -g root needs root; drop the owner, keep the rest.
  stub install 'args=(); while (($#)); do case "$1" in -o|-g) shift 2 ;; *) args+=("$1"); shift ;; esac; done; exec /usr/bin/install "${args[@]}"'
}

# Run one scenario in a fresh shell. $1 = name; the rest are VAR=value.
scenario() {
  local name=$1
  shift
  local dir="${work}/${name}"
  mkdir -p "${dir}/pending" "${dir}/ssh"
  : >"${dir}/log"
  printf '%s\n' 'SBOX_MASTER=seed' >"${dir}/sbox.conf"
  printf '%s\n' 'Port 2222' 'AllowUsers seed' 'PermitRootLogin no' >"${dir}/pending/sshd-10-sbox.conf"
  # shellcheck disable=SC2016 # the inner bash expands these
  env -i PATH="${bin}:/usr/bin:/bin" HOME="${dir}" STUB_LOG="${dir}/log" STUB_DIR="${dir}" SBOX_FILES_DB="${dir}/files.sha256" SBOX_EDITS_DIR="${dir}/backup" \
    SBOX_ROOT="${ROOT}" SBOX_CONF="${dir}/sbox.conf" SBOX_LOG="${dir}/install.log" \
    SBOX_PENDING="${dir}/pending" SBOX_SSHD_DROPIN="${dir}/ssh/10-sbox.conf" \
    SBOX_STATE="${dir}/state" SBOX_MARKERS="${dir}/markers" "$@" \
    bash -c 'source "${SBOX_ROOT}/scripts/lib/common.sh"
      sbox_systemd_running() { return 0; }
      sbox_ssh_apply_pending
      printf "%s\n" "${SBOX_SSH_RESULT}" >"${STUB_DIR}/result"' >"${dir}/out" 2>&1
}

d() { printf '%s\n' "${work}/$1"; }
result() { cat "$(d "$1")/result" 2>/dev/null || printf 'died\n'; }

# Keep: the drop-in is in place, the timer is stopped, the port recorded.
scenario keep WHIPTAIL_ANSWER=0 || fail "keep: $(cat "$(d keep)/out")"
[[ "$(result keep)" == kept ]] || fail "keep: result $(result keep)"
cmp -s "$(d keep)/ssh/10-sbox.conf" <(printf '%s\n' 'Port 2222' 'AllowUsers seed' 'PermitRootLogin no') || fail "keep: drop-in not installed"
[[ ! -e "$(d keep)/pending/sshd-10-sbox.conf" ]] || fail "keep: staged copy left behind"
grep -qx 'SBOX_SSH_PORT=2222' "$(d keep)/sbox.conf" || fail "keep: SBOX_SSH_PORT not recorded"
grep -q -- '--on-active=180s' "$(d keep)/log" || fail "keep: revert timer not armed for 180 s"
grep -q '^systemctl reload ssh.service$' "$(d keep)/log" || fail "keep: sshd not reloaded"
grep -q '^systemctl stop sbox-sshd-revert.timer$' "$(d keep)/log" || fail "keep: revert timer not stopped"
[[ "$(grep -n 'systemd-run' "$(d keep)/log" | cut -d: -f1)" -lt "$(grep -n 'reload ssh.service' "$(d keep)/log" | cut -d: -f1)" ]] ||
  fail "keep: the revert must be armed before sshd is reloaded"
ok "keep"

# Undo: the revert runs now; our drop-in is gone and so is the staged copy.
scenario undo WHIPTAIL_ANSWER=1 || fail "undo: $(cat "$(d undo)/out")"
[[ "$(result undo)" == reverted ]] || fail "undo: result $(result undo)"
[[ ! -e "$(d undo)/ssh/10-sbox.conf" ]] || fail "undo: drop-in still there"
[[ ! -e "$(d undo)/pending/sshd-10-sbox.conf" ]] || fail "undo: staged copy left behind"
grep -q 'reload-or-restart ssh.service' "$(d undo)/revert-cmd" || fail "undo: revert does not reload sshd"
if grep -q 'SBOX_SSH_PORT' "$(d undo)/sbox.conf"; then fail "undo: port recorded although undone"; fi
ok "undo"

# Undo with an earlier drop-in: the earlier one comes back.
mkdir -p "$(d prev)/ssh"
printf '%s\n' 'Port 2022' >"$(d prev)/ssh/10-sbox.conf"
scenario prev WHIPTAIL_ANSWER=1 || fail "prev: $(cat "$(d prev)/out")"
[[ "$(cat "$(d prev)/ssh/10-sbox.conf")" == 'Port 2022' ]] || fail "prev: the earlier drop-in was not restored"
ok "undo restores the earlier drop-in"

# The timer fired while the dialog was open: Keep is too late.
scenario late WHIPTAIL_ANSWER=0 TIMER_ACTIVE=no || fail "late: $(cat "$(d late)/out")"
[[ "$(result late)" == reverted ]] || fail "late: result $(result late)"
grep -q 'already ran' "$(d late)/out" || fail "late: no warning"
ok "keep after the revert already ran"

# sshd -t rejects the file: nothing armed, nothing left.
if scenario bad SSHD_T_FAIL=1; then fail "bad: should have failed"; fi
[[ ! -e "$(d bad)/ssh/10-sbox.conf" ]] || fail "bad: rejected drop-in left in place"
if grep -q systemd-run "$(d bad)/log"; then fail "bad: revert armed although nothing changed"; fi
grep -q 'Bad configuration option' "$(d bad)/out" || fail "bad: sshd's message not shown"
ok "sshd -t rejection"

# Another file wins over ours (sshd -T still says port 22).
if scenario over OVERRIDDEN=1; then fail "override: should have failed"; fi
[[ ! -e "$(d over)/ssh/10-sbox.conf" ]] || fail "override: drop-in left in place"
ok "overriding config detected"

if scenario sock SSH_SOCKET=active; then fail "socket: should have failed"; fi
[[ ! -e "$(d sock)/ssh/10-sbox.conf" ]] || fail "socket: drop-in written"
ok "socket activation refused"

# Unattended without consent: staged, untouched. With consent: kept.
scenario quiet SBOX_NONINTERACTIVE=1 || fail "quiet: $(cat "$(d quiet)/out")"
[[ "$(result quiet)" == staged && ! -e "$(d quiet)/ssh/10-sbox.conf" ]] || fail "quiet: result $(result quiet)"
[[ -e "$(d quiet)/pending/sshd-10-sbox.conf" ]] || fail "quiet: staged copy lost"
scenario consent SBOX_NONINTERACTIVE=1 SBOX_SSH_CONFIRM=yes || fail "consent: $(cat "$(d consent)/out")"
[[ "$(result consent)" == kept ]] || fail "consent: result $(result consent)"
if grep -q whiptail "$(d consent)/log"; then fail "consent: a dialog was opened unattended"; fi
ok "unattended: staged without SBOX_SSH_CONFIRM, kept with it"

printf 'ssh apply tests passed\n'
