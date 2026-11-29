#!/usr/bin/env bash
# Registry and library tests that do not need Debian, root, or the network.
# install.sh --help and the unpinned-tag refusal are included because they
# must succeed on a workstation that is not the target VM.
# Subshells below isolate a rejected password from this process. The parent
# assigns those names again on purpose; the changes are not lost.
# shellcheck disable=SC2030,SC2031

set -Eeuo pipefail

script_path=$(readlink -f "${BASH_SOURCE[0]}")
ROOT=$(cd "$(dirname "${script_path}")/../.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "${work}"' EXIT

export SBOX_ROOT="${ROOT}"
export SBOX_CONF="${work}/sbox.conf"
export SBOX_MARKERS="${work}/markers"
export SBOX_STATE="${work}/state"
export SBOX_LOG="${work}/install.log"
touch "${SBOX_LOG}"

# shellcheck source=scripts/lib/common.sh
source "${ROOT}/scripts/lib/common.sh"

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

ok() {
  printf 'ok: %s\n' "$*"
}

expect_ref() {
  local ref=$1
  if ! sbox_ref_valid "${ref}"; then
    fail "ref should be valid: ${ref}"
  fi
}

reject_ref() {
  local ref=$1
  if sbox_ref_valid "${ref}"; then
    fail "ref should be rejected: ${ref}"
  fi
}

expect_ref v1.0.0
expect_ref v1.2.3-rc.1
expect_ref v0.0.1
expect_ref v1.0.0+test
reject_ref main
reject_ref master
reject_ref v1
reject_ref v1.0
reject_ref develop
reject_ref feature/foo
reject_ref ""
reject_ref refs/heads/main
reject_ref "v1.0.0/../x"
ok "refs"

if ! sbox_username_valid seed; then
  fail "seed should be a valid username"
fi
if ! sbox_username_valid a; then
  fail "a should be a valid username"
fi
if ! sbox_username_valid a1_-b; then
  fail "a1_-b should be a valid username"
fi
if sbox_username_valid ""; then
  fail "empty username was accepted"
fi
if sbox_username_valid Admin; then
  fail "uppercase username was accepted"
fi
if sbox_username_valid 1seed; then
  fail "digit-leading username was accepted"
fi
long=$(printf 'a%.0s' {1..33})
if sbox_username_valid "${long}"; then
  fail "33-character username was accepted"
fi
long32=$(printf 'a%.0s' {1..32})
if ! sbox_username_valid "${long32}"; then
  fail "32-character username was rejected"
fi
ok "usernames"

reserved_name() {
  local name=$1
  if ! sbox_username_reserved "${name}"; then
    fail "${name} should be reserved"
  fi
}

for name in root sboxdash ftponly docker sudo admin ftp sbox sbox-pack; do
  reserved_name "${name}"
done
if sbox_username_reserved seed; then
  fail "seed should not be reserved"
fi
ok "reserved names"

sbox_apps_load
[[ "${#SBOX_APP_ORDER[@]}" -eq 21 ]] || fail "expected 21 apps, got ${#SBOX_APP_ORDER[@]}"
expected_ids=(
  base nginx nftables fail2ban docker rtorrent vsftpd wireguard dashboard
  openspeedtest cli-tools sonarr prowlarr sabnzbd qbittorrent syncthing
  flaresolverr filebrowser filezilla jdownloader jellyfin
)
[[ "${SBOX_APP_ORDER[*]}" == "${expected_ids[*]}" ]] || fail "app order: ${SBOX_APP_ORDER[*]}"
[[ "$(sbox_app_field jellyfin default)" == off ]] || fail "jellyfin should default off"
[[ "$(sbox_app_field jellyfin tui)" == yes ]] || fail "jellyfin should be in the checklist"
[[ "$(sbox_app_field base tui)" == no ]] || fail "base should be hidden"
[[ "$(sbox_app_field docker tui)" == no ]] || fail "docker should be hidden"
ok "registry"

sonarr=$(sbox_apps_resolve sonarr)
[[ "${sonarr}" == $'base\nnginx\ndocker\nsonarr' ]] || fail "sonarr resolve: ${sonarr}"
wg=$(sbox_apps_resolve wireguard)
[[ "${wg}" == $'base\nnftables\nwireguard' ]] || fail "wireguard resolve: ${wg}"
base_only=$(sbox_apps_resolve)
[[ "${base_only}" == base ]] || fail "empty resolve: ${base_only}"
ok "resolve"

if ( sbox_apps_resolve not-an-app >/dev/null 2>&1 ); then
  fail "unknown app did not fail"
fi
if ( sbox_capture_lines rows sbox_apps_resolve not-an-app >/dev/null 2>&1 ); then
  fail "capture of an unknown app did not fail"
fi
ok "unknown app"

split=$(sbox_split_apps "nginx,rtorrent sonarr")
[[ "${split}" == $'nginx\nrtorrent\nsonarr' ]] || fail "split: ${split}"
empty_split=$(sbox_split_apps "")
[[ -z "${empty_split}" ]] || fail "empty split: ${empty_split}"
if ( sbox_split_apps "nope" >/dev/null 2>&1 ); then
  fail "unknown id in SBOX_APPS did not fail"
fi
ok "split apps"

printf '%s\n' '# keep me' 'OTHER=one' >"${work}/round.conf"
sbox_conf_set HELLO world "${work}/round.conf"
sbox_conf_set HELLO again "${work}/round.conf"
[[ "$(sbox_conf_get HELLO "${work}/round.conf")" == again ]] || fail "conf get"
[[ "$(sbox_conf_get OTHER "${work}/round.conf")" == one ]] || fail "other key was dropped"
[[ "$(grep -c '^HELLO=' "${work}/round.conf")" -eq 1 ]] || fail "key was duplicated"
grep -q '^# keep me$' "${work}/round.conf" || fail "comment was dropped"
if grep -q 'No passwords' "${work}/round.conf"; then
  fail "settings header was written into a non-settings file"
fi
rm -f "${SBOX_CONF}"
sbox_conf_set SBOX_MASTER seed
grep -q 'No passwords' "${SBOX_CONF}" || fail "new sbox.conf should say it stores no passwords"
[[ "$(sbox_conf_get SBOX_MASTER)" == seed ]] || fail "master was not stored"
if ( sbox_conf_set SBOX_MASTER_PASSWORD nope "${work}/round.conf" >/dev/null 2>&1 ); then
  fail "a password key was stored"
fi
ok "config"

printf '%s\n' 'PUID=1000' >"${work}/compose.env"
export SBOX_COMPOSE_ENV="${work}/compose.env"
sbox_compose_profiles_add sonarr
sbox_compose_profiles_add prowlarr
sbox_compose_profiles_add sonarr
sbox_compose_profiles_remove sonarr
[[ "$(sbox_compose_profiles_get)" == prowlarr ]] || fail "profiles: $(sbox_compose_profiles_get)"
[[ "$(sbox_conf_get PUID "${SBOX_COMPOSE_ENV}")" == 1000 ]] || fail "PUID was dropped"
if grep -q 'No passwords' "${SBOX_COMPOSE_ENV}"; then
  fail "settings header was written into the compose env"
fi
unset SBOX_COMPOSE_ENV
ok "compose profiles"

answers="${work}/answers"
printf '%s\n' '# comment' 'SBOX_MASTER=seed' 'SBOX_APPS=' >"${answers}"
sbox_load_answers "${answers}"
[[ "${SBOX_MASTER}" == seed ]] || fail "answers master"
[[ -v SBOX_APPS ]] || fail "empty SBOX_APPS was not set"
[[ -z "${SBOX_APPS}" ]] || fail "SBOX_APPS should be empty"
printf '%s\n' 'SBOX_MASTER_PASSWORD=nope' >"${answers}"
if ( sbox_load_answers "${answers}" >/dev/null 2>&1 ); then
  fail "answers file accepted a password key"
fi
printf '%s\n' 'NOT_A_KEY=1' >"${answers}"
if ( sbox_load_answers "${answers}" >/dev/null 2>&1 ); then
  fail "answers file accepted an unknown key"
fi
unset SBOX_MASTER SBOX_APPS
ok "answers"

if ( export SBOX_NONINTERACTIVE=1 SBOX_MASTER_PASSWORD=secret; pw=""; ask_password pw ); then
  fail "a password in the environment was accepted"
fi
secret_file="${work}/secret"
printf '%s\n' 'longenough' >"${secret_file}"
chmod 0600 "${secret_file}"
saved_noninteractive=${SBOX_NONINTERACTIVE:-}
saved_pwfile=${SBOX_MASTER_PASSWORD_FILE:-}
export SBOX_NONINTERACTIVE=1
export SBOX_MASTER_PASSWORD_FILE="${secret_file}"
unset SBOX_MASTER_PASSWORD || true
pw=""
ask_password pw
[[ "${pw}" == longenough ]] || fail "password file was not read"
pw=""
unset pw
chmod 0644 "${secret_file}"
if ( export SBOX_NONINTERACTIVE=1 SBOX_MASTER_PASSWORD_FILE="${secret_file}"; pw=""; ask_password pw ); then
  fail "a group-readable password file was accepted"
fi
printf '%s\n' 'short' >"${secret_file}"
chmod 0600 "${secret_file}"
if ( export SBOX_NONINTERACTIVE=1 SBOX_MASTER_PASSWORD_FILE="${secret_file}"; pw=""; ask_password pw ); then
  fail "a short password was accepted"
fi
if [[ -n "${saved_noninteractive}" ]]; then
  export SBOX_NONINTERACTIVE="${saved_noninteractive}"
else
  unset SBOX_NONINTERACTIVE
fi
if [[ -n "${saved_pwfile}" ]]; then
  export SBOX_MASTER_PASSWORD_FILE="${saved_pwfile}"
else
  unset SBOX_MASTER_PASSWORD_FILE
fi
ok "passwords"

help_out=$(bash "${ROOT}/install.sh" --help)
[[ "${help_out}" == *--local* ]] || fail "install.sh --help should mention --local"
[[ "${help_out}" == *SBOX_APPS* ]] || fail "install.sh --help should mention SBOX_APPS"
[[ "${help_out}" == *--answers* ]] || fail "install.sh --help should mention --answers"
[[ "${help_out}" == *--import* ]] || fail "install.sh --help should mention --import"
[[ "${help_out}" == *SSH* ]] || fail "install.sh --help should mention SSH"
bash "${ROOT}/scripts/sbox" --help >/dev/null
bash "${ROOT}/scripts/bootstrap.sh" --help >/dev/null
ok "help"

set +e
bash "${ROOT}/install.sh" >"${work}/unpin.out" 2>"${work}/unpin.err"
unpin_status=$?
set -e
[[ "${unpin_status}" -eq 1 ]] || fail "unpinned install.sh status ${unpin_status}"
grep -q -- '--local' "${work}/unpin.err" || fail "unpinned install.sh should point at --local"
if grep -q 'sudo:' "${work}/unpin.err"; then
  fail "unpinned install.sh tried to use sudo"
fi
ok "unpinned install"

rm -f "${SBOX_CONF}"
list_out=$(bash "${ROOT}/scripts/sbox" list)
[[ "${list_out}" == *jellyfin* ]] || fail "sbox list should mention jellyfin"
[[ "${list_out}" == *"(not configured)"* ]] || fail "sbox list should run without a master user"
set +e
bash "${ROOT}/scripts/sbox" install nginx >"${work}/install.out" 2>"${work}/install.err"
install_status=$?
set -e
[[ "${install_status}" -eq 2 ]] || fail "sbox install without root status ${install_status}"
set +e
bash "${ROOT}/scripts/bootstrap.sh" --dry-run >"${work}/boot.out" 2>"${work}/boot.err"
boot_status=$?
set -e
[[ "${boot_status}" -eq 2 ]] || fail "bootstrap --dry-run without root status ${boot_status}"
ok "sbox commands"

printf 'registry tests passed\n'
