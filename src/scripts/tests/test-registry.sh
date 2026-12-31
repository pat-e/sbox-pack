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
# The repository's top: install.sh, .gitignore and docs/ (ROOT is src/, the
# tree that is installed as /opt/sbox-pack).
TOP=$(cd "${ROOT}/.." && pwd)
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

for port in 8089 9000 9091 50000 50010 50020; do
  if sbox_ssh_port_valid "${port}"; then fail "SSH accepted reserved port ${port}"; fi
done
sbox_ssh_port_valid 2022 || fail "SSH rejected port 2022"
ok "SSH port reservations"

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
[[ "${#SBOX_APP_ORDER[@]}" -eq 26 ]] || fail "expected 26 apps, got ${#SBOX_APP_ORDER[@]}"
expected_ids=(
  base nginx nftables fail2ban docker rtorrent vsftpd wireguard dashboard
  openspeedtest cli-tools rclone sonarr prowlarr sabnzbd nzbget qbittorrent qui syncthing
  flaresolverr sftpgo filezilla jdownloader webircchat jellyfin website
)
[[ "${SBOX_APP_ORDER[*]}" == "${expected_ids[*]}" ]] || fail "app order: ${SBOX_APP_ORDER[*]}"
[[ "$(sbox_app_field jellyfin default)" == off ]] || fail "jellyfin should default off"
[[ "$(sbox_app_field jellyfin tui)" == yes ]] || fail "jellyfin should be in the checklist"
[[ "$(sbox_app_field nzbget default)" == off ]] || fail "nzbget should default off"
[[ "$(sbox_app_field nzbget tui)" == yes ]] || fail "nzbget should be in the checklist"
[[ "$(sbox_apps_resolve nzbget)" == $'base\nnginx\ndocker\nnzbget' ]] || fail "nzbget resolve: $(sbox_apps_resolve nzbget)"
sbox_app_has_login nzbget || fail "nzbget is missing in SBOX_LOGIN_APPS"
if sbox_app_needs_password nzbget; then fail "nzbget should not need the master password"; fi
[[ "$(sbox_app_field website default)" == off ]] || fail "website should default off"
[[ "$(sbox_app_field website tui)" == yes ]] || fail "website should be in the checklist"
[[ "$(sbox_app_field webircchat default)" == on ]] || fail "webircchat should default on"
[[ "$(sbox_app_field webircchat tui)" == yes ]] || fail "webircchat should be in the checklist"
[[ "$(sbox_app_field base tui)" == no ]] || fail "base should be hidden"
[[ "$(sbox_app_field docker tui)" == no ]] || fail "docker should be hidden"
ok "registry"

sonarr=$(sbox_apps_resolve sonarr)
[[ "${sonarr}" == $'base\nnginx\ndocker\nsonarr' ]] || fail "sonarr resolve: ${sonarr}"
qui=$(sbox_apps_resolve qui)
[[ "${qui}" == $'base\nnginx\ndocker\nqui' ]] || fail "qui resolve: ${qui}"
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

# Two cards, the second without DHCP: dhcpcd gives it a 169.254.x.x address
# and a default route with a huge metric. The address shown for the SSH login
# and the dashboard's interface must be those of the route in use.
printf 'Iface\tDestination\tGateway\tFlags\tRefCnt\tUse\tMetric\tMask\tMTU\tWindow\tIRTT\n%s\n%s\n' \
  $'eth1\t00000000\t00000000\t0001\t0\t0\t1001005\t00000000\t0\t0\t0' \
  $'eth0\t00000000\t010200C0\t0003\t0\t0\t0\t00000000\t0\t0\t0' >"${work}/route"
[[ "$(sbox_default_iface "${work}/route")" == eth0 ]] || fail "default iface: not the lowest metric"
[[ -z "$(sbox_default_iface "${work}/nothing")" ]] || fail "default iface without a route table"
(
  ip() {
    case "$*" in
      "-4 route get 1.1.1.1") echo "1.1.1.1 via 192.0.2.254 dev eth0 src 192.0.2.10 uid 0" ;;
      *) return 1 ;;
    esac
  }
  [[ "$(sbox_primary_ipv4)" == 192.0.2.10 ]] || fail "primary ipv4 from the route"
) || exit 1
(
  ip() {
    case "$*" in
      "-4 -o addr show scope global")
        echo "5: eth1    inet 169.254.232.10/16 brd 169.254.255.255 scope global noprefixroute eth1"
        echo "4: eth0    inet 192.0.2.10/24 brd 192.0.2.255 scope global eth0" ;;
      *) return 1 ;;
    esac
  }
  [[ "$(sbox_primary_ipv4)" == 192.0.2.10 ]] || fail "primary ipv4 fallback skips 169.254"
) || exit 1
ok "default route"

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

# Quoted values and Windows CRLF line endings must parse cleanly.
printf '%s\n' 'SBOX_MASTER="seed"' "SBOX_APPS='nginx sonarr'" $'SBOX_HOSTNAME=host.example.com\r' >"${answers}"
sbox_load_answers "${answers}"
[[ "${SBOX_MASTER}" == seed ]] || fail "double quotes were not removed: ${SBOX_MASTER}"
[[ "${SBOX_APPS}" == "nginx sonarr" ]] || fail "single quotes were not removed: ${SBOX_APPS}"
[[ "${SBOX_HOSTNAME}" == host.example.com ]] || fail "a trailing CR was kept"
[[ "$(sbox_split_apps "${SBOX_APPS}")" == $'nginx\nsonarr' ]] || fail "quoted SBOX_APPS did not split"
unset SBOX_MASTER SBOX_APPS SBOX_HOSTNAME
inline=$(bash -c 'source "$1/install.sh"; parse_answers_inline "$2"; printf "%s|%s|%s" "${SBOX_MASTER}" "${SBOX_APPS}" "${SBOX_HOSTNAME}"' _ "${TOP}" "${answers}")
[[ "${inline}" == "seed|nginx sonarr|host.example.com" ]] || fail "install.sh parses answers differently: ${inline}"
inline_keys=$(bash -c 'source "$1/install.sh"; printf "%s" "${ANSWERS_KEYS}"' _ "${TOP}")
[[ "${inline_keys}" == "${SBOX_ANSWER_KEYS}" ]] || fail "install.sh ANSWERS_KEYS and common.sh SBOX_ANSWER_KEYS differ"
ok "answers quoting"

# A file rewritten by root keeps its mode; its directory is left alone; a
# symlink is refused.
printf '%s\n' 'A=1' >"${work}/mode.env"
chmod 0600 "${work}/mode.env"
sbox_conf_set B 2 "${work}/mode.env"
[[ "$(stat -c %a "${work}/mode.env")" == 600 ]] || fail "sbox_conf_set changed the file mode to $(stat -c %a "${work}/mode.env")"
mkdir -m 0700 "${work}/dir700"
printf '%s\n' 'A=1' >"${work}/dir700/f"
sbox_conf_set B 2 "${work}/dir700/f"
[[ "$(stat -c %a "${work}/dir700")" == 700 ]] || fail "sbox_conf_set changed the directory mode"
ln -s "${work}/mode.env" "${work}/link.env"
if ( sbox_conf_set C 3 "${work}/link.env" >/dev/null 2>&1 ); then
  fail "sbox_conf_set rewrote a symlink"
fi
ok "config file modes"

printf '%s\n' '# keep me' 'A=1' 'DROP=x' 'DROPPED=y' >"${work}/unset.env"
chmod 0600 "${work}/unset.env"
sbox_conf_unset DROP "${work}/unset.env"
[[ "$(cat "${work}/unset.env")" == $'# keep me\nA=1\nDROPPED=y' ]] || fail "sbox_conf_unset: $(cat "${work}/unset.env")"
[[ "$(stat -c %a "${work}/unset.env")" == 600 ]] || fail "sbox_conf_unset changed the file mode"
sbox_conf_unset DROP "${work}/unset.env"
sbox_conf_unset DROP "${work}/no-such.env"
[[ ! -e "${work}/no-such.env" ]] || fail "sbox_conf_unset created a file"
SBOX_DRY_RUN=1 sbox_conf_unset A "${work}/unset.env" >/dev/null 2>&1
grep -qx 'A=1' "${work}/unset.env" || fail "sbox_conf_unset changed a file in a dry run"
ln -s "${work}/unset.env" "${work}/unset-link.env"
if ( sbox_conf_unset A "${work}/unset-link.env" >/dev/null 2>&1 ); then
  fail "sbox_conf_unset rewrote a symlink"
fi
if ( sbox_conf_unset 'A.*' "${work}/unset.env" >/dev/null 2>&1 ); then
  fail "sbox_conf_unset accepted a bad key"
fi
if compgen -G "${work}/.tmp.*" >/dev/null; then fail "sbox_conf_unset left a temporary file"; fi
ok "config key removal"

for pair in "example.com Example.COM" "www.example.com example.com" "example.com a.b.example.com"; do
  read -r a b <<<"${pair}"
  sbox_authelia_domains_overlap "${a}" "${b}" || fail "${a} and ${b} must overlap"
done
for pair in "cdn.example.com www.example.com" "badexample.com example.com" "example.com example.net"; do
  read -r a b <<<"${pair}"
  if sbox_authelia_domains_overlap "${a}" "${b}"; then fail "${a} and ${b} must not overlap"; fi
done
ok "Authelia cookie domain overlap"

mkdir -p "${work}/apt/sources.list.d"
cat >"${work}/apt/sources.list.d/debian.sources" <<'EOF'
Types: deb
URIs: http://security.debian.org/debian-security
Suites: trixie-security
Components: main

Types: deb
URIs: http://mirror.example.com/debian/
Suites: trixie trixie-updates
Components: main
EOF
[[ "$(sbox_debian_mirror_uri "${work}/apt")" == http://mirror.example.com/debian ]] || fail "deb822 mirror: $(sbox_debian_mirror_uri "${work}/apt")"
rm -f "${work}/apt/sources.list.d/debian.sources"
printf '%s\n' 'deb http://security.debian.org/ trixie-security main' 'deb [arch=amd64] http://deb.example.org/debian trixie main' >"${work}/apt/sources.list"
[[ "$(sbox_debian_mirror_uri "${work}/apt")" == http://deb.example.org/debian ]] || fail "one-line mirror: $(sbox_debian_mirror_uri "${work}/apt")"
# A third-party repository that says "debian" in its URI is not the mirror
# (the first VM test showed download.docker.com here).
printf '%s\n' 'Types: deb' 'URIs: https://download.docker.com/linux/debian' 'Suites: trixie' 'Components: stable' >"${work}/apt/sources.list.d/docker.sources"
[[ "$(sbox_debian_mirror_uri "${work}/apt")" == http://deb.example.org/debian ]] || fail "docker.sources taken for the mirror: $(sbox_debian_mirror_uri "${work}/apt")"
rm -f "${work}/apt/sources.list.d/docker.sources"
rm -f "${work}/apt/sources.list"
[[ "$(sbox_debian_mirror_uri "${work}/apt")" == https://deb.debian.org/debian ]] || fail "default mirror"
ok "mirror"

# Password hand-off: read once (stdin without a final newline), park it,
# and a child script asking again gets the parked copy without a prompt.
export SBOX_RUN_DIR="${work}/run"
mkdir -p "${SBOX_RUN_DIR}"
(
  unset SBOX_NONINTERACTIVE SBOX_MASTER_PASSWORD_FILE
  export SBOX_PASSWORD_STDIN=1
  pw=""
  ask_password pw < <(printf '%s' 'stdin-no-newline')
  [[ "${pw}" == stdin-no-newline ]] || exit 11
  sbox_hold_password pw
  pw=""
  [[ "${SBOX_PASSWORD_HELD:-}" == 1 && -z "${SBOX_PASSWORD_STDIN:-}" ]] || exit 12
  held=${SBOX_MASTER_PASSWORD_FILE}
  [[ "$(stat -c %a "${held}")" == 600 ]] || exit 13
  [[ "$(stat -c %a "$(dirname "${held}")")" == 700 ]] || exit 14
  got=$(bash -c 'source "$1"; p=""; ask_password p; printf "%s" "${p}"' _ "${ROOT}/scripts/lib/common.sh" </dev/null)
  [[ "${got}" == stdin-no-newline ]] || exit 15
  sbox_shred_password_file
  [[ ! -e "${held}" && ! -e "$(dirname "${held}")" ]] || exit 16
) || fail "password hand-off (step $?)"
unset SBOX_RUN_DIR
ok "password hand-off"

# sbox-wait-dns (docker.service ExecStartPre): waits for an IPv4 DNS server,
# never fails, gives up after SBOX_WAIT_DNS_SECONDS.
wd() { SBOX_RESOLV_CONF="${work}/resolv.conf" SBOX_WAIT_DNS_SECONDS=$1 bash "${ROOT}/scripts/sbox-wait-dns"; }
printf '%s\n' 'domain example.com' 'nameserver 192.0.2.53' >"${work}/resolv.conf"
[[ -z "$(wd 0)" ]] || fail "wait-dns: an IPv4 server should not wait"
printf '%s\n' 'nameserver 127.0.0.53' >"${work}/resolv.conf"
[[ -z "$(wd 0)" ]] || fail "wait-dns: a local resolver counts as IPv4"
printf '%s\n' '# Generated by dhcpcd' 'nameserver 2001:db8::53' >"${work}/resolv.conf"
out=$(wd 1) || fail "wait-dns must not fail"
grep -q 'Docker starts anyway' <<<"${out}" || fail "wait-dns with only IPv6: ${out}"
rm -f "${work}/resolv.conf"
( sleep 1.5; printf '%s\n' 'nameserver 198.51.100.1' >"${work}/resolv.conf" ) &
out=$(wd 10)
wait
grep -q 'names an IPv4 DNS server after [1-3]s' <<<"${out}" || fail "wait-dns did not notice the DHCP lease: ${out}"
ok "sbox-wait-dns: waits for an IPv4 DNS server (lease arriving later), passes local resolvers, gives up without failing"

# sbox update's choice of release: a final release only follows finals; a
# pre-release also takes newer pre-releases; rc sorts before its final.
pick() { printf '%s\n' "${@:2}" | sbox_update_target "$1"; }
[[ "$(pick v1.9.3 v1.10.0 v1.9.3 v2.0.0-rc.1 v1.2.0+test main)" == v1.10.0 ]] || fail "final follows finals: $(pick v1.9.3 v1.10.0 v2.0.0-rc.1)"
[[ "$(pick v0.1.0-rc.6 v0.1.0-rc.5 v0.1.0-rc.10 v0.1.0-rc.9)" == v0.1.0-rc.10 ]] || fail "rc follows rcs"
[[ "$(pick v0.1.0-rc.10 v0.1.0 v0.1.0-rc.11)" == v0.1.0 ]] || fail "the final wins over its rcs"
[[ "$(pick v0.2.0-rc.1 v0.1.0 v0.1.5)" == v0.2.0-rc.1 ]] || fail "never back to an older final"
[[ "$(pick v1.0.0)" == v1.0.0 ]] || fail "no tags: stay"
sbox_tag_newer v0.1.0 v0.1.0-rc.9 || fail "v0.1.0 is newer than its rc"
if sbox_tag_newer v0.1.0-rc.9 v0.1.0 || sbox_tag_newer v1.0.0 v1.0.0; then fail "sbox_tag_newer"; fi
ok "update target: finals, pre-releases, ordering"

# install.sh stage 1. Run in a fresh bash with set -e, the way install.sh
# runs: a function whose last command is a failed test would stop it.
handoff=$(bash -c 'set -Eeuo pipefail; source "$1/install.sh"; LOCAL=0 DRY=0 PASSWORD_STDIN=0 ANSWERS="" IMPORT_FLAG=""; export_handoff; printf "%s" "${SBOX_STAGE1}${SBOX_LOCAL}${SBOX_DRY_RUN}${SBOX_PASSWORD_STDIN}"' _ "${TOP}")
[[ "${handoff}" == 1000 ]] || fail "export_handoff with no flags: '${handoff}'"

mapfile -t core < <(bash -c 'source "$1/install.sh"; printf "%s\n" "${CORE_FILES[@]}"' _ "${TOP}")
for rel in "${core[@]}"; do
  [[ "${rel}" != install.sh ]] || fail "install.sh must not be in CORE_FILES (SHA256SUMS cannot list it)"
  [[ "${rel}" == VERSION || "${rel}" == REPOSITORY ]] && continue
  [[ -f "${ROOT}/${rel}" ]] || fail "CORE_FILES entry missing from the repo: ${rel}"
done

gitignore_out=$(bash -c '
  source "$1/install.sh"
  load_gitignore "$1"
  shift
  for rel in "$@"; do
    if skip_rel "${rel}"; then printf "skip %s\n" "${rel}"; else printf "keep %s\n" "${rel}"; fi
  done' _ "${TOP}" \
  readme_bot.md private/inventory.md docs/inventory.md .env docker/.env docker/.env.example \
  fail2ban/jail.d/00-ignoreip.local fail2ban/jail.d/00-ignoreip.local.example \
  scripts/x.bak-2026-01-01 dashboard/__pycache__/m.pyc dashboard/.venv/bin/python \
  scripts/sbox install.sh docker/compose.d/sonarr.yml SHA256SUMS VERSION REPOSITORY)
expected_gitignore="skip readme_bot.md
skip private/inventory.md
skip docs/inventory.md
skip .env
skip docker/.env
keep docker/.env.example
skip fail2ban/jail.d/00-ignoreip.local
keep fail2ban/jail.d/00-ignoreip.local.example
skip scripts/x.bak-2026-01-01
skip dashboard/__pycache__/m.pyc
skip dashboard/.venv/bin/python
keep scripts/sbox
keep install.sh
keep docker/compose.d/sonarr.yml
skip SHA256SUMS
skip VERSION
skip REPOSITORY"
[[ "${gitignore_out}" == "${expected_gitignore}" ]] || fail "--local copy filter:"$'\n'"${gitignore_out}"
ok "install.sh stage 1"

# Every app's files ship with it: the install script is in its own list, and
# once the script exists, every file it lists must exist too.
for id in "${SBOX_APP_ORDER[@]}"; do
  # Captured first: grep -q in a pipe would SIGPIPE the writer under pipefail.
  app_files=$(sbox_app_files "${id}")
  grep -qx "scripts/install/${id}.sh" <<<"${app_files}" || fail "apps.conf: ${id} does not list scripts/install/${id}.sh"
  [[ -f "${ROOT}/scripts/install/${id}.sh" ]] || continue
  while IFS= read -r rel; do
    [[ -f "${ROOT}/${rel}" ]] || fail "apps.conf: ${id} lists ${rel}, which is not in the repo"
  done <<<"${app_files}"
done
shopt -s nullglob
for script in "${ROOT}"/scripts/install/*.sh; do
  id=$(basename "${script}" .sh)
  sbox_app_known "${id}" || fail "scripts/install/${id}.sh has no line in apps.conf"
done
shopt -u nullglob
# Every tree file a script names by a fixed path ("${SBOX_ROOT}/x" or
# "$(sbox_root)/x") must reach a server: a server downloads only the core
# files (install.sh's CORE_FILES) and the files of its installed apps, while
# the tests copy the whole tree. v0.1.3 shipped a template that only
# common.sh named, so servers never got it.
fetched=$(
  awk '/^CORE_FILES=\(/ { f = 1; next } f && /^\)/ { exit } f { print $1 }' "${TOP}/install.sh"
  for id in "${SBOX_APP_ORDER[@]}"; do sbox_app_files "${id}"; done
)
named=$(grep -rhoE '(\$\{SBOX_ROOT\}|\$\(sbox_root\))/[A-Za-z0-9_.-]+(/[A-Za-z0-9_.-]+)*' "${ROOT}/scripts" | sed -E 's#^[^/]*/##' | sort -u)
while IFS= read -r rel; do
  [[ -f "${ROOT}/${rel}" ]] || continue
  case "${rel}" in scripts/migrations/*) continue ;; esac # fetched from SHA256SUMS
  grep -qxF "${rel}" <<<"${fetched}" || fail "${rel} is named by a script but listed neither in CORE_FILES nor in any app's files (apps.conf): servers would not get it"
done <<<"${named}"
ok "registry files"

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

help_out=$(bash "${TOP}/install.sh" --help)
[[ "${help_out}" == *--local* ]] || fail "install.sh --help should mention --local"
[[ "${help_out}" == *SBOX_APPS* ]] || fail "install.sh --help should mention SBOX_APPS"
[[ "${help_out}" == *--answers* ]] || fail "install.sh --help should mention --answers"
[[ "${help_out}" == *--import* ]] || fail "install.sh --help should mention --import"
[[ "${help_out}" == *SSH* ]] || fail "install.sh --help should mention SSH"
[[ "${help_out}" == *--resume* ]] || fail "install.sh --help should mention --resume"
bash "${ROOT}/scripts/sbox" --help >/dev/null
bash "${ROOT}/scripts/bootstrap.sh" --help >/dev/null
ok "help"

# main's unpinned install.sh hands over to a release tag (online, so not run
# here); a branch name is refused before any download.
set +e
SBOX_REF=main bash "${TOP}/install.sh" >"${work}/unpin.out" 2>"${work}/unpin.err" </dev/null
unpin_status=$?
set -e
[[ "${unpin_status}" -eq 1 ]] || fail "SBOX_REF=main: status ${unpin_status}"
grep -q 'not a release tag' "${work}/unpin.err" || fail "SBOX_REF=main should be refused as a branch"
if grep -q 'sudo:' "${work}/unpin.err"; then
  fail "unpinned install.sh tried to use sudo"
fi
ok "unpinned install"

set +e
bash "${TOP}/install.sh" --local --password-stdin </dev/null >/dev/null 2>"${work}/pwstdin.err"
pwstdin_status=$?
bash "${ROOT}/scripts/install-stage2.sh" >/dev/null 2>"${work}/stage2.err"
stage2_status=$?
set -e
[[ "${pwstdin_status}" -eq 2 ]] || fail "--password-stdin without --answers: status ${pwstdin_status}"
[[ "${stage2_status}" -eq 2 ]] || fail "install-stage2.sh run directly: status ${stage2_status}"
grep -q 'run install.sh' "${work}/stage2.err" || fail "install-stage2.sh should point at install.sh"
ok "install.sh refusals"

rm -f "${SBOX_CONF}"
list_out=$(bash "${ROOT}/scripts/sbox" list)
[[ "${list_out}" == *jellyfin* ]] || fail "sbox list should mention jellyfin"
[[ "${list_out}" == *webircchat* ]] || fail "sbox list should mention webircchat"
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
# sbox f2b / sbox fail2ban: --help and help reach scripts/sbox-f2b without the
# app being installed; anything else needs the fail2ban marker.
for alias in f2b fail2ban; do
  f2b_help=$(bash "${ROOT}/scripts/sbox" "${alias}" --help) || fail "sbox ${alias} --help failed"
  [[ "${f2b_help}" == *"sbox f2b blacklist"* && "${f2b_help}" == *"sbox f2b whitelist"* ]] || fail "sbox ${alias} --help: ${f2b_help}"
  [[ "$(bash "${ROOT}/scripts/sbox" "${alias}")" == "${f2b_help}" ]] || fail "sbox ${alias} without arguments should print the help"
  [[ "$(bash "${ROOT}/scripts/sbox" "${alias}" help)" == "${f2b_help}" ]] || fail "sbox ${alias} help should print the help"
  set +e
  f2b_out=$(bash "${ROOT}/scripts/sbox" "${alias}" status 2>&1)
  f2b_status=$?
  set -e
  [[ "${f2b_status}" -ne 0 && "${f2b_out}" == *"fail2ban app is not installed"* ]] || fail "sbox ${alias} status without the app: ${f2b_status} ${f2b_out}"
done
# Subcommand groups appear in top-level help as compact overview lines and all
# accept both `help` and `--help`.
top_help=$(bash "${ROOT}/scripts/sbox" help)
for grp in f2b authelia wg rtorrent hostname; do
  [[ "${top_help}" == *"sbox ${grp} "* ]] || fail "sbox help does not list ${grp}"
  [[ "$(bash "${ROOT}/scripts/sbox" "${grp}" help)" == "$(bash "${ROOT}/scripts/sbox" "${grp}" --help)" ]] || fail "sbox ${grp} help differs from --help"
done
ok "sbox commands"

# ~/step_by_step_guide.txt: only the installed apps' steps, numbered in
# order, with the values the compose files and seeds set; never a key.
rm -rf "${SBOX_MARKERS}"
mkdir -p "${SBOX_MARKERS}"
guide() { sbox_guide_render alice /home/alice sbox.example.com; }
out=$(guide)
[[ "${out}" == *"Nothing to connect"* && "${out}" != *"Step 1."* ]] || fail "guide without apps: ${out}"
touch "${SBOX_MARKERS}/sonarr" "${SBOX_MARKERS}/sabnzbd"
out=$(guide)
[[ "${out}" == *"Step 1. Sonarr: download clients"* && "${out}" == *"Step 2. Sonarr: root folder"* ]] || fail "guide steps for sonarr + sabnzbd: ${out}"
[[ "${out}" == *"Step 3. Sonarr: skip releases with program files"* && "${out}" != *"Step 4."* ]] || fail "guide: optional Sonarr step"
[[ "${out}" == *"Category:         sonarr (sbox-pack created"* && "${out}" == *"~/docker/sabnzbd/sabnzbd.ini"* ]] || fail "guide: SABnzbd values"
[[ "${out}" == *'Must Not Contain: /\.(exe|iso|img|scr|lnk|com|bat|cmd|zipx)$/i'* ]] || fail "guide: release profile pattern"
[[ "${out}" != *"Port:             6789"* && "${out}" == *"sonarr (SABnzbd / NZBGet), Prowlarr's get prowlarr"* ]] || fail "guide: NZBGet without the app, or the category line"
[[ "${out}" != *qBittorrent* && "${out}" != *Prowlarr:* && "${out}" != *"Nothing to connect"* ]] || fail "guide lists apps that are not installed"
for a in prowlarr flaresolverr qbittorrent rtorrent qui; do touch "${SBOX_MARKERS}/${a}"; done
out=$(guide)
for want in "Step 1. qui: switch the sign-in to a real certificate" "Step 9. ruTorrent: browser add-on (Torrent to Web)" "Step 10. qui: connect qBittorrent" "Step 6. Prowlarr: download clients (optional)" \
  "Host:             http://flaresolverr:8191/" \
  "Category:         tv-sonarr" "Default Category: prowlarr" \
  "Prowlarr Server:  http://prowlarr:9696/prowlarr" "Sonarr Server:    http://sonarr:8989/sonarr" \
  "Port:             10767" "Url Path:         RPC2" "Username:         alice" "/home/alice/tv" \
  "https://sbox.example.com/prowlarr/" "Credentials:  ~/rtorrent-door.txt"; do
  [[ "${out}" == *"${want}"* ]] || fail "guide misses: ${want}"
done
underlines=$(grep -c '^Step ' <<<"${out}")
[[ "${underlines}" -eq 10 ]] || fail "guide has ${underlines} steps, not 10"
[[ "${out}" != *"Ratio Rules"* ]] || fail "guide: unexpected Ratio Rules section in generated guide"
# Every heading is underlined to its own length.
awk '/^Step [0-9]+\. / { h = length($0); getline; if (length($0) != h || $0 !~ /^-+$/) bad = 1 } END { exit bad }' <<<"${out}" || fail "guide headings not underlined"
! grep -Eq '[0-9a-f]{32}' <<<"${out}" || fail "the guide contains something like a key"
# NZBGet alone is a download client as well, for Sonarr and for Prowlarr.
rm -f "${SBOX_MARKERS}"/{sabnzbd,qbittorrent,rtorrent,qui,flaresolverr}
touch "${SBOX_MARKERS}/nzbget"
out=$(guide)
[[ "${out}" == *". Sonarr: download clients"* && "${out}" == *". Prowlarr: download clients (optional)"* ]] || fail "guide: no download client steps with nzbget only"
for want in "Host:             nzbget" "Port:             6789" "Username:         (empty: delete what is filled in there" \
  "Category:         sonarr (sbox-pack created this category in NZBGet" "Default Category: prowlarr (sbox-pack created this category in NZBGet"; do
  [[ "${out}" == *"${want}"* ]] || fail "guide with nzbget misses: ${want}"
done
# The extensions are installed with a new NZBGet: no manual step for them.
[[ "${out}" != *ExtendedUnpacker* && "${out}" != *"Extension Manager"* ]] || fail "guide: a manual NZBGet extension step is still there"
[[ "${out}" != *"sabnzbd.ini"* ]] || fail "guide lists SABnzbd without the app"
[[ "$(sbox_dash_links)" == $'/nzbget/|NZBGet|nzbget\n/prowlarr/|Prowlarr|prowlarr\n/sonarr/|Sonarr|sonarr' ]] || fail "dashboard links with nzbget: $(sbox_dash_links)"
# With nginx installed: Authelia 2FA step reflects one_factor vs two_factor.
touch "${SBOX_MARKERS}/nginx"
out=$(guide)
[[ "${out}" == *"Step 1. Web login & 2FA (Authelia): enable TOTP"* && "${out}" == *"sudo sbox authelia totp"* ]] || fail "guide with nginx (1FA): ${out}"
SBOX_CONF="${work}/guide-sbox.conf"
printf 'SBOX_AUTHELIA_POLICY=two_factor\n' >"${SBOX_CONF}"
out=$(guide)
[[ "${out}" == *"Step 1. Web login & 2FA (Authelia) (already enabled)"* && "${out}" == *"sudo sbox authelia totp-off"* ]] || fail "guide with nginx (2FA): ${out}"
rm -f "${SBOX_CONF}"
# SFTPGo and qui sign in through Authelia and trust the self-signed placeholder
# until Let's Encrypt is there: the guide says so, and stops saying it once
# certbot manages a certificate for the web host (SBOX_LE_DIR/renewal/<host>.conf).
rm -rf "${SBOX_MARKERS}"
mkdir -p "${SBOX_MARKERS}"
touch "${SBOX_MARKERS}/sftpgo"
export SBOX_LE_DIR="${work}/letsencrypt"
out=$(guide)
[[ "${out}" == *"Step 1. SFTPGo: switch the sign-in to a real certificate"* && "${out}" == *"sudo sbox install letsencrypt"* &&
  "${out}" == *"temporary self-signed certificate"* ]] || fail "guide with sftpgo, no Let's Encrypt: ${out}"
[[ "${out}" != *qui* ]] || fail "guide names qui without the app: ${out}"
touch "${SBOX_MARKERS}/qui"
out=$(guide)
[[ "${out}" == *"Step 1. SFTPGo and qui: switch the sign-in to a real certificate"* && "${out}" == *'("Sign in with OpenID" and "OpenID Connect")'* ]] ||
  fail "guide with sftpgo and qui, no Let's Encrypt: ${out}"
mkdir -p "${SBOX_LE_DIR}/renewal"
: >"${SBOX_LE_DIR}/renewal/sbox.example.com.conf"
out=$(guide)
[[ "${out}" != *"SFTPGo"* && "${out}" != *"OpenID"* && "${out}" != *"sbox install letsencrypt"* && "${out}" == *"Nothing to connect"* ]] || fail "guide with sftpgo and Let's Encrypt: ${out}"
unset SBOX_LE_DIR
rm -rf "${SBOX_MARKERS}"
ok "step-by-step guide: only installed apps, numbered, exact values, no keys, Authelia 1FA/2FA state, SFTPGo's and qui's Let's Encrypt hint"

# Which apps ask for the master password: qui signs in through Authelia, as
# SFTPGo does, so its install and sbox logins must not ask. Every app with a
# login is in one of the two groups.
for a in qui sftpgo sonarr; do
  ! sbox_app_needs_password "${a}" || fail "${a} asks for the master password"
done
for a in jellyfin qbittorrent; do
  sbox_app_needs_password "${a}" || fail "${a} does not ask for the master password"
done
for a in ${SBOX_LOGIN_APPS}; do
  [[ " ${SBOX_LOGIN_PW_APPS} ${SBOX_SSO_APPS} " == *" ${a} "* ]] || fail "${a} is in no login group"
done
[[ "$(sbox_app_field qui files)" == *scripts/update/qui.sh* ]] || fail "apps.conf: qui without its update hook"
ok "login groups: qui and SFTPGo without the master password"

# ~/rollback_steps.txt: rendered for a single-step version rollback, with and
# without migration-specific undo steps.
rb_migs="${work}/rb-migs"
rb_extra="${work}/rb-extra"
: >"${rb_migs}"
: >"${rb_extra}"
out=$(sbox_rollback_render v0.1.45 v0.1.46 alice sbox.example.com "${rb_migs}" "${rb_extra}")
[[ "${out}" == *"sbox-pack: rollback steps (v0.1.46 -> v0.1.45)"* && "${out}" == *"sudo sbox rollback"* && "${out}" == *"No config migrations ran"* ]] || fail "rollback guide without migrations: ${out}"
printf '0034-authelia.sh\n' >"${rb_migs}"
SBOX_ROLLBACK_EXTRA="${rb_extra}" sbox_rollback_add "Undo 0034-authelia.sh" <<'EOF'
  sudo systemctl disable --now authelia.service
EOF
out=$(sbox_rollback_render v0.1.45 v0.1.46 alice sbox.example.com "${rb_migs}" "${rb_extra}")
[[ "${out}" == *"- 0034-authelia.sh"* && "${out}" == *"Undo 0034-authelia.sh"* && "${out}" == *"sudo systemctl disable --now authelia.service"* ]] || fail "rollback guide with migration steps: ${out}"
rm -f "${rb_migs}" "${rb_extra}"
ok "rollback guide: renders version pair, migrations, and migration undo steps"

# Authelia's OpenID Connect client secret digest (shape; test-container.sh
# lets `authelia crypto hash validate` check it) and the placeholder
# certificate's names (dot-less hosts also get <host>.local, which Authelia's
# cookie domain and SFTPGo's and qui's TLS check use).
h1=$(printf '%s\n' 'secret-one' | sbox_authelia_pbkdf2_stdin)
h2=$(printf '%s\n' 'secret-one' | sbox_authelia_pbkdf2_stdin)
[[ "${h1}" =~ ^\$pbkdf2-sha512\$310000\$[A-Za-z0-9./]{22}\$[A-Za-z0-9./]{86}$ ]] || fail "pbkdf2 digest shape: ${h1}"
[[ "${h1}" != "${h2}" ]] || fail "pbkdf2 digests share a salt"
python3 -I - "${h1}" <<'PYEOF2' || fail "pbkdf2 digest does not match its secret"
import base64, hashlib, sys
_, alg, rounds, salt, digest = sys.argv[1].split("$")
def b(x):
    return base64.b64decode(x.replace(".", "+") + "=" * (-len(x) % 4))
assert alg == "pbkdf2-sha512"
assert hashlib.pbkdf2_hmac("sha512", b"secret-one", b(salt), int(rounds), 64) == b(digest)
PYEOF2
[[ "$(sbox_selfsigned_san sboxvm)" == "DNS:sboxvm,DNS:sboxvm.local" ]] || fail "san of a dot-less host: $(sbox_selfsigned_san sboxvm)"
[[ "$(sbox_selfsigned_san sbox.example.com)" == "DNS:sbox.example.com" ]] || fail "san of an FQDN"
[[ "$(sbox_selfsigned_san 192.0.2.7)" == "IP:192.0.2.7" ]] || fail "san of an address"
# A placeholder certificate of a dot-less host names <host>.local; one made
# before OpenID Connect is replaced once, a name with a dot is left alone.
export SBOX_NGINX_SSL="${work}/ssl"
sbox_nginx_selfsigned sboxvm >/dev/null
openssl x509 -noout -ext subjectAltName -in "${SBOX_NGINX_SSL}/sboxvm/fullchain.pem" | grep -qF 'DNS:sboxvm.local' || fail "placeholder certificate lacks DNS:sboxvm.local"
sbox_cert_selfsigned "${SBOX_NGINX_SSL}/sboxvm/fullchain.pem" || fail "placeholder certificate is not seen as self-signed"
! sbox_nginx_selfsigned_san_fix sboxvm >/dev/null || fail "a placeholder with the .local name was replaced"
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 30 -subj /CN=oldbox -addext subjectAltName=DNS:oldbox \
  -keyout "${work}/old.key" -out "${work}/old.pem" >/dev/null 2>&1
mkdir -p "${SBOX_NGINX_SSL}/oldbox"
cp "${work}/old.key" "${SBOX_NGINX_SSL}/oldbox/key.pem"
cp "${work}/old.pem" "${SBOX_NGINX_SSL}/oldbox/fullchain.pem"
sbox_nginx_selfsigned_san_fix oldbox >/dev/null || fail "an old placeholder certificate was not replaced"
openssl x509 -noout -ext subjectAltName -in "${SBOX_NGINX_SSL}/oldbox/fullchain.pem" | grep -qF 'DNS:oldbox.local' || fail "the replaced placeholder lacks DNS:oldbox.local"
mkdir -p "${SBOX_NGINX_SSL}/box.example.com"
cp "${work}/old.key" "${SBOX_NGINX_SSL}/box.example.com/key.pem"
cp "${work}/old.pem" "${SBOX_NGINX_SSL}/box.example.com/fullchain.pem"
! sbox_nginx_selfsigned_san_fix box.example.com >/dev/null || fail "a certificate of a host with a dot was replaced"
cmp -s "${work}/old.pem" "${SBOX_NGINX_SSL}/box.example.com/fullchain.pem" || fail "a certificate of a host with a dot changed"
unset SBOX_NGINX_SSL
ok "OIDC client secret digest, placeholder certificate names (.local, one-time fix)"

# SABnzbd 5.2.0's nginx location: version compare, version from the
# container's labels (stub docker) or its API (stub curl), the template that
# follows, and the sync (--if-unmodified keeps a hand edit).
for pair in "5.2.0 5.2.0" "5.2.0-ls287 5.2.0" "v5.2.0 5.2.0" "5.2.0RC1 5.2.0" "5.2.1 5.2.0" "5.10.0 5.2.0" \
  "6.0.0 5.2.0" "5.2 5.2.0" "05.02.00 5.2.0" "Linuxserver.io version:- 5.2.0-ls287 5.2.0"; do
  sbox_version_ge "${pair% *}" "${pair##* }" || fail "version ${pair% *} should be >= ${pair##* }"
done
for pair in "5.1.3 5.2.0" "5.1.99 5.2.0" "5.1.3-ls285 5.2.0" "4.5.1 5.2.0" "5.1 5.2.0" "x 5.2.0" " 5.2.0" "5.2.0 x" "5.2.0 "; do
  if sbox_version_ge "${pair% *}" "${pair##* }"; then fail "version '${pair% *}' should not be >= '${pair##* }'"; fi
done
mkdir -p "${work}/bin" "${work}/nginx"
cat >"${work}/bin/docker" <<'STUB'
#!/bin/sh
[ -z "${STUB_DOCKER_GONE:-}" ] || { echo "Error: No such container: sabnzbd" >&2; exit 1; }
case "$*" in
  *org.opencontainers.image.version*) printf '%s\n' "${STUB_OCI:-<no value>}" ;;
  *build_version*) printf '%s\n' "${STUB_BUILD:-<no value>}" ;;
  *) exit 1 ;;
esac
STUB
cat >"${work}/bin/curl" <<'STUB'
#!/bin/sh
[ -n "${STUB_CURL:-}" ] || exit 7
printf '%s\n' "${STUB_CURL}"
STUB
chmod +x "${work}/bin/docker" "${work}/bin/curl"
old_sab="${ROOT}/nginx/apps/sabnzbd.conf"
new_sab="${ROOT}/nginx/templates/sabnzbd-5.2.conf"
(
  export PATH="${work}/bin:${PATH}"
  unset STUB_OCI STUB_BUILD STUB_CURL STUB_DOCKER_GONE
  sv() { sbox_sabnzbd_version || printf 'unknown\n'; }
  [[ "$(STUB_OCI=5.1.3-ls285 sv)" == 5.1.3 ]] || fail "sabnzbd version from the OCI label (5.1.3)"
  [[ "$(STUB_OCI=5.1.3-ls285 sbox_sabnzbd_nginx_src)" == "${old_sab}" ]] || fail "SABnzbd 5.1.3 got the 5.2 location"
  [[ "$(STUB_OCI=5.2.0-ls287 sv)" == 5.2.0 ]] || fail "sabnzbd version from the OCI label (5.2.0)"
  [[ "$(STUB_OCI=5.2.0-ls287 sbox_sabnzbd_nginx_src)" == "${new_sab}" ]] || fail "SABnzbd 5.2.0 did not get the 5.2 location"
  [[ "$(STUB_BUILD='Linuxserver.io version:- 5.2.0-ls287 Build-date:- 2026-12-01T10:00:00+00:00' sv)" == 5.2.0 ]] || fail "sabnzbd version from build_version"
  [[ "$(STUB_BUILD='Linuxserver.io version:- nightly Build-date:- 2026.12.01' sv)" == unknown ]] || fail "build_version's date was taken as a version"
  [[ "$(STUB_DOCKER_GONE=1 sv)" == unknown ]] || fail "a missing container gave a version"
  [[ "$(STUB_DOCKER_GONE=1 sbox_sabnzbd_nginx_src)" == "${old_sab}" ]] || fail "an unknown version got the 5.2 location"
  [[ "$(STUB_DOCKER_GONE=1 STUB_CURL='{"version": "5.2.1"}' sv)" == 5.2.1 ]] || fail "sabnzbd version from its API"
  [[ "$(STUB_OCI=custom STUB_CURL='{"version": "5.1.2"}' sv)" == 5.1.2 ]] || fail "sabnzbd version from its API (labels without a version)"

  # The sync, with nginx's file, reload and files.sha256 in the scratch dir.
  export SBOX_SABNZBD_NGINX_CONF="${work}/nginx/sabnzbd.conf" SBOX_FILES_DB="${work}/files.sha256"
  conf=${SBOX_SABNZBD_NGINX_CONF}
  sbox_install_file() { cp -- "$1" "$2"; sbox_file_record "$2"; }
  sbox_nginx_reload() { printf 'reload\n' >>"${work}/reloads"; }
  reloads() { if [[ -f "${work}/reloads" ]]; then wc -l <"${work}/reloads"; else printf '0\n'; fi; }
  sync() { sbox_sabnzbd_nginx_sync "$@" 2>>"${work}/sync.log"; }
  sbox_install_file "${old_sab}" "${conf}"
  export STUB_OCI=5.2.0-ls287
  sync
  cmp -s "${old_sab}" "${conf}" && [[ "$(reloads)" == 0 ]] || fail "sabnzbd nginx sync ran without the sabnzbd app"
  mkdir -p "${SBOX_MARKERS}"
  touch "${SBOX_MARKERS}/sabnzbd"
  sync
  cmp -s "${new_sab}" "${conf}" && [[ "$(reloads)" == 1 ]] || fail "sabnzbd nginx sync: 5.2.0 did not get the 5.2 location"
  sync
  [[ "$(reloads)" == 1 ]] || fail "sabnzbd nginx sync reloaded nginx with nothing to change"
  STUB_OCI=5.1.3-ls285 sync --if-unmodified
  cmp -s "${old_sab}" "${conf}" && [[ "$(reloads)" == 2 ]] || fail "sabnzbd nginx sync --if-unmodified did not switch an unedited 5.2 location back"
  { cat "${new_sab}"; printf '# my own line\n'; } >"${conf}"
  cp -- "${conf}" "${work}/edited.conf"
  sync --if-unmodified
  cmp -s "${work}/edited.conf" "${conf}" && [[ "$(reloads)" == 2 ]] || fail "sabnzbd nginx sync --if-unmodified replaced a hand-edited file"
  grep -q 'changed by hand' "${work}/sync.log" || fail "sabnzbd nginx sync did not say why it kept the file"
  STUB_DOCKER_GONE=1 sync --if-unmodified
  cmp -s "${work}/edited.conf" "${conf}" || fail "sabnzbd nginx sync --if-unmodified changed the file with an unknown version"
  sbox_install_file "${old_sab}" "${conf}"
  STUB_DOCKER_GONE=1 sync --if-unmodified
  cmp -s "${old_sab}" "${conf}" && [[ "$(reloads)" == 2 ]] || fail "sabnzbd nginx sync --if-unmodified acted on an unknown version"
  # Unknown version leaves the current file alone even without --if-unmodified.
  sbox_install_file "${new_sab}" "${conf}"
  STUB_DOCKER_GONE=1 sync
  cmp -s "${new_sab}" "${conf}" && [[ "$(reloads)" == 2 ]] || fail "sabnzbd nginx sync acted on an unknown version"
  # An older sbox-pack template, unedited (its checksum is the recorded one).
  { cat "${old_sab}"; printf '# from an older release\n'; } >"${conf}"
  sbox_file_record "${conf}"
  sync --if-unmodified
  cmp -s "${new_sab}" "${conf}" && [[ "$(reloads)" == 3 ]] || fail "sabnzbd nginx sync --if-unmodified kept an unedited file of an older release"
  # Without --if-unmodified (a new image, the migration) a hand edit is replaced.
  cp -- "${work}/edited.conf" "${conf}"
  STUB_OCI=5.1.3-ls285 sync
  cmp -s "${old_sab}" "${conf}" && [[ "$(reloads)" == 4 ]] || fail "sabnzbd nginx sync did not switch a hand-edited file for a new version"
  rm -f "${SBOX_MARKERS}/sabnzbd"
) || exit 1
for f in "${old_sab}" "${new_sab}"; do
  grep -Fqx '    proxy_redirect http://127.0.0.1:65080/ /;' "${f}" || fail "${f##*/}: no http proxy_redirect"
done
for line in '    proxy_redirect https://127.0.0.1:65080/ /;' "    sub_filter 'https://127.0.0.1:65080/' '/';" '    proxy_set_header Forwarded "";'; do
  grep -Fqx "${line}" "${new_sab}" || fail "sabnzbd-5.2.conf lacks: ${line}"
  if grep -Fqx "${line}" "${old_sab}"; then fail "nginx/apps/sabnzbd.conf changed: ${line}"; fi
done
diff <(grep -v '^#' "${old_sab}") <(grep -v '^#' "${new_sab}" | grep -Fvx -e '    proxy_redirect https://127.0.0.1:65080/ /;' -e "    sub_filter 'https://127.0.0.1:65080/' '/';" -e '    proxy_set_header Forwarded "";') >/dev/null ||
  fail "sabnzbd-5.2.conf differs from nginx/apps/sabnzbd.conf in more than its three 5.2 lines"
ok "SABnzbd 5.2 nginx location: version compare, version from labels/API, template choice, sync (--if-unmodified keeps a hand edit)"


# --- an install that did not finish: install-pending, sbox resume ---
export SBOX_PENDING="${work}/pending-stage"
export SBOX_SYSTEMD_DIR="${work}/no-systemd"
rm -rf "${SBOX_MARKERS}" "${SBOX_PENDING}" "${SBOX_STATE}"
mkdir -p "${SBOX_MARKERS}"
pending_file="${SBOX_INSTALL_PENDING}"
[[ "${pending_file}" == "${SBOX_STATE}/install-pending" ]] || fail "install-pending default path: ${pending_file}"
if sbox_install_pending_exists; then fail "install-pending exists before any write"; fi
if sbox_install_pending_is_first; then fail "install-pending reports first without a file"; fi
[[ -z "$(sbox_install_pending_apps)" ]] || fail "install-pending apps without a file"
sbox_install_pending_write install qbittorrent
sbox_install_pending_exists || fail "install-pending was not written"
[[ "$(head -n 1 "${pending_file}")" == '# mode=install' ]] || fail "install-pending line 1: $(head -n 1 "${pending_file}")"
[[ "$(stat -c '%a' "${pending_file}")" == 644 ]] || fail "install-pending mode: $(stat -c '%a' "${pending_file}")"
if sbox_install_pending_is_first; then fail "mode=install reported as first"; fi
apps_out=$(sbox_install_pending_apps)
for a in base docker nginx qbittorrent; do
  grep -qx "${a}" <<<"${apps_out}" || fail "install-pending lacks ${a}: ${apps_out}"
done
[[ "$(grep -c . <<<"${apps_out}")" == "$(sort -u <<<"${apps_out}" | grep -c .)" ]] || fail "install-pending lists an app twice"
# A line that is no known app (or a comment, or blank) is skipped.
printf '\n# a comment\nnosuchapp\n' >>"${pending_file}"
grep -qx nosuchapp <(sbox_install_pending_apps) && fail "install-pending apps listed an unknown id"
# A second write merges: mode=first wins, apps are the union.
sbox_install_pending_write first sonarr
sbox_install_pending_is_first || fail "mode=first was not set"
[[ "$(head -n 1 "${pending_file}")" == '# mode=first' ]] || fail "merged line 1"
apps_out=$(sbox_install_pending_apps)
for a in base qbittorrent sonarr; do
  grep -qx "${a}" <<<"${apps_out}" || fail "merged install-pending lacks ${a}: ${apps_out}"
done
grep -q nosuchapp "${pending_file}" && fail "rewrite kept an unknown id"
# ... and a later "install" write must not turn first back into install.
sbox_install_pending_write install prowlarr
sbox_install_pending_is_first || fail "mode=first was lost by an install write"
grep -qx prowlarr <(sbox_install_pending_apps) || fail "install write dropped its app"
# remaining = not installed yet
touch "${SBOX_MARKERS}/base" "${SBOX_MARKERS}/docker"
rem_out=$(sbox_install_pending_remaining)
grep -qx base <<<"${rem_out}" && fail "remaining lists an installed app"
grep -qx sonarr <<<"${rem_out}" || fail "remaining lacks sonarr: ${rem_out}"
# clear_if_done keeps the file while an app is missing, clear removes it.
sbox_install_pending_clear_if_done
sbox_install_pending_exists || fail "clear_if_done removed the file with apps left"
sbox_install_pending_clear
if sbox_install_pending_exists; then fail "install-pending was not cleared"; fi
sbox_install_pending_write install sonarr
while IFS= read -r a; do touch "${SBOX_MARKERS}/${a}"; done < <(sbox_install_pending_apps)
sbox_install_pending_clear_if_done
if sbox_install_pending_exists; then fail "clear_if_done kept a finished install"; fi
if (sbox_install_pending_write bogus sonarr) 2>/dev/null; then fail "install-pending accepted mode bogus"; fi
# staged finish files
if sbox_has_staged_finish; then fail "staged finish without files"; fi
mkdir -p "${SBOX_PENDING}"
touch "${SBOX_PENDING}/nftables.conf"
sbox_has_staged_finish || fail "staged nftables.conf not seen"
rm -f "${SBOX_PENDING}/nftables.conf"
touch "${SBOX_PENDING}/sshd-10-sbox.conf"
sbox_has_staged_finish || fail "staged sshd drop-in not seen"
rm -rf "${SBOX_PENDING}"
ok "install-pending helpers"

# sbox resume / sbox list. The OS check and the root check cannot be faked
# from outside, so these run a scratch copy of the manager whose library
# reads a Debian 13 os-release in the scratch folder, with an `id` that says
# root. Nothing is installed: only --help and --dry-run reach any work.
resume_help=$(bash "${ROOT}/scripts/sbox" resume --help)
[[ "${resume_help}" == *"sbox resume"* && "${resume_help}" == *--dry-run* ]] || fail "sbox resume --help: ${resume_help}"
[[ "$(bash "${ROOT}/scripts/sbox" --help)" == *"sbox resume"* ]] || fail "sbox --help does not list resume"
set +e
bash "${ROOT}/scripts/sbox" resume >"${work}/resume.out" 2>"${work}/resume.err"
resume_status=$?
set -e
[[ "${resume_status}" -eq 2 ]] || fail "sbox resume without root status ${resume_status}"
scratch="${work}/resume-tree"
mkdir -p "${scratch}/scripts/lib" "${work}/fakebin"
cp -- "${ROOT}/scripts/sbox" "${ROOT}/scripts/apps.conf" "${scratch}/scripts/"
cp "${ROOT}"/scripts/lib/{docker,web,security,dashboard,hostname,backup}.sh "${scratch}/scripts/lib/"
sed "s#file=\${1:-/etc/os-release}#file=\${1:-${work}/os-release}#" "${ROOT}/scripts/lib/common.sh" >"${scratch}/scripts/lib/common.sh"
grep -q "${work}/os-release" "${scratch}/scripts/lib/common.sh" || fail "could not point the scratch library at a fake os-release"
printf 'ID=debian\nVERSION_ID="13"\nVERSION_CODENAME=trixie\n' >"${work}/os-release"
# The $ in the stub are for the stub's own shell.
# shellcheck disable=SC2016
printf '#!/bin/sh\nif [ "$#" -eq 1 ] && [ "$1" = -u ]; then echo 0; else exec /usr/bin/id "$@"; fi\n' >"${work}/fakebin/id"
chmod 0755 "${work}/fakebin/id"
printf 'SBOX_MASTER=alice\n' >"${SBOX_CONF}"
resume() { PATH="${work}/fakebin:${PATH}" SBOX_ROOT="${scratch}" bash "${scratch}/scripts/sbox" "$@"; }
rm -rf "${SBOX_MARKERS}"
mkdir -p "${SBOX_MARKERS}"
rm -f "${pending_file}"
out=$(resume resume 2>&1) || fail "sbox resume with nothing pending failed: ${out}"
[[ "${out}" == *"No unfinished install to resume."* ]] || fail "sbox resume with nothing pending: ${out}"
# Staged firewall/SSH files alone count only where systemd runs.
mkdir -p "${SBOX_PENDING}"
touch "${SBOX_PENDING}/sshd-10-sbox.conf"
out=$(resume resume --dry-run 2>&1) || fail "sbox resume (staged, no systemd) failed: ${out}"
[[ "${out}" == *"No unfinished install to resume."* ]] || fail "staged files without systemd are not unfinished: ${out}"
mkdir -p "${SBOX_SYSTEMD_DIR}"
out=$(resume resume --dry-run 2>&1) || fail "sbox resume --dry-run (staged, systemd) failed: ${out}"
[[ "${out}" == *"only the final setup would run"* ]] || fail "sbox resume --dry-run with staged files only: ${out}"
rm -rf "${SBOX_PENDING}" "${SBOX_SYSTEMD_DIR}"
sbox_install_pending_write install sonarr
cp -- "${pending_file}" "${work}/pending.before"
out=$(resume resume --dry-run 2>&1) || fail "sbox resume --dry-run failed: ${out}"
[[ "${out}" == *"Would install:"* && "${out}" == *sonarr* && "${out}" == *"Would run the final setup"* ]] || fail "sbox resume --dry-run: ${out}"
cmp -s "${pending_file}" "${work}/pending.before" || fail "sbox resume --dry-run changed install-pending"
[[ -z "$(ls -A "${SBOX_MARKERS}")" ]] || fail "sbox resume --dry-run wrote a marker"
# sbox list: a note only while an install is pending, otherwise unchanged.
list_pending=$(bash "${ROOT}/scripts/sbox" list)
[[ "${list_pending}" == *"An install did not finish"* && "${list_pending}" == *"sudo sbox resume"* ]] || fail "sbox list shows no pending note: ${list_pending}"
[[ "${list_pending}" == *"still to install"* ]] || fail "sbox list note lacks the remaining apps: ${list_pending}"
sbox_install_pending_clear
list_clean=$(bash "${ROOT}/scripts/sbox" list)
[[ "${list_clean}" != *"did not finish"* && "${list_clean}" != *"sbox resume"* ]] || fail "sbox list shows a note without a pending install: ${list_clean}"
[[ "${list_pending%%$'\n\n'An install*}" == "${list_clean}" ]] || fail "sbox list output changed beyond the pending note"
ok "sbox resume and the list note"

# install.sh knows the pending file (its own path variable).
(
  # shellcheck source=/dev/null
  source "${TOP}/install.sh"
  SBOX_INSTALL_PENDING="${work}/ip-test"
  if install_pending; then exit 1; fi
  : >"${SBOX_INSTALL_PENDING}"
  install_pending
) || fail "install.sh install_pending"
ok "install.sh --resume helpers"

# SBOX_WAIT_FACTOR multiplies the container waits; a container that never
# came up shows its log and names sbox resume.
(
  n=0
  sleep() { n=$((n + 1)); }
  _sbox_wait_file "${work}/never-there" 2 || true
  [[ "${n}" == 2 ]] || fail "_sbox_wait_file without a factor slept ${n} times"
  n=0
  SBOX_WAIT_FACTOR=3 _sbox_wait_file "${work}/never-there" 2 || true
  [[ "${n}" == 6 ]] || fail "SBOX_WAIT_FACTOR=3 slept ${n} times, not 6"
  n=0
  SBOX_WAIT_FACTOR=0 _sbox_wait_file "${work}/never-there" 2 || true
  [[ "${n}" == 2 ]] || fail "SBOX_WAIT_FACTOR=0 must be ignored (slept ${n} times)"
  n=0
  SBOX_WAIT_FACTOR=abc _sbox_wait_file "${work}/never-there" 2 || true
  [[ "${n}" == 2 ]] || fail "SBOX_WAIT_FACTOR=abc must be ignored (slept ${n} times)"
  n=0
  curl() { printf '503'; }
  SBOX_WAIT_FACTOR=2 _sbox_wait_url "http://127.0.0.1:1/x" 3 || true
  [[ "${n}" == 6 ]] || fail "SBOX_WAIT_FACTOR=2 slept ${n} times for _sbox_wait_url, not 6"
  docker() { printf 'listening failed\nsecond line\n'; }
  msg=$( (_sbox_container_wait_fail sonarr "Sonarr did not start.") 2>&1 ) && fail "_sbox_container_wait_fail returned"
  [[ "${msg}" == *"  listening failed"* && "${msg}" == *"Sonarr did not start."* ]] || fail "container log not shown: ${msg}"
  [[ "${msg}" == *"sudo sbox resume"* && "${msg}" == *"sudo sbox install sonarr"* ]] || fail "no resume hint: ${msg}"
) || exit 1
ok "container wait factor and diagnostics"

# sbox_apps_load / _sbox_trim_var and sbox_dash_containers with an unprimed
# registry (SBOX_APPS_LOADED=0, as in `sbox update --continue`).
(
  val=$' \t  hello world  \t '
  _sbox_trim_var val
  [[ "${val}" == "hello world" ]] || fail "_sbox_trim_var: '${val}'"
  empty=$'  \t  '
  _sbox_trim_var empty
  [[ -z "${empty}" ]] || fail "_sbox_trim_var empty: '${empty}'"

  export SBOX_MARKERS="${work}/dash-markers"
  mkdir -p "${SBOX_MARKERS}"
  for a in base nginx docker dashboard sonarr webircchat vsftpd; do
    : >"${SBOX_MARKERS}/${a}"
  done
  SBOX_APPS_LOADED=0
  got=$(sbox_dash_containers)
  [[ "${got}" == $'sonarr\nwebircchat' ]] || fail "sbox_dash_containers unprimed: ${got}"
  SBOX_APPS_LOADED=0
  sbox_dash_render_config "${work}/dash-config.toml"
  sbox_dash_render_sudoers "${work}/dash-sudoers"
  grep -q 'name = "webircchat"' "${work}/dash-config.toml" || fail "dash-config.toml lacks webircchat"
  grep -q 'sbox-container@restart-webircchat.service' "${work}/dash-sudoers" || fail "dash-sudoers lacks webircchat"
) || exit 1
ok "in-place trim and unprimed dashboard container rendering"

# sbox-container's locks: real script, stubs for root, runuser and the status
# writer's docker. The runuser stub reports that it started and then waits for
# ${work}/lock/go, so an action stays "running" as long as the test needs.
(
  d="${work}/lock"
  mkdir -p "${d}/bin" "${d}/markers" "${d}/docker"
  touch "${d}/markers/sonarr" "${d}/markers/prowlarr"
  printf '%s\n' '#!/bin/sh' 'echo 0' >"${d}/bin/id"
  printf '%s\n' '#!/bin/sh' 'exit 0' >"${d}/bin/docker"
  cat >"${d}/bin/runuser" <<'EOF'
#!/bin/sh
for app; do :; done
: >"${LOCK_DIR}/started-${app}"
n=0
until [ -e "${LOCK_DIR}/go" ] || [ "${n}" -ge 200 ]; do sleep 0.05; n=$((n + 1)); done
EOF
  chmod 0755 "${d}"/bin/*
  export LOCK_DIR="${d}" SBOX_RUN_STATE="${d}/run" SBOX_MARKERS="${d}/markers" SBOX_DOCKER_DIR="${d}/docker" \
    SBOX_DOCKER_STATUS="${d}/run/docker-status.json" PATH="${d}/bin:${PATH}"
  container() { bash "${ROOT}/scripts/sbox-container" --instance "$1" >"${d}/$1.out" 2>&1; }
  wait_started() {
    local n
    for ((n = 0; n < 200; n++)); do
      [[ ! -e "${d}/started-$1" ]] || return 0
      sleep 0.05
    done
    fail "the action on $1 did not start: $(cat "${d}"/*.out)"
  }

  container stop-sonarr &
  sonarr=$!
  wait_started sonarr
  container stop-prowlarr &
  prowlarr=$!
  wait_started prowlarr
  if container restart-sonarr; then fail "two actions on sonarr at once"; fi
  grep -q 'another action is already running for sonarr' "${d}/restart-sonarr.out" || fail "same app: $(cat "${d}/restart-sonarr.out")"
  if (sbox_update_lock) 2>"${d}/update.out"; then fail "sbox update started during container actions"; fi
  grep -q 'another sbox update or container action is running' "${d}/update.out" || fail "update lock: $(cat "${d}/update.out")"
  touch "${d}/go"
  wait "${sonarr}" || fail "stop-sonarr: $(cat "${d}/stop-sonarr.out")"
  wait "${prowlarr}" || fail "stop-prowlarr: $(cat "${d}/stop-prowlarr.out")"

  # Everything is released: the update gets the lock, and now refuses buttons.
  (
    sbox_update_lock
    rm -f "${d}/started-sonarr"
    if container start-sonarr; then fail "sbox-container ran during an sbox update"; fi
    [[ ! -e "${d}/started-sonarr" ]] || fail "docker compose ran during an sbox update"
  ) || exit 1
  grep -q 'an sbox update is running' "${d}/start-sonarr.out" || fail "during update: $(cat "${d}/start-sonarr.out")"
  container start-sonarr || fail "start-sonarr after the update: $(cat "${d}/start-sonarr.out")"
) || exit 1
grep -qx 'CollectMode=inactive-or-failed' "${ROOT}/systemd/sbox-container@.service" || fail "sbox-container@.service keeps failed runs loaded"
ok "container actions: different apps side by side, one per app, never together with sbox update"

# The reserved ports file and sbox_reserved_ports name the same list, and it
# covers every fixed port of SBOX_RESERVED_PORTS in the ephemeral range.
list=$(sed -n 's/^net\.ipv4\.ip_local_reserved_ports = //p' "${ROOT}/sysctl/62-sbox-reserved-ports.conf")
if [[ -z "${list}" ]] || ! grep -qF "want=${list} " "${ROOT}/scripts/lib/docker.sh"; then
  fail "reserved ports: the file and sbox_reserved_ports differ ('${list}')"
fi
for port in ${SBOX_RESERVED_PORTS}; do
  ((port >= 32768 && port <= 60999)) || continue
  found=0
  for range in ${list//,/ }; do
    if ((port >= ${range%-*} && port <= ${range#*-})); then found=1; fi
  done
  ((found)) || fail "port ${port} is in the ephemeral range but not reserved"
done
ok "reserved ports"

# Base app: the VM sysctl file and the read-ahead rule are shipped with base.
for line in 'vm.swappiness = 0' 'vm.dirty_background_bytes = 67108864' 'vm.dirty_bytes = 268435456' \
  '#vm.swappiness = 60' '#vm.dirty_background_ratio = 10' '#vm.dirty_ratio = 20'; do
  grep -qxF "${line}" "${ROOT}/sysctl/63-sbox-vm.conf" || fail "63-sbox-vm.conf lacks '${line}'"
done
base_files=",$(sed -n 's/^base|.*|//p' "${ROOT}/scripts/apps.conf"),"
for f in sysctl/63-sbox-vm.conf udev/69-sbox-readahead.rules; do
  [[ "${base_files}" == *",${f},"* && -f "${ROOT}/${f}" ]] || fail "apps.conf: base does not ship ${f}"
done
if command -v udevadm >/dev/null 2>&1 && udevadm verify --help >/dev/null 2>&1; then
  udevadm verify "${ROOT}/udev/69-sbox-readahead.rules" >/dev/null 2>&1 || fail "udevadm verify rejects the read-ahead rule"
fi
[[ -x "${ROOT}/scripts/migrations/0053-vm-swappiness-zero.sh" ]] || fail "migration 0053 is missing or not executable"
ok "base ships the VM sysctl file and the read-ahead rule"

# glances hides Docker's interfaces, not the real ones. glances 4.3 takes each
# comma-separated part of hide= as a regexp that must match the whole name,
# ignoring case (plugins/plugin/model.py, is_hide).
grep -qxF '#hide=docker.*,lo' "${ROOT}/cli-tools/glances.conf" || fail "glances.conf lacks Debian's hide= as a comment"
hide=$(sed -n '/^\[network\]$/,/^\[ip\]$/s/^hide=//p' "${ROOT}/cli-tools/glances.conf")
[[ "${hide}" == 'docker.*,lo,veth.*,br-.*' ]] || fail "glances.conf [network] hide=${hide}"
glances_hides() {
  local part
  local -a parts=()
  IFS=, read -ra parts <<<"${hide}"
  for part in "${parts[@]}"; do
    [[ "$1" =~ ^(${part})$ ]] && return 0
  done
  return 1
}
for dev in docker0 lo veth3ce23df br-a2df9da442c6 br-default br-flaresolverr br-syncthing; do
  glances_hides "${dev}" || fail "glances would show ${dev}"
done
for dev in enp1s0f0 eth0 ens3 wg1000; do
  if glances_hides "${dev}"; then fail "glances would hide ${dev}"; fi
done
for m in 0054-glances-hide-docker-ifaces.sh 0055-docker-bridge-names.sh; do
  [[ -x "${ROOT}/scripts/migrations/${m}" ]] || fail "migration ${m} is missing or not executable"
done
ok "glances hides docker0, veth*, br-* and lo; real interfaces and WireGuard stay"

# sbox_hdd_readahead on a fake /sys/block: only rotational devices above 256
# KiB are lowered; loop devices are skipped. No systemd, so no udevadm.
(
  export SBOX_SYS_BLOCK="${work}/sys-block" SBOX_SYSTEMD_DIR="${work}/no-systemd"
  blockdev_fake() {
    mkdir -p "${SBOX_SYS_BLOCK}/$1/queue"
    printf '%s\n' "$2" >"${SBOX_SYS_BLOCK}/$1/queue/rotational"
    printf '%s\n' "$3" >"${SBOX_SYS_BLOCK}/$1/queue/read_ahead_kb"
  }
  ra() { cat "${SBOX_SYS_BLOCK}/$1/queue/read_ahead_kb"; }
  blockdev_fake md4 1 4096
  blockdev_fake md3 1 128
  blockdev_fake sda 1 128
  blockdev_fake nvme0n1 0 4096
  blockdev_fake loop0 1 4096
  sbox_install_file() { printf '%s %s %s\n' "$@" >>"${work}/ra-installed"; }
  sbox_hdd_readahead >"${work}/ra.out" 2>&1
  [[ "$(ra md4) $(ra md3) $(ra sda) $(ra nvme0n1) $(ra loop0)" == "256 128 128 4096 4096" ]] ||
    fail "read-ahead: md4=$(ra md4) md3=$(ra md3) sda=$(ra sda) nvme0n1=$(ra nvme0n1) loop0=$(ra loop0)"
  grep -q 'md4: read_ahead_kb 4096 -> 256 KiB' "${work}/ra.out" || fail "read-ahead log: $(cat "${work}/ra.out")"
  [[ "$(grep -c 'read_ahead_kb .* ->' "${work}/ra.out")" == 1 ]] || fail "read-ahead: more than md4 was changed"
  grep -qx "${ROOT}/udev/69-sbox-readahead.rules /etc/udev/rules.d/69-sbox-readahead.rules 0644" "${work}/ra-installed" || fail "read-ahead: rule not installed"
) || exit 1
ok "read-ahead: rotational devices above 256 KiB only"

# ~/recommendations.txt: every branch, from a scratch home and meminfo.
(
  export SBOX_PROC_MEMINFO="${work}/meminfo" SBOX_VM_CONF="${work}/63-sbox-vm.conf"
  SBOX_MARKERS="${work}/rec-markers"
  mkdir -p "${SBOX_MARKERS}" "${work}/rec-home/docker/rtorrent/data/rtorrent"
  touch "${SBOX_MARKERS}/rtorrent" "${SBOX_VM_CONF}"
  rc="${work}/rec-home/docker/rtorrent/data/rtorrent/.rtorrent.rc"
  meminfo() { printf '%s:  %s kB\n' MemTotal 8000000 MemAvailable "$1" SwapTotal 1000000 SwapFree "$2" >"${SBOX_PROC_MEMINFO}"; }
  render() { sbox_recommendations_render alice "${work}/rec-home" sbox.example.com; }
  clean_rc() {
    printf '%s\n' '# system.file.allocate.set = 0' '#trackers.use_udp.set = yes' \
      '  #protocol.encryption.set = allow_incoming,try_outgoing,enable_retry' \
      'protocol.encryption.set = handshake_prefer,stream_allow' 'pieces.memory.max.set = 1024M' \
      'system.file.allocate.set=1  # inline comment'
  }

  meminfo 4000000 1000000
  clean_rc >"${rc}"
  out=$(render)
  [[ -z "${out}" ]] || fail "recommendations for a clean server: ${out}"
  # 256 MiB of swap is still fine, more is named.
  meminfo 4000000 $((1000000 - 262144))
  [[ -z "$(render)" ]] || fail "recommendations: 256 MiB of swap reported"
  meminfo 4000000 $((1000000 - 262145))
  [[ "$(render)" == *"Swap: 256 MiB is still in use"* ]] || fail "recommendations: more than 256 MiB of swap not reported"

  meminfo 4000000 1000000
  printf '%s\n' 'trackers.use_udp.set = yes' 'protocol.encryption.set = allow_incoming, try_outgoing, require_RC4' \
    '  pieces.memory.max.set  =  1999M' >"${rc}"
  out=$(render)
  for want in "sbox-pack: recommended manual adjustments" "Host:    sbox.example.com" "1. rTorrent:" \
    "system.file.allocate.set = 1" "pieces.memory.max.set = 1024M   (now: 1999M)" "trackers.use_udp.set" \
    "protocol.encryption.set = handshake_prefer,stream_allow" "cd ~/docker && docker compose restart rtorrent"; do
    [[ "${out}" == *"${want}"* ]] || fail "recommendations (legacy .rtorrent.rc) miss '${want}': ${out}"
  done
  [[ "${out}" != *"Swap:"* && "${out}" != *$'\n2. '* ]] || fail "recommendations: a swap item without swap use"

  clean_rc | sed 's/1024M/2G/' >"${rc}"
  out=$(render)
  [[ "${out}" == *"(now: 2G)"* && "${out}" != *"allocate"* && "${out}" != *trackers* && "${out}" != *encryption* ]] || fail "recommendations (2G only): ${out}"
  for value in 1024MB 1G 512m 1024MiB nonsense 99999999999999999999G; do
    clean_rc | sed "s/1024M/${value}/" >"${rc}"
    [[ -z "$(render)" ]] || fail "recommendations: pieces.memory.max.set = ${value} reported"
  done
  for value in 4096M '1025 MB' 2GiB; do
    clean_rc | sed "s/1024M/${value}/" >"${rc}"
    [[ "$(render)" == *"(now: ${value})"* ]] || fail "recommendations: pieces.memory.max.set = ${value} not reported"
  done

  clean_rc | grep -v '^system.file.allocate' >"${rc}"
  out=$(render)
  [[ "${out}" == *"system.file.allocate.set = 1"* && "${out}" != *pieces* && "${out}" != *trackers* && "${out}" != *encryption* ]] || fail "recommendations (allocate missing): ${out}"
  for value in yes TRUE; do
    { clean_rc && printf 'system.file.allocate.set = %s\n' "${value}"; } >"${rc}"
    [[ -z "$(render)" ]] || fail "recommendations: allocate = ${value} reported"
  done
  { clean_rc && printf 'system.file.allocate.set = 0\n'; } >"${rc}"
  [[ "$(render)" == *"system.file.allocate.set = 1"* ]] || fail "recommendations: the last assignment (0) is ignored"

  # Swap in use, enough RAM to take it back: swapoff is offered.
  clean_rc >"${rc}"
  meminfo 4000000 600000
  out=$(render)
  [[ "${out}" == *"1. Swap: 390 MiB is still in use"* && "${out}" == *"vm.swappiness = 0 is configured"* && "${out}" == *"sudo swapoff -a && sudo swapon -a"* ]] || fail "recommendations (swap, RAM to spare): ${out}"
  # Tight RAM: a reboot, never swapoff.
  meminfo 300000 600000
  out=$(render)
  [[ "${out}" == *"Reboot when convenient"* && "${out}" != *swapoff* ]] || fail "recommendations (swap, tight RAM): ${out}"
  # Both items are numbered; without the rtorrent app or the tuning, neither.
  : >"${rc}"
  out=$(render)
  [[ "${out}" == *"1. rTorrent:"* && "${out}" == *$'\n2. Swap:'* ]] || fail "recommendations: numbering: ${out}"
  rm "${SBOX_MARKERS}/rtorrent" "${SBOX_VM_CONF}"
  [[ -z "$(render)" ]] || fail "recommendations without the rtorrent app and the VM tuning"
) || exit 1
ok "recommendations.txt: rTorrent settings and leftover swap, empty when nothing is to do"

# Hardware facts for settings sized to the server (common.sh).
(
  unset SBOX_STORAGE_TYPE SBOX_LINK_SPEED_MBPS
  [[ "$(SBOX_STORAGE_TYPE=ssd sbox_path_storage_type /nowhere)" == ssd ]] || fail "storage type override ssd"
  [[ "$(SBOX_STORAGE_TYPE=hdd sbox_path_storage_type /)" == hdd ]] || fail "storage type override hdd"
  [[ "$(SBOX_STORAGE_TYPE=hdd-raid sbox_path_storage_type /nowhere)" == hdd-raid ]] || fail "storage type override hdd-raid"
  # Stub df and lsblk: DF_DEV is the filesystem's source, ROWS lsblk's "ROTA TYPE" rows.
  df() {
    printf '%s\n' "${@: -1}" >"${work}/df-path"
    printf 'Filesystem\n%s\n' "${DF_DEV}"
  }
  lsblk() { [[ -z "${ROWS}" ]] || printf '%s\n' "${ROWS}"; }
  mkdir -p "${work}/hw/torrents"
  DF_DEV=/dev/sbox-test
  # One disk (with its partition), RAID over two or more disks, mixed, LVM on
  # one disk, nothing to tell.
  for case in " 0 disk:ssd" " 0 part\n 0 disk:ssd" " 0 raid1\n 0 disk\n 0 disk:ssd" \
    " 1 disk:hdd" " 1 part\n 1 disk:hdd" " 1 lvm\n 1 part\n 1 disk:hdd" \
    " 1 raid0\n 1 part\n 1 disk\n 1 part\n 1 disk:hdd-raid" \
    " 1 raid5\n 1 disk\n 1 disk\n 1 disk:hdd-raid" " 0 disk\n 1 disk:hdd" ":hdd"; do
    ROWS=$(printf '%b' "${case%:*}")
    got=$(sbox_path_storage_type "${work}/hw/torrents")
    [[ "${got}" == "${case##*:}" ]] || fail "storage type for lsblk rows '${case%:*}': ${got}"
  done
  ROWS=" 0 disk"
  [[ "$(sbox_path_storage_type "${work}/hw/torrents/not/there/yet")" == ssd ]] || fail "storage type of a missing path"
  [[ "$(cat "${work}/df-path")" == "${work}/hw/torrents" ]] || fail "storage type: df asked about $(cat "${work}/df-path")"
  DF_DEV=overlay
  [[ "$(sbox_path_storage_type "${work}/hw")" == hdd ]] || fail "storage type of an overlay filesystem"

  [[ "$(SBOX_LINK_SPEED_MBPS=2500 sbox_link_speed_mbps)" == 2500 ]] || fail "link speed override"
  export SBOX_SYS_NET="${work}/sys-net"
  mkdir -p "${SBOX_SYS_NET}/eth9"
  sbox_default_iface() { printf '%s\n' "${IFACE}"; }
  IFACE=eth9
  for case in "10000:10000" "-1:1000" "0:1000" ":1000" "junk:1000"; do
    printf '%s\n' "${case%:*}" >"${SBOX_SYS_NET}/eth9/speed"
    got=$(sbox_link_speed_mbps)
    [[ "${got}" == "${case##*:}" ]] || fail "link speed for '${case%:*}': ${got}"
  done
  rm "${SBOX_SYS_NET}/eth9/speed"
  [[ "$(sbox_link_speed_mbps)" == 1000 ]] || fail "link speed without a speed file"
  IFACE=""
  [[ "$(sbox_link_speed_mbps)" == 1000 ]] || fail "link speed without a default route"

  printf 'MemTotal:       32000000 kB\nMemFree: 1 kB\n' >"${work}/hw/meminfo"
  [[ "$(SBOX_PROC_MEMINFO="${work}/hw/meminfo" sbox_mem_total_mib)" == 31250 ]] || fail "RAM in MiB"
  [[ "$(SBOX_PROC_MEMINFO=/dev/null sbox_mem_total_mib)" == 8192 ]] || fail "RAM from an empty meminfo"
  [[ "$(SBOX_PROC_MEMINFO="${work}/hw/none" sbox_mem_total_mib)" == 8192 ]] || fail "RAM without meminfo"
) || exit 1
ok "hardware facts: storage type (hdd when unsure), link speed (1000 when unknown), RAM"

for line in '#net.core.netdev_max_backlog = 1000' 'net.core.netdev_max_backlog = 16384'; do
  grep -qx "${line}" "${ROOT}/sysctl/61-sbox-net-buffers.conf" || fail "61-sbox-net-buffers.conf lacks '${line}'"
done
ok "socket buffer sysctl file: netdev_max_backlog with Debian's default above it"

# ~/recommendations.txt: qBittorrent (applogin.py qbittorrent-recommend).
(
  export SBOX_PROC_MEMINFO=/dev/null SBOX_VM_CONF="${work}/no-vm.conf"
  export SBOX_STORAGE_TYPE=hdd SBOX_LINK_SPEED_MBPS=10000
  SBOX_MARKERS="${work}/qbt-markers"
  qdir="${work}/qbt-home/docker/qbittorrent/qBittorrent"
  mkdir -p "${SBOX_MARKERS}" "${qdir}"
  conf="${qdir}/qBittorrent.conf"
  render() { sbox_recommendations_render "$(id -un)" "${work}/qbt-home" sbox.example.com; }
  printf '%s\n' '[BitTorrent]' 'Session\CoalesceReadWrite=false' 'Session\MaxConnections=-1' \
    'Session\MaxConnectionsPerTorrent=-1' 'Session\MaxUploads=-1' 'Session\MaxUploadsPerTorrent=-1' >"${conf}"
  [[ -z "$(render)" ]] || fail "recommendations: qBittorrent reported without its marker"
  touch "${SBOX_MARKERS}/qbittorrent"
  cp "${conf}" "${work}/qbt.before"
  out=$(render)
  for want in "1. qBittorrent: ~/docker/qbittorrent/qBittorrent/qBittorrent.conf" 'Session\DiskCacheSize=256' \
    'Session\DiskIOReadMode=EnableOSCache' 'Session\DiskIOWriteMode=EnableOSCache' 'Session\DiskCacheTTL=60' \
    'Session\CoalesceReadWrite=true' 'Session\DiskQueueSize=67108864' 'Session\MaxUploads=120' \
    "docker compose stop qbittorrent" "docker compose start qbittorrent"; do
    [[ "${out}" == *"${want}"* ]] || fail "recommendations (old qBittorrent settings) miss '${want}': ${out}"
  done
  cmp -s "${conf}" "${work}/qbt.before" || fail "recommendations changed qBittorrent.conf"
  [[ "$(SBOX_STORAGE_TYPE=ssd render)" != *MaxConnections* ]] || fail "recommendations: connection limits asked for on SSD"
  python3 -I "${ROOT}/scripts/lib/applogin.py" qbittorrent-seeding "${conf}" --storage hdd --link-mbps 10000 --mem-mib 8192
  out=$(render)
  [[ -z "${out}" ]] || fail "recommendations for a new install's qBittorrent settings: ${out}"
  # A check that fails is not "nothing to do".
  # shellcheck disable=SC2329 # called by sbox_recommendations_render
  sbox_root() { printf '%s\n' "${work}/no-tree"; }
  if render >/dev/null 2>&1; then fail "recommendations: a failed qBittorrent check counts as clean"; fi
) || exit 1
ok "recommendations.txt: qBittorrent settings, read only, empty for tuned ones"

printf 'registry tests passed\n'
