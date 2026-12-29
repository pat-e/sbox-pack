#!/usr/bin/env bash
# test-hostname.sh — sbox hostname (status, set, alias) and its helpers against
# stubs.
#
# The real command renames the machine: hostnamectl, /etc/hosts, sbox.conf,
# ~/docker/.env, nginx, Authelia, vsftpd, the dashboard, SFTPGo, qui, the
# containers, Let's Encrypt. Here every path is a scratch folder (the
# SBOX_* path variables of common.sh) and every program that would touch the
# machine is a stub on PATH that logs its call: id (says root), runuser,
# getent, install/chown (owners dropped), hostnamectl, hostname, systemctl,
# nginx, visudo, authelia, certbot, curl, docker (containers kept as
# "<state> <hostname>" files), whiptail. The tree is a copy of src/ with
# stubs for sbox-health, sbox-docker-status and sbox-le-install.sh.
# openssl and python3 are the real ones. sbox_hosts_update is tested on its
# own on several /etc/hosts shapes. The real sbox-le-install.sh is run for its
# arguments and dry run, the real certbot deploy hook (sbox-deploy) for the
# folder it copies to.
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

# --- the tree: src/ with three programs replaced by stubs ----------------------
tree="${work}/tree"
mkdir -p "${tree}"
cp -a "${ROOT}/." "${tree}/"
rm -f "${tree}/VERSION"
# shellcheck disable=SC2016 # the stub bodies run later
{
  printf '%s\n' '#!/usr/bin/env bash' 'printf "sbox-health\n" >>"${STUB_LOG}"' >"${tree}/scripts/sbox-health"
  printf '%s\n' '#!/usr/bin/env bash' 'printf "sbox-docker-status\n" >>"${STUB_LOG}"' >"${tree}/scripts/sbox-docker-status"
  printf '%s\n' '#!/usr/bin/env bash' 'printf "sbox-le-install %s\n" "$*" >>"${STUB_LOG}"' \
    '[[ "${LE_FAIL:-0}" != 1 ]] || { echo "certbot: DNS problem" >&2; exit 1; }' \
    'mkdir -p "${SBOX_LE_DIR}/renewal" && touch "${SBOX_LE_DIR}/renewal/$2.conf"' >"${tree}/letsencrypt/sbox-le-install.sh"
}
chmod 0755 "${tree}/scripts/sbox-health" "${tree}/scripts/sbox-docker-status" "${tree}/letsencrypt/sbox-le-install.sh"

# --- stubs ----------------------------------------------------------------------
bin="${work}/bin"
mkdir -p "${bin}"
stub() {
  printf '#!/usr/bin/env bash\n%s\n' "$2" >"${bin}/$1"
  chmod 0755 "${bin}/$1"
}
# shellcheck disable=SC2016 # the stub bodies run later, inside the stubs
{
  stub id 'case "$*" in -u) echo 0 ;; "-gn "*) echo seed ;; *) exec /usr/bin/id "$@" ;; esac'
  stub runuser 'while (($#)); do [[ "$1" == -- ]] && { shift; break; }; shift; done; exec "$@"'
  stub getent 'case "$1 ${2:-}" in
  "passwd seed") echo "seed:x:1000:1000::${STUB_HOME}:/bin/bash" ;;
  "passwd authelia") echo "authelia:x:999:999::/var/lib/authelia:/usr/sbin/nologin" ;;
  "passwd "*) exit 2 ;;
  *) exec /usr/bin/getent "$@" ;;
esac'
  stub install 'args=(); while (($#)); do case "$1" in -o|-g) shift 2 ;; *) args+=("$1"); shift ;; esac; done; exec /usr/bin/install "${args[@]}"'
  stub chown 'exit 0'
  stub hostnamectl 'printf "hostnamectl %s\n" "$*" >>"${STUB_LOG}"
case "$1" in
  --static) cat "${STUB_DIR}/os-hostname" ;;
  set-hostname) printf "%s\n" "$2" >"${STUB_DIR}/os-hostname" ;;
esac'
  stub hostname 'case "${1:-}" in
  "" | -f) cat "${STUB_DIR}/os-hostname" ;;
  -s) cut -d. -f1 "${STUB_DIR}/os-hostname" ;;
  -*) exit 1 ;;
  *) printf "hostname %s\n" "$1" >>"${STUB_LOG}"; printf "%s\n" "$1" >"${STUB_DIR}/os-hostname" ;;
esac'
  stub systemctl 'printf "systemctl %s\n" "$*" >>"${STUB_LOG}"; case "$1" in is-active) exit 1 ;; esac'
  stub nginx 'printf "nginx %s\n" "$*" >>"${STUB_LOG}"'
  stub visudo 'exit 0'
  stub authelia 'printf "authelia %s\n" "$*" >>"${STUB_LOG}"'
  stub certbot 'printf "certbot %s\n" "$*" >>"${STUB_LOG}"'
  stub curl 'printf 200'
  stub whiptail 'printf "whiptail %s\n" "$4" >>"${STUB_LOG}"
n=$(cat "${STUB_DIR}/whiptail-n" 2>/dev/null || echo 0)
read -r -a answers <<<"${WHIPTAIL_ANSWERS:-0}"
echo $((n + 1)) >"${STUB_DIR}/whiptail-n"
exit "${answers[$n]:-0}"'
  # Containers live in ${STUB_DIR}/containers/<name> as "<state> <hostname>".
  # compose up --force-recreate takes the host name from .env (the cwd is
  # ~/docker): running with -d, "created" with --no-start.
  stub docker 'printf "docker %s\n" "$*" >>"${STUB_LOG}"
case "$1" in
  ps) exit 0 ;;
  inspect) f="${STUB_DIR}/containers/${!#}"; [[ -f "${f}" ]] || exit 1; cat "${f}" ;;
  compose)
    if [[ "$2" == up ]]; then
      svc=${!#}
      [[ "${DOCKER_FAIL:-}" != "${svc}" ]] || exit 1
      h=$(sed -n "s/^SBOX_HOSTNAME=//p" .env)
      st=running
      [[ " $* " != *" --no-start "* ]] || st=created
      printf "%s %s\n" "${st}" "${h}" >"${STUB_DIR}/containers/${svc}"
    fi ;;
esac'
}

# --- certificates made once ----------------------------------------------------------
certs="${work}/certs"
mkdir -p "${certs}"
selfsigned() { # $1 host, $2 folder
  mkdir -p "$2"
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 30 \
    -subj "/CN=$1" -keyout "$2/key.pem" -out "$2/fullchain.pem" >/dev/null 2>&1
}
# A CA-signed certificate (subject != issuer), standing in for Let's Encrypt.
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 30 \
  -subj "/CN=Test CA" -keyout "${certs}/ca.key" -out "${certs}/ca.pem" >/dev/null 2>&1
openssl req -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -subj "/CN=old.example.com" \
  -keyout "${certs}/le-key.pem" -out "${certs}/le.csr" >/dev/null 2>&1
le_sign() { # $1 output file, $2 subjectAltName
  printf 'subjectAltName=%s\n' "$2" >"${certs}/san.ext"
  openssl x509 -req -in "${certs}/le.csr" -CA "${certs}/ca.pem" -CAkey "${certs}/ca.key" -CAcreateserial \
    -days 30 -extfile "${certs}/san.ext" -out "$1" >/dev/null 2>&1
}
le_sign "${certs}/le-fullchain.pem" DNS:old.example.com
le_sign "${certs}/le-san-fullchain.pem" DNS:old.example.com,DNS:cdn.example.com
le_sign "${certs}/le-lookalike.pem" DNS:old.example.com,DNS:cdn.example.com.evil.example.org
# Authelia's OpenID signing key: generated here, so no key material sits in
# this file (check.sh's secret scan).
openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "${certs}/jwks.pem" >/dev/null 2>&1
# An Argon2id-shaped hash, assembled so this file holds no hash literal.
# shellcheck disable=SC2016 # the $ signs are part of the hash format
HASH=$(printf '$%s$v=19$m=65536,t=3,p=4$%s$%s' argon2id c2FsdHNhbHRzYWx0 aGFzaGhhc2hoYXNoaGFzaA)

# --- a server named old.example.com --------------------------------------------------
# $1 = scenario folder. Apps: base nginx docker vsftpd dashboard wireguard
# sftpgo qui sonarr syncthing rtorrent; syncthing's container is stopped.
fixture() {
  local d=$1 home="$1/home/seed" n="$1/nginx"
  mkdir -p "${d}/markers" "${d}/state" "${d}/containers" "${d}/systemd-run" "${d}/units" "${d}/le" \
    "${home}/docker/sftpgo" "${home}/docker/qui" "${n}/sites-available" "${n}/sites-enabled" "${n}/snippets" "${n}/apps" \
    "${d}/authelia" "${d}/etc" "${d}/dash"
  : >"${d}/log"
  : >"${d}/install.log"
  for a in base nginx docker vsftpd dashboard wireguard sftpgo qui sonarr syncthing rtorrent; do
    touch "${d}/markers/${a}"
  done
  printf '%s\n' '# sbox-pack settings. No passwords.' SBOX_MASTER=seed SBOX_HOSTNAME=old.example.com \
    SBOX_WEB_HOST=old.example.com SBOX_WG_ENDPOINT=old.example.com SBOX_WG_PORT=51000 >"${d}/sbox.conf"
  printf 'old.example.com\n' >"${d}/os-hostname"
  printf 'old.example.com\n' >"${d}/etc/hostname"
  printf '127.0.0.1\tlocalhost\n127.0.1.1\told.example.com\told\n\n::1     localhost ip6-localhost ip6-loopback\nff02::1 ip6-allnodes\n' >"${d}/etc/hosts"
  printf '%s\n' PUID=1000 PGID=1000 TZ=Etc/UTC SBOX_HOSTNAME=old SBOX_AUTHELIA_HOST=old.example.com \
    COMPOSE_PROFILES=sonarr,syncthing,sftpgo,qui,rtorrent >"${home}/docker/.env"
  printf '%s\n' 'SFTPGO_HTTPD__BINDINGS__0__OIDC__CLIENT_SECRET=hidden-client-value' \
    'SFTPGO_HTTPD__BINDINGS__0__OIDC__CONFIG_URL=https://old.example.com/authelia' >"${home}/docker/sftpgo/oidc.env"
  printf '%s\n' 'QUI__OIDC_CLIENT_SECRET=hidden-client-value' 'QUI__OIDC_ISSUER=https://old.example.com/authelia' >"${home}/docker/qui/oidc.env"
  printf 'running old\n' >"${d}/containers/sonarr"
  printf 'exited old\n' >"${d}/containers/syncthing"
  printf 'running old\n' >"${d}/containers/sftpgo"
  printf 'running old\n' >"${d}/containers/qui"
  printf 'running old\n' >"${d}/containers/rtorrent"
  printf '%s\n' 'sbox-pack: ruTorrent add-only door' '  URL:       https://old.example.com/rtorrent-add' \
    '  Username:  seed' '  Password:  DoorToken4711' >"${home}/rtorrent-door.txt"
  printf 'location /rtorrent-add/ {}\n' >"${n}/apps/rtorrent-add.conf"
  printf 'location /authelia {}\n' >"${n}/snippets/authelia-location.conf"
  printf 'server {\n    server_name _;\n}\nserver {\n    server_name old.example.com;\n}\n' >"${n}/sites-available/sbox.conf"
  selfsigned old.example.com "${n}/ssl/old.example.com"
  printf 'rsa_cert_file=/etc/nginx/ssl/old.example.com/fullchain.pem\n' >"${d}/etc/vsftpd.conf"
  printf '%s\n' '[server]' 'allowed_hosts = ["old.example.com"]' >"${d}/dash/config.toml"
  printf '%s\n' '  issuer: "old.example.com"' '      authelia_url: "https://old.example.com/authelia"' >"${d}/authelia/configuration.yml"
  printf '%s\n' '# managed by sbox-pack' 'users:' '  seed:' '    disabled: false' '    displayname: "seed"' \
    "    password: '${HASH}'" '    email: "seed@old.example.com"' '    groups:' '      - admins' >"${d}/authelia/users_database.yml"
  # shellcheck disable=SC2016 # the $ signs are part of the PBKDF2 digest format
  printf '%s\n' AUTHELIA_SESSION_SECRET=s1 AUTHELIA_STORAGE_KEY=s2 AUTHELIA_JWT_SECRET=s3 AUTHELIA_OIDC_HMAC_SECRET=s4 \
    AUTHELIA_SFTPGO_CLIENT_SECRET=hidden-client-value 'AUTHELIA_SFTPGO_CLIENT_SECRET_HASH=$pbkdf2-sha512$310000$test' \
    AUTHELIA_QUI_CLIENT_SECRET=hidden-client-value 'AUTHELIA_QUI_CLIENT_SECRET_HASH=$pbkdf2-sha512$310000$test' >"${d}/authelia/secrets.conf"
  cp "${certs}/jwks.pem" "${d}/authelia/oidc-jwks.pem"
}

# Run the sbox command of the tree in a scenario. $1 = folder; then
# VAR=value settings up to "--"; then the sbox arguments. Exit code in rc.
run() {
  local d=$1
  shift
  local -a vars=()
  while (($#)) && [[ "$1" != -- ]]; do
    vars+=("$1")
    shift
  done
  shift
  local n="${d}/nginx"
  rc=0
  env -i PATH="${bin}:/usr/bin:/bin" HOME="${d}/home/seed" STUB_HOME="${d}/home/seed" STUB_LOG="${d}/log" STUB_DIR="${d}" \
    SBOX_CONF="${d}/sbox.conf" SBOX_MARKERS="${d}/markers" SBOX_STATE="${d}/state" SBOX_LOG="${d}/install.log" \
    SBOX_FILES_DB="${d}/state/files.sha256" SBOX_EDITS_DIR="${d}/backup" SBOX_PENDING="${d}/pending" \
    SBOX_HOSTS_FILE="${d}/etc/hosts" SBOX_HOSTNAME_FILE="${d}/etc/hostname" SBOX_NGINX_DIR="${n}" SBOX_NGINX_SSL="${n}/ssl" \
    SBOX_AUTHELIA_CONF="${d}/authelia/configuration.yml" SBOX_AUTHELIA_USERS="${d}/authelia/users_database.yml" \
    SBOX_AUTHELIA_SECRETS="${d}/authelia/secrets.conf" SBOX_AUTHELIA_JWKS="${d}/authelia/oidc-jwks.pem" \
    SBOX_RT_DOOR_CONF="${n}/apps/rtorrent-add.conf" SBOX_RT_DOOR_HT="${d}/rtorrent-add.htpasswd" \
    SBOX_VSFTPD_CONF="${d}/etc/vsftpd.conf" SBOX_DASH_CONFIG="${d}/dash/config.toml" SBOX_DASH_SUDOERS="${d}/dash/sudoers" \
    SBOX_SYSTEMD_UNITS="${d}/units" SBOX_SYSTEMD_DIR="${d}/systemd-run" SBOX_LE_DIR="${d}/le" \
    SBOX_NONINTERACTIVE=1 "${vars[@]+"${vars[@]}"}" \
    bash "${tree}/scripts/sbox" "$@" >"${d}/out" 2>&1 || rc=$?
}

new_dir() {
  local d="${work}/$1"
  fixture "${d}"
  printf '%s\n' "${d}"
}
out() { cat "$1/out"; }
has() { grep -qF -- "$2" "$1" || fail "${3:-$1}: expected '$2' in $1"$'\n'"$(cat "$1")"; }
hasnt() { if grep -qF -- "$2" "$1"; then fail "${3:-$1}: did not expect '$2' in $1"$'\n'"$(cat "$1")"; fi; }
# Checksums of every file in a scenario, except the logs and the output.
snapshot() { (cd "$1" && find . -type f ! -name log ! -name out ! -name install.log ! -name whiptail-n -print0 | sort -z | xargs -0 sha256sum); }

# --- help --------------------------------------------------------------------------
d=$(new_dir help)
run "${d}" -- hostname --help
((rc == 0)) || fail "hostname --help: rc ${rc}"
has "${d}/out" "Usage: sbox hostname [status]"
has "${d}/out" "--remove-old-cert"
has "${d}/out" "sudo sbox hostname alias [--nossl] <host> [--dry-run]"
run "${d}" -- hostname alias --help
((rc == 0)) || fail "hostname alias --help: rc ${rc}"
has "${d}/out" "sudo sbox hostname alias --clear [--nossl] [--dry-run]"
has "${d}/out" "--no-ssl is the same"
run "${d}" -- hostname set --help
((rc == 0)) || fail "hostname set --help: rc ${rc}"
has "${d}/out" "sudo sbox hostname set <new-host>"
run "${d}" -- --help
has "${d}/out" "sbox hostname [subcommand]"
ok "help texts"

# --- status --------------------------------------------------------------------------
d=$(new_dir status)
run "${d}" -- hostname
((rc == 0)) || fail "status: rc ${rc}: $(out "${d}")"
has "${d}/out" "Everything names old.example.com."
hasnt "${d}/out" "  ! "
hasnt "${d}/out" "SBOX_WEB_ALIAS" "no alias, no alias row"
hasnt "${d}/out" "Authelia alias portal" "no alias, no alias row"
has "${d}/out" "127.0.1.1:"
has "${d}/out" "old.example.com old"
grep -Eq "SBOX_HOSTNAME: +old \(expected: old\)" "${d}/out" || fail "status: .env line: $(out "${d}")"
has "${d}/out" "5 with host name old, 0 drifted"
has "${d}/out" "old.example.com: self-signed placeholder, expires"
has "${d}/out" "https://old.example.com/authelia"
grep -Eq "dashboard allowed_hosts: +old.example.com$" "${d}/out" || fail "status: dashboard line"
has "${d}/out" "/etc/nginx/ssl/old.example.com/fullchain.pem"
has "${d}/out" "old.example.com (host name)"
has "${d}/out" "https://old.example.com/rtorrent-add"
hasnt "${d}/out" "hidden-client-value" "status must not print a client secret"
has "${d}/out" "qui OpenID config URL:"
hasnt "${d}/out" "DoorToken4711" "status must not print the add-door token"
hasnt "${d}/out" "done in" "status is not timed"
run "${d}" -- hostname status
((rc == 0)) || fail "hostname status: rc ${rc}"
has "${d}/out" "Everything names old.example.com."
run "${d}" -- hostname status extra
((rc == 2)) || fail "hostname status extra: rc ${rc}"
ok "status, all in line"

# Drift: OS name, ~/docker/.env, one container, the dashboard.
printf 'other\n' >"${d}/os-hostname"
printf 'running stale\n' >"${d}/containers/sonarr"
printf '%s\n' '[server]' 'allowed_hosts = ["elsewhere.example.com"]' >"${d}/dash/config.toml"
run "${d}" -- hostname
((rc == 0)) || fail "status drift: rc ${rc}"
has "${d}/out" "! OS host name other differs from SBOX_HOSTNAME old.example.com."
has "${d}/out" "! ${d}/etc/hosts: the 127.0.1.1 line does not name other."
has "${d}/out" "! container sonarr (running) runs with host name stale, not old"
has "${d}/out" "! the dashboard accepts elsewhere.example.com, not old.example.com."
has "${d}/out" "sudo sbox hostname set old.example.com puts them in line again"
sed -i 's/^SBOX_HOSTNAME=old$/SBOX_HOSTNAME=wrong/' "${d}/home/seed/docker/.env"
run "${d}" -- hostname
has "${d}/out" "! containers are told host name wrong, expected old"
ok "status, drift marked"

# --- validation: nothing changes -----------------------------------------------------
d=$(new_dir invalid)
before=$(snapshot "${d}")
expect_rc() { # $1 rc; the rest sbox arguments
  local want=$1
  shift
  run "${d}" -- "$@"
  ((rc == want)) || fail "sbox $*: rc ${rc}, expected ${want}: $(out "${d}")"
}
expect_rc 2 hostname set
expect_rc 2 hostname set bad..host
expect_rc 2 hostname set -foo
expect_rc 2 hostname set foo-.example.com
expect_rc 2 hostname set 192.0.2.10
expect_rc 2 hostname set 2001:db8::1
expect_rc 2 hostname set new.example.com other.example.com
expect_rc 2 hostname set new.example.com --letsencrypt --no-letsencrypt
expect_rc 2 hostname set new.example.com --remove-old-cert --keep-old-cert
expect_rc 2 hostname set newbox --letsencrypt
expect_rc 2 hostname set new.example.com --email not-an-address
expect_rc 2 hostname set new.example.com --email
expect_rc 2 hostname frobnicate
rm "${d}/markers/nginx"
expect_rc 1 hostname set new.example.com --letsencrypt
has "${d}/out" "--letsencrypt needs the nginx app"
touch "${d}/markers/nginx"
[[ "$(snapshot "${d}")" == "${before}" ]] || fail "a rejected hostname set changed files"
[[ ! -s "${d}/log" ]] || fail "a rejected hostname set ran programs: $(cat "${d}/log")"
ok "validation rejects bad names and flags before any change"

# --- /etc/hosts shapes ----------------------------------------------------------------
hosts_case() { # $1 name, $2 input, $3 expected, $4 new host, $5 short, rest: old names
  local name=$1 input=$2 want=$3 new=$4 short=$5 f="${work}/hosts-$1"
  shift 5
  printf '%s' "${input}" >"${f}"
  chmod 0644 "${f}" # whatever the umask: an unchanged file is not rewritten
  SBOX_HOSTS_FILE="${f}" SBOX_LOG="" bash -c 'source "$1"; shift; sbox_hosts_update "$@"' sh \
    "${ROOT}/scripts/lib/common.sh" "${new}" "${short}" "$@" >"${f}.out" 2>&1 || fail "hosts ${name}: $(cat "${f}.out")"
  [[ "$(cat "${f}")" == "${want}" ]] || fail "hosts ${name}:"$'\n'"$(diff <(printf '%s\n' "${want}") "${f}")"
  [[ "$(stat -c %a "${f}")" == 644 ]] || fail "hosts ${name}: mode $(stat -c %a "${f}")"
  # Again: nothing left to change.
  SBOX_HOSTS_FILE="${f}" SBOX_LOG="" bash -c 'source "$1"; shift; sbox_hosts_update "$@"' sh \
    "${ROOT}/scripts/lib/common.sh" "${new}" "${short}" "$@" >"${f}.out" 2>&1
  grep -qx unchanged "${f}.out" || fail "hosts ${name}: second run changed it again"
}
T=$'\t'
hosts_case debian \
  "127.0.0.1${T}localhost"$'\n'"127.0.1.1${T}old.example.com${T}old"$'\n\n'"# The following lines are desirable for IPv6 capable hosts"$'\n'"::1     localhost ip6-localhost ip6-loopback"$'\n'"ff02::1 ip6-allnodes"$'\n' \
  "127.0.0.1${T}localhost"$'\n'"127.0.1.1${T}new.example.com new"$'\n\n'"# The following lines are desirable for IPv6 capable hosts"$'\n'"::1     localhost ip6-localhost ip6-loopback"$'\n'"ff02::1 ip6-allnodes" \
  new.example.com new old.example.com old.example.com old.example.com
hosts_case vps \
  "127.0.0.1 localhost"$'\n'"198.51.100.5 old.example.com old"$'\n'"192.0.2.20 nas.lan nas"$'\n' \
  "127.0.0.1 localhost"$'\n'"198.51.100.5${T}new.example.com new"$'\n'"192.0.2.20 nas.lan nas" \
  new.example.com new old.example.com old.example.com old.example.com
hosts_case minimal \
  "127.0.0.1 localhost old"$'\n' \
  "127.0.0.1${T}localhost"$'\n'"127.0.1.1${T}new.example.com new" \
  new.example.com new old old.example.com old.example.com
hosts_case single \
  "127.0.0.1${T}localhost"$'\n'"127.0.1.1${T}old.example.com${T}old"$'\n' \
  "127.0.0.1${T}localhost"$'\n'"127.0.1.1${T}newbox" \
  newbox newbox old.example.com old.example.com old.example.com
hosts_case mixed \
  "# managed by hand"$'\n'"127.0.0.1${T}localhost localhost.localdomain old.example.com   # loopback"$'\n'"127.0.1.1${T}old.example.com old extra-alias"$'\n'"::1${T}localhost ip6-localhost old.example.com"$'\n'"198.51.100.9${T}mail.example.com mail"$'\n'"192.0.2.30${T}old   # another machine called old"$'\n' \
  "# managed by hand"$'\n'"127.0.0.1${T}localhost localhost.localdomain # loopback"$'\n'"127.0.1.1${T}new.example.com new extra-alias"$'\n'"::1${T}localhost ip6-localhost new.example.com new"$'\n'"198.51.100.9${T}mail.example.com mail"$'\n'"192.0.2.30${T}old   # another machine called old" \
  new.example.com new old.example.com old.example.com old.example.com
hosts_case nochange \
  "127.0.0.1${T}localhost"$'\n'"127.0.1.1${T}new.example.com new"$'\n' \
  "127.0.0.1${T}localhost"$'\n'"127.0.1.1${T}new.example.com new" \
  new.example.com new new.example.com new.example.com new.example.com
ok "/etc/hosts: Debian, VPS, minimal, single label, comments/IPv6/other entries kept"

# --- dry run ----------------------------------------------------------------------------
d=$(new_dir dry)
before=$(snapshot "${d}")
run "${d}" -- hostname set new.example.com --no-letsencrypt --dry-run
((rc == 0)) || fail "dry run: rc ${rc}: $(out "${d}")"
[[ "$(snapshot "${d}")" == "${before}" ]] || fail "the dry run changed files"
hasnt "${d}/log" "set-hostname" "dry run"
hasnt "${d}/log" "systemctl restart" "dry run"
hasnt "${d}/log" "compose up" "dry run"
has "${d}/out" "+ hostnamectl set-hostname new.example.com"
has "${d}/out" "Would set SBOX_HOSTNAME in ${d}/sbox.conf."
has "${d}/out" "+ docker compose up -d --no-deps --force-recreate sonarr"
has "${d}/out" "+ docker compose up --no-start --no-deps --force-recreate syncthing"
has "${d}/out" "Dry run: nothing was changed."
ok "dry run changes nothing"

# --- the full rename, no Let's Encrypt ------------------------------------------------------
d=$(new_dir rename)
home="${d}/home/seed"
run "${d}" -- hostname set New.Example.com --no-letsencrypt
((rc == 0)) || fail "rename: rc ${rc}: $(out "${d}")"
[[ "$(cat "${d}/os-hostname")" == new.example.com ]] || fail "rename: OS host name $(cat "${d}/os-hostname")"
has "${d}/log" "hostnamectl set-hostname new.example.com"
grep -qx "127.0.1.1${T}new.example.com new" "${d}/etc/hosts" || fail "rename: hosts: $(cat "${d}/etc/hosts")"
grep -qx "127.0.0.1${T}localhost" "${d}/etc/hosts" || fail "rename: localhost line changed"
grep -qx 'SBOX_HOSTNAME=new.example.com' "${d}/sbox.conf" || fail "rename: SBOX_HOSTNAME"
grep -qx 'SBOX_WEB_HOST=new.example.com' "${d}/sbox.conf" || fail "rename: SBOX_WEB_HOST"
grep -qx 'SBOX_MASTER=seed' "${d}/sbox.conf" || fail "rename: SBOX_MASTER lost"
grep -qx 'SBOX_HOSTNAME=new' "${home}/docker/.env" || fail "rename: .env SBOX_HOSTNAME"
grep -qx 'SBOX_AUTHELIA_HOST=new.example.com' "${home}/docker/.env" || fail "rename: .env SBOX_AUTHELIA_HOST"
grep -qx 'COMPOSE_PROFILES=sonarr,syncthing,sftpgo,qui,rtorrent' "${home}/docker/.env" || fail "rename: COMPOSE_PROFILES lost"
[[ -f "${d}/nginx/ssl/new.example.com/fullchain.pem" && -f "${d}/nginx/ssl/new.example.com/key.pem" ]] || fail "rename: no placeholder for new.example.com"
openssl x509 -noout -subject -in "${d}/nginx/ssl/new.example.com/fullchain.pem" | grep -q new.example.com || fail "rename: placeholder subject"
[[ ! -e "${d}/nginx/ssl/old.example.com" ]] || fail "rename: the old self-signed placeholder stayed"
has "${d}/nginx/sites-available/sbox.conf" "server_name new.example.com;"
[[ -L "${d}/nginx/sites-enabled/sbox.conf" ]] || fail "rename: site not enabled"
has "${d}/log" "nginx -t"
has "${d}/log" "systemctl reload-or-restart nginx.service"
has "${d}/authelia/configuration.yml" 'authelia_url: "https://new.example.com/authelia"'
has "${d}/authelia/configuration.yml" 'issuer: "new.example.com"'
has "${d}/log" "authelia validate-config"
has "${d}/authelia/users_database.yml" 'email: "seed@new.example.com"'
has "${d}/authelia/users_database.yml" "    password: '${HASH}'"
[[ "$(grep -c . "${d}/authelia/users_database.yml")" == 9 ]] || fail "rename: users_database.yml lost lines"
[[ "$(stat -c %a "${d}/authelia/users_database.yml")" == 640 ]] || fail "rename: users_database.yml mode"
has "${d}/log" "systemctl restart authelia.service"
has "${d}/etc/vsftpd.conf" "rsa_cert_file=/etc/nginx/ssl/new.example.com/fullchain.pem"
has "${d}/log" "systemctl restart vsftpd.service"
has "${d}/dash/config.toml" 'allowed_hosts = ["new.example.com"]'
# A new container-button unit also clears failed runs from before it.
has "${d}/log" "systemctl reset-failed sbox-container@*.service"
has "${home}/docker/sftpgo/oidc.env" "SFTPGO_HTTPD__BINDINGS__0__OIDC__CONFIG_URL=https://new.example.com/authelia"
has "${home}/docker/sftpgo/ca-bundle.pem" "BEGIN CERTIFICATE"
has "${home}/docker/qui/oidc.env" "QUI__OIDC_ISSUER=https://new.example.com/authelia"
has "${home}/docker/qui/oidc.env" "QUI__OIDC_REDIRECT_URL=https://new.example.com/qui/api/auth/oidc/callback"
has "${home}/docker/qui/ca-bundle.pem" "BEGIN CERTIFICATE"
has "${d}/authelia/configuration.yml" '- "https://new.example.com/qui/api/auth/oidc/callback"'
has "${d}/log" "docker compose up -d --no-deps --force-recreate sonarr"
has "${d}/log" "docker compose up -d --no-deps --force-recreate sftpgo"
has "${d}/log" "docker compose up -d --no-deps --force-recreate qui"
has "${d}/log" "docker compose up -d --no-deps --force-recreate rtorrent"
has "${d}/log" "docker compose up --no-start --no-deps --force-recreate syncthing"
hasnt "${d}/log" "docker compose up -d --no-deps --force-recreate syncthing" "a stopped container must stay stopped"
[[ "$(cat "${d}/containers/syncthing")" == "created new" ]] || fail "rename: syncthing $(cat "${d}/containers/syncthing")"
[[ "$(cat "${d}/containers/sonarr")" == "running new" ]] || fail "rename: sonarr $(cat "${d}/containers/sonarr")"
has "${d}/log" "sbox-docker-status"
has "${home}/rtorrent-door.txt" "URL:       https://new.example.com/rtorrent-add"
has "${home}/rtorrent-door.txt" "Password:  DoorToken4711"
hasnt "${d}/out" "DoorToken4711" "the token must not be printed"
hasnt "${d}/install.log" "DoorToken4711" "the token must not be logged"
grep -qx 'SBOX_WG_ENDPOINT=new.example.com' "${d}/sbox.conf" || fail "rename: WireGuard endpoint"
has "${home}/step_by_step_guide.txt" "new.example.com"
has "${d}/log" "sbox-health"
has "${d}/out" "Renamed to new.example.com. Updated:"
has "${d}/out" "Syncthing: its device name stays"
has "${d}/out" "WireGuard: peers already on your devices still connect to old.example.com"
has "${d}/out" "ruTorrent add-only door: set https://new.example.com/rtorrent-add"
has "${d}/out" "sbox hostname set New.Example.com --no-letsencrypt: done in"
hasnt "${d}/log" "sbox-le-install" "--no-letsencrypt"
ok "rename: OS, hosts, sbox.conf, .env, nginx, Authelia, vsftpd, dashboard, SFTPGo, qui, containers, door, WireGuard, guide"

run "${d}" -- hostname
((rc == 0)) || fail "status after rename: rc ${rc}: $(out "${d}")"
has "${d}/out" "Everything names new.example.com."
ok "status is in line after the rename"

# Again with the same name: nothing to change but SFTPGo's and qui's
# containers.
cp "${d}/etc/hosts" "${work}/hosts-before"
cp "${d}/authelia/users_database.yml" "${work}/users-before"
: >"${d}/log"
run "${d}" -- hostname set new.example.com --no-letsencrypt
((rc == 0)) || fail "re-run: rc ${rc}: $(out "${d}")"
cmp -s "${d}/etc/hosts" "${work}/hosts-before" || fail "re-run: /etc/hosts changed"
cmp -s "${d}/authelia/users_database.yml" "${work}/users-before" || fail "re-run: users_database.yml changed"
hasnt "${d}/log" "hostnamectl set-hostname" "re-run"
hasnt "${d}/log" "force-recreate sonarr" "re-run"
hasnt "${d}/log" "force-recreate syncthing" "re-run"
has "${d}/log" "force-recreate sftpgo"
has "${d}/log" "force-recreate qui"
[[ "$(cat "${d}/containers/syncthing")" == "created new" ]] || fail "re-run: syncthing started"
ok "re-run with the same name is idempotent"

# --- Let's Encrypt ---------------------------------------------------------------------------
d=$(new_dir le)
run "${d}" -- hostname set new.example.com --letsencrypt --email admin@example.com
((rc == 0)) || fail "le: rc ${rc}: $(out "${d}")"
has "${d}/log" "sbox-le-install --hostname new.example.com --email admin@example.com"
has "${d}/out" "Let's Encrypt certificate for new.example.com"
ok "--letsencrypt --email runs the LE installer for the new name"

d=$(new_dir lefail)
run "${d}" LE_FAIL=1 -- hostname set new.example.com --letsencrypt
((rc == 1)) || fail "le failure: rc ${rc}, expected 1: $(out "${d}")"
has "${d}/log" "sbox-le-install --hostname new.example.com"
has "${d}/out" "The server WAS renamed to new.example.com"
has "${d}/out" "sudo sbox install letsencrypt"
has "${d}/out" "Needs attention:"
grep -qx 'SBOX_WEB_HOST=new.example.com' "${d}/sbox.conf" || fail "le failure: not renamed"
[[ -f "${d}/nginx/ssl/new.example.com/fullchain.pem" ]] || fail "le failure: no placeholder"
[[ "$(cat "${d}/containers/sonarr")" == "running new" ]] || fail "le failure: containers not re-created"
has "${d}/home/seed/step_by_step_guide.txt" "new.example.com"
ok "a failed Let's Encrypt still renames everything and exits 1"

# Interactive: no flags; whiptail says No to Let's Encrypt.
d=$(new_dir ask)
run "${d}" SBOX_NONINTERACTIVE=0 WHIPTAIL_ANSWERS=1 -- hostname set new.example.com
((rc == 0)) || fail "ask: rc ${rc}: $(out "${d}")"
has "${d}/log" "whiptail Also request a new Let's Encrypt certificate for new.example.com now?"
hasnt "${d}/log" "sbox-le-install" "ask: answered No"
ok "without a flag a terminal is asked about Let's Encrypt"

# --- the old Let's Encrypt certificate -----------------------------------------------------------
le_old() { # $1 scenario: an old Let's Encrypt certificate (CA-signed copy + renewal file); $2 the certificate
  rm -rf "$1/nginx/ssl/old.example.com"
  mkdir -p "$1/nginx/ssl/old.example.com" "$1/le/renewal"
  cp "${2:-${certs}/le-fullchain.pem}" "$1/nginx/ssl/old.example.com/fullchain.pem"
  cp "${certs}/le-key.pem" "$1/nginx/ssl/old.example.com/key.pem"
  touch "$1/le/renewal/old.example.com.conf"
}
d=$(new_dir rmcert)
le_old "${d}"
run "${d}" -- hostname set new.example.com --no-letsencrypt --remove-old-cert
((rc == 0)) || fail "remove-old-cert: rc ${rc}: $(out "${d}")"
has "${d}/log" "certbot delete --non-interactive --cert-name old.example.com"
[[ ! -e "${d}/nginx/ssl/old.example.com" ]] || fail "remove-old-cert: folder kept"
ok "--remove-old-cert deletes the unused old certificate"

d=$(new_dir keepcert)
le_old "${d}"
run "${d}" -- hostname set new.example.com --no-letsencrypt --keep-old-cert
((rc == 0)) || fail "keep-old-cert: rc ${rc}: $(out "${d}")"
hasnt "${d}/log" "certbot delete" "keep-old-cert"
[[ -f "${d}/nginx/ssl/old.example.com/fullchain.pem" ]] || fail "keep-old-cert: certificate removed"
has "${d}/out" "sudo certbot delete --cert-name old.example.com && sudo rm -rf ${d}/nginx/ssl/old.example.com"
ok "--keep-old-cert keeps it and shows how to remove it later"

d=$(new_dir usedcert)
le_old "${d}"
printf 'ssl_certificate %s/nginx/ssl/old.example.com/fullchain.pem;\n' "${d}" >"${d}/nginx/sites-available/other-site.conf"
run "${d}" -- hostname set new.example.com --no-letsencrypt --remove-old-cert
((rc == 0)) || fail "used cert: rc ${rc}: $(out "${d}")"
hasnt "${d}/log" "certbot delete" "a certificate still in use"
[[ -f "${d}/nginx/ssl/old.example.com/fullchain.pem" ]] || fail "used cert: removed although a site uses it"
has "${d}/out" "Keeping the certificate of old.example.com"
ok "--remove-old-cert never deletes a certificate a config file still names"

d=$(new_dir askcert)
le_old "${d}"
run "${d}" SBOX_NONINTERACTIVE=0 WHIPTAIL_ANSWERS="1 0" -- hostname set new.example.com
((rc == 0)) || fail "ask cert: rc ${rc}: $(out "${d}")"
has "${d}/log" "whiptail The Let's Encrypt certificate of old.example.com is not used any more."
has "${d}/log" "certbot delete --non-interactive --cert-name old.example.com"
ok "without a flag a terminal is asked about the old certificate"

# --- a single-label name, without systemd, WireGuard on an IP ---------------------------------------
d=$(new_dir single)
sed -i 's/^SBOX_WG_ENDPOINT=.*/SBOX_WG_ENDPOINT=198.51.100.7/' "${d}/sbox.conf"
rmdir "${d}/systemd-run"
run "${d}" -- hostname set newbox --no-letsencrypt
((rc == 0)) || fail "single: rc ${rc}: $(out "${d}")"
[[ "$(cat "${d}/etc/hostname")" == newbox ]] || fail "single: /etc/hostname $(cat "${d}/etc/hostname")"
[[ "$(stat -c %a "${d}/etc/hostname")" == 644 ]] || fail "single: /etc/hostname mode"
has "${d}/log" "hostname newbox"
hasnt "${d}/log" "hostnamectl" "without systemd"
grep -qx "127.0.1.1${T}newbox" "${d}/etc/hosts" || fail "single: hosts $(cat "${d}/etc/hosts")"
grep -qx 'SBOX_HOSTNAME=newbox' "${d}/home/seed/docker/.env" || fail "single: .env SBOX_HOSTNAME"
grep -qx 'SBOX_AUTHELIA_HOST=newbox.local' "${d}/home/seed/docker/.env" || fail "single: .env SBOX_AUTHELIA_HOST"
openssl x509 -noout -ext subjectAltName -in "${d}/nginx/ssl/newbox/fullchain.pem" | grep -q 'DNS:newbox.local' || fail "single: SAN lacks newbox.local"
has "${d}/authelia/users_database.yml" 'email: "seed@newbox.local"'
has "${d}/home/seed/docker/sftpgo/oidc.env" "OIDC__CONFIG_URL=https://newbox.local/authelia"
has "${d}/home/seed/docker/qui/oidc.env" "QUI__OIDC_ISSUER=https://newbox.local/authelia"
grep -qx 'SBOX_WG_ENDPOINT=198.51.100.7' "${d}/sbox.conf" || fail "single: an IP endpoint was changed"
hasnt "${d}/out" "WireGuard: peers" "an IP endpoint needs no reminder"
ok "single-label name (.local for Authelia), no systemd, IP endpoint kept"

# A Docker container that fails to re-create: the rest still runs, exit 1.
d=$(new_dir dockerfail)
run "${d}" DOCKER_FAIL=sonarr -- hostname set new.example.com --no-letsencrypt
((rc == 1)) || fail "docker failure: rc ${rc}: $(out "${d}")"
has "${d}/out" "container sonarr: re-create failed"
has "${d}/home/seed/rtorrent-door.txt" "https://new.example.com/rtorrent-add"
ok "a failed container re-create is reported, the rename completes"

# --- the secondary web hostname (sbox hostname alias) ----------------------------------------
site_names() { sed -n 's/^    server_name \([^_].*\);$/\1/p' "$1/nginx/sites-available/sbox.conf"; }
d=$(new_dir aliasshow)
run "${d}" -- hostname alias
((rc == 0)) || fail "alias (unset): rc ${rc}: $(out "${d}")"
has "${d}/out" "No secondary web hostname is set."
hasnt "${d}/out" "done in" "showing the alias is not timed"
[[ ! -s "${d}/log" ]] || fail "showing the alias ran programs: $(cat "${d}/log")"
ok "alias: unset, read-only and untimed"

before=$(snapshot "${d}")
for bad in 192.0.2.10 2001:db8::1 cdnbox bad..example.com bad-.example.com cdn_x.example.com \
  old.example.com OLD.example.com cdn.old.example.com example.com; do
  expect_rc 2 hostname alias "${bad}"
done
has "${d}/out" "conflicts with the web host old.example.com"
expect_rc 2 hostname alias cdn.example.com --clear
expect_rc 2 hostname alias --clear cdn.example.com
expect_rc 2 hostname alias cdn.example.com other.example.com
expect_rc 2 hostname alias cdn.example.com --bogus
expect_rc 2 hostname alias ""
rm "${d}/markers/nginx"
expect_rc 1 hostname alias cdn.example.com
has "${d}/out" "needs the nginx app"
expect_rc 1 hostname alias --clear
touch "${d}/markers/nginx"
[[ "$(snapshot "${d}")" == "${before}" ]] || fail "a rejected hostname alias changed files"
[[ ! -s "${d}/log" ]] || fail "a rejected hostname alias ran programs: $(cat "${d}/log")"
# A single-label primary name is served by Authelia as <host>.local.
sed -i 's/^SBOX_WEB_HOST=.*/SBOX_WEB_HOST=newbox/' "${d}/sbox.conf"
expect_rc 2 hostname alias newbox.local
expect_rc 2 hostname alias www.newbox.local
ok "alias: IPs, bad names, names overlapping the web host and bad flags change nothing"

d=$(new_dir aliasdry)
before=$(snapshot "${d}")
run "${d}" -- hostname alias cdn.example.com --dry-run
((rc == 0)) || fail "alias dry run: rc ${rc}: $(out "${d}")"
[[ "$(snapshot "${d}")" == "${before}" ]] || fail "the alias dry run changed files"
hasnt "${d}/log" "systemctl restart" "alias dry run"
hasnt "${d}/log" "systemctl reload" "alias dry run"
has "${d}/out" "Would set SBOX_WEB_ALIAS in ${d}/sbox.conf."
has "${d}/out" "Dry run: nothing was changed."
printf 'SBOX_WEB_ALIAS=cdn.example.com\n' >>"${d}/sbox.conf"
before=$(snapshot "${d}")
run "${d}" -- hostname alias --clear --dry-run
((rc == 0)) || fail "alias --clear dry run: rc ${rc}: $(out "${d}")"
[[ "$(snapshot "${d}")" == "${before}" ]] || fail "the alias --clear dry run changed files"
hasnt "${d}/log" "systemctl restart" "alias --clear dry run"
has "${d}/out" "Would remove SBOX_WEB_ALIAS from ${d}/sbox.conf."
has "${d}/out" "Dry run: nothing was changed."
ok "alias: --dry-run changes nothing, setting and clearing"

# $1 = scenario, $2 = primary, $3 = secondary name.
both_names() {
  local conf="$1/authelia/configuration.yml" name
  [[ "$(site_names "$1")" == "$2 $3" ]] || fail "alias: server_name '$(site_names "$1")', expected '$2 $3'"
  has "$1/nginx/sites-available/sbox.conf" "ssl_certificate     /etc/nginx/ssl/$2/fullchain.pem;"
  for name in "$2" "$3"; do
    grep -qx -- "      - \"${name}\"" "${conf}" || fail "alias: access_control lacks ${name}: $(cat "${conf}")"
    grep -A2 -x -- "    - domain: \"${name}\"" "${conf}" >"$1/cookie" || fail "alias: no session cookie for ${name}"
    grep -qx -- "      authelia_url: \"https://${name}/authelia\"" "$1/cookie" || fail "alias: authelia_url of ${name}"
    grep -qx -- "      default_redirection_url: \"https://${name}/panel/\"" "$1/cookie" || fail "alias: redirection of ${name}"
  done
  rm -f "$1/cookie"
  [[ "$(grep -c '^    - domain: ' "${conf}")" == 2 ]] || fail "alias: expected two session cookies"
  grep -qx '    read: 16384' "${conf}" || fail "alias: Authelia read buffer"
  grep -qx '    write: 16384' "${conf}" || fail "alias: Authelia write buffer"
  has "${conf}" "issuer: \"$2\""
  has "${conf}" "- \"https://$2/qui/api/auth/oidc/callback\""
  hasnt "${conf}" "https://$3/qui/" "OpenID redirect URIs stay on the primary name"
  has "$1/dash/config.toml" "allowed_hosts = [\"$2\", \"$3\"]"
}

d=$(new_dir alias)
run "${d}" -- hostname alias CDN.Example.com
((rc == 0)) || fail "alias set: rc ${rc}: $(out "${d}")"
grep -qx 'SBOX_WEB_ALIAS=cdn.example.com' "${d}/sbox.conf" || fail "alias: sbox.conf"
grep -qx 'SBOX_WEB_HOST=old.example.com' "${d}/sbox.conf" || fail "alias: SBOX_WEB_HOST changed"
both_names "${d}" old.example.com cdn.example.com
has "${d}/log" "nginx -t"
has "${d}/log" "systemctl reload-or-restart nginx.service"
has "${d}/log" "authelia validate-config"
has "${d}/log" "systemctl restart authelia.service"
has "${d}/out" "Active on both https://old.example.com/ and https://cdn.example.com/."
has "${d}/out" "sudo sbox hostname alias --clear"
has "${d}/out" "sbox hostname alias CDN.Example.com: done in"
run "${d}" -- hostname alias
has "${d}/out" "Secondary web hostname (SBOX_WEB_ALIAS): cdn.example.com"
hasnt "${d}/out" "done in" "showing the alias is not timed"
ok "alias: nginx, Authelia (16 KB buffers, both domains) and the dashboard serve both names"

run "${d}" -- hostname
((rc == 0)) || fail "status with alias: rc ${rc}: $(out "${d}")"
has "${d}/out" "Everything names old.example.com."
hasnt "${d}/out" "  ! "
grep -Eq "SBOX_WEB_ALIAS: +cdn.example.com$" "${d}/out" || fail "status: alias row: $(out "${d}")"
grep -Eq "nginx server_name: +old.example.com cdn.example.com$" "${d}/out" || fail "status: server_name row"
grep -Eq "Authelia alias portal: +https://cdn.example.com/authelia$" "${d}/out" || fail "status: alias portal row"
grep -Eq "dashboard allowed_hosts: +old.example.com, cdn.example.com$" "${d}/out" || fail "status: dashboard row"
sed -i 's/^    server_name old.example.com cdn.example.com;$/    server_name old.example.com;/' "${d}/nginx/sites-available/sbox.conf"
sed -i '/authelia_url: "https:\/\/cdn.example.com\/authelia"/d' "${d}/authelia/configuration.yml"
sed -i 's/^allowed_hosts = .*/allowed_hosts = ["old.example.com"]/' "${d}/dash/config.toml"
run "${d}" -- hostname
has "${d}/out" "! nginx serves old.example.com, expected old.example.com cdn.example.com"
has "${d}/out" "! Authelia has no cookie domain/portal for the secondary host name cdn.example.com."
has "${d}/out" "! the dashboard accepts old.example.com, not old.example.com, cdn.example.com."
ok "status: in line with an alias; marks nginx, Authelia and the dashboard when they drop it"

sed -i 's/^SBOX_WEB_ALIAS=.*/SBOX_WEB_ALIAS=www.old.example.com/' "${d}/sbox.conf"
run "${d}" -- hostname
has "${d}/out" "! SBOX_WEB_ALIAS www.old.example.com overlaps the web host old.example.com and is ignored"
run "${d}" -- hostname alias
has "${d}/out" "It is ignored: it overlaps the web host old.example.com."
ok "a hand-set overlapping alias is ignored and marked"

# A rename keeps an alias that still fits, and drops one that no longer does.
d=$(new_dir aliasrename)
run "${d}" -- hostname alias cdn.example.com
((rc == 0)) || fail "alias rename setup: $(out "${d}")"
run "${d}" -- hostname set new.example.com --no-letsencrypt
((rc == 0)) || fail "rename with alias: rc ${rc}: $(out "${d}")"
grep -qx 'SBOX_WEB_ALIAS=cdn.example.com' "${d}/sbox.conf" || fail "rename: the alias was dropped"
both_names "${d}" new.example.com cdn.example.com
run "${d}" -- hostname
has "${d}/out" "Everything names new.example.com."
# The alias becomes the primary name, its parent domain, its subdomain.
for case in "cdn.example.com cdn.example.com" "cdn.example.net example.net" "cdn.example.org sub.cdn.example.org"; do
  read -r name new <<<"${case}"
  run "${d}" -- hostname alias "${name}"
  ((rc == 0)) || fail "alias ${name}: rc ${rc}: $(out "${d}")"
  run "${d}" -- hostname set "${new}" --no-letsencrypt
  ((rc == 0)) || fail "rename to ${new}: rc ${rc}: $(out "${d}")"
  has "${d}/out" "Cleared SBOX_WEB_ALIAS ${name} because it conflicts with the new host name ${new}."
  hasnt "${d}/sbox.conf" "SBOX_WEB_ALIAS"
  [[ "$(site_names "${d}")" == "${new}" ]] || fail "rename to ${new}: server_name $(site_names "${d}")"
  [[ "$(grep -c '^    - domain: ' "${d}/authelia/configuration.yml")" == 1 ]] || fail "rename to ${new}: cookies"
  has "${d}/dash/config.toml" "allowed_hosts = [\"${new}\"]"
done
ok "hostname set keeps a sibling alias and clears one equal to, above or below the new name"

d=$(new_dir aliasclear)
run "${d}" -- hostname alias cdn.example.com
((rc == 0)) || fail "alias clear setup: $(out "${d}")"
: >"${d}/log"
run "${d}" -- hostname alias --clear
((rc == 0)) || fail "alias --clear: rc ${rc}: $(out "${d}")"
hasnt "${d}/sbox.conf" "SBOX_WEB_ALIAS"
grep -qx 'SBOX_WEB_HOST=old.example.com' "${d}/sbox.conf" || fail "alias --clear: SBOX_WEB_HOST"
[[ "$(site_names "${d}")" == old.example.com ]] || fail "alias --clear: server_name $(site_names "${d}")"
hasnt "${d}/authelia/configuration.yml" "cdn.example.com"
[[ "$(grep -c '^    - domain: ' "${d}/authelia/configuration.yml")" == 1 ]] || fail "alias --clear: cookies"
grep -qx '      - "old.example.com"' "${d}/authelia/configuration.yml" || fail "alias --clear: access_control"
has "${d}/dash/config.toml" 'allowed_hosts = ["old.example.com"]'
has "${d}/log" "systemctl reload-or-restart nginx.service"
has "${d}/log" "systemctl restart authelia.service"
has "${d}/out" "Removed the secondary web hostname cdn.example.com."
before=$(snapshot "${d}")
: >"${d}/log"
run "${d}" -- hostname alias --clear
((rc == 0)) || fail "second --clear: rc ${rc}"
has "${d}/out" "No secondary web hostname is set."
[[ "$(snapshot "${d}")" == "${before}" && ! -s "${d}/log" ]] || fail "second --clear did something: $(cat "${d}/log")"
ok "alias --clear restores the single-name configs; a second one is a no-op"

# --- the alias and the Let's Encrypt certificate (SAN) ------------------------------------
# The stub LE installer logs its arguments; LE_FAIL=1 makes it fail.
san_case() { # $1 name, $2 certificate (default: the web host's name only)
  local d
  d=$(new_dir "$1")
  le_old "${d}" "${2:-}"
  printf '%s\n' "${d}"
}
with_alias() { # $1 name, $2 certificate: a server whose alias is already set
  local d
  d=$(san_case "$1" "${2:-}")
  run "${d}" -- hostname alias cdn.example.com --nossl
  ((rc == 0)) || fail "$1 setup: rc ${rc}: $(out "${d}")"
  : >"${d}/log"
  printf '%s\n' "${d}"
}
san=${certs}/le-san-fullchain.pem

d=$(san_case sanset)
run "${d}" -- hostname alias CDN.example.com
((rc == 0)) || fail "alias with LE: rc ${rc}: $(out "${d}")"
grep -qx "sbox-le-install --hostname old.example.com --alias cdn.example.com" "${d}/log" || fail "alias with LE: $(cat "${d}/log")"
both_names "${d}" old.example.com cdn.example.com
has "${d}/out" "The Let's Encrypt certificate covers both old.example.com and cdn.example.com"
has "${d}/out" "Full (Strict)"
ok "alias: a Let's Encrypt certificate gets the alias (sbox-le-install --alias)"

for args in "--nossl cdn.example.com" "cdn.example.com --nossl" "cdn.example.com --no-ssl"; do
  d=$(san_case "nossl-${args// /-}")
  read -r -a words <<<"${args}"
  run "${d}" -- hostname alias "${words[@]}"
  ((rc == 0)) || fail "alias ${args}: rc ${rc}: $(out "${d}")"
  hasnt "${d}/log" "sbox-le-install" "alias ${args}"
  both_names "${d}" old.example.com cdn.example.com
  has "${d}/out" "--nossl: the certificate of old.example.com stays as it is"
done
ok "alias: --nossl (any order, also --no-ssl) leaves the certificate alone"

d=$(san_case sancovered "${san}")
run "${d}" -- hostname alias cdn.example.com
((rc == 0)) || fail "alias covered: rc ${rc}: $(out "${d}")"
hasnt "${d}/log" "sbox-le-install" "the certificate already covers the alias"
has "${d}/out" "already covers cdn.example.com"
has "${d}/out" "covers both old.example.com and cdn.example.com"
ok "alias: no certbot run when the certificate already covers the name"

d=$(san_case sanlookalike "${certs}/le-lookalike.pem")
run "${d}" -- hostname alias cdn.example.com
((rc == 0)) || fail "alias lookalike: rc ${rc}: $(out "${d}")"
has "${d}/log" "sbox-le-install --hostname old.example.com --alias cdn.example.com"
for case in "0 cdn.example.com.evil.example.org" "0 CDN.Example.com.Evil.example.org" "0 old.example.com" \
  "1 cdn.example.com" "1 example.com" "1 evil.example.org"; do
  read -r want name <<<"${case}"
  got=0
  SBOX_LOG="" bash -c 'source "$1"; _sbox_cert_has_san "$2" "$3"' sh "${ROOT}/scripts/lib/common.sh" \
    "${certs}/le-lookalike.pem" "${name}" || got=$?
  ((got == want)) || fail "_sbox_cert_has_san ${name}: ${got}, expected ${want}"
done
ok "alias: only the whole DNS entry counts as covered"

d=$(san_case sanfail)
run "${d}" LE_FAIL=1 -- hostname alias cdn.example.com
((rc == 1)) || fail "alias with failing LE: rc ${rc}, expected 1: $(out "${d}")"
has "${d}/log" "sbox-le-install --hostname old.example.com --alias cdn.example.com"
grep -qx 'SBOX_WEB_ALIAS=cdn.example.com' "${d}/sbox.conf" || fail "alias with failing LE: not set"
both_names "${d}" old.example.com cdn.example.com
has "${d}/out" "The alias cdn.example.com IS active with the existing certificate of old.example.com"
has "${d}/out" "sudo sbox hostname alias cdn.example.com"
has "${d}/out" "sudo sbox install letsencrypt"
has "${d}/out" "Secondary web hostname: cdn.example.com"
ok "alias: a failed Let's Encrypt keeps the alias, warns and exits 1"

d=$(san_case sandry)
before=$(snapshot "${d}")
run "${d}" -- hostname alias --dry-run cdn.example.com
((rc == 0)) || fail "alias LE dry run: rc ${rc}: $(out "${d}")"
[[ "$(snapshot "${d}")" == "${before}" ]] || fail "the alias LE dry run changed files"
has "${d}/out" "Would run: sbox-le-install.sh --hostname old.example.com --alias cdn.example.com"
has "${d}/out" "Dry run: nothing was changed."
hasnt "${d}/log" "sbox-le-install" "alias dry run"
ok "alias: --dry-run names the certificate step and changes nothing"

d=$(new_dir sannole)
run "${d}" -- hostname alias cdn.example.com
((rc == 0)) || fail "alias without LE: rc ${rc}: $(out "${d}")"
hasnt "${d}/log" "sbox-le-install" "no Let's Encrypt certificate"
has "${d}/out" "No Let's Encrypt certificate is installed for old.example.com yet; run sudo sbox install letsencrypt"
run "${d}" -- hostname
has "${d}/out" "old.example.com: self-signed placeholder, expires"
hasnt "${d}/out" ", covers " "a placeholder gets no coverage note"
ok "alias: without a Let's Encrypt certificate certbot is not run"

d=$(with_alias sanstatus)
run "${d}" -- hostname
((rc == 0)) || fail "status, cert without the alias: rc ${rc}: $(out "${d}")"
grep -Eq "certificate: +old.example.com: .*, covers old.example.com only$" "${d}/out" || fail "status: coverage only: $(out "${d}")"
hasnt "${d}/out" "  ! " "a certificate without the alias is not drift"
d=$(with_alias sanstatusboth "${san}")
run "${d}" -- hostname
grep -Eq "certificate: +old.example.com: .*, covers old.example.com and cdn.example.com$" "${d}/out" || fail "status: coverage both: $(out "${d}")"
ok "status: says whether the certificate covers the alias, as information"

d=$(with_alias sanclear "${san}")
before=$(snapshot "${d}")
run "${d}" -- hostname alias --clear --dry-run
((rc == 0)) || fail "alias --clear LE dry run: rc ${rc}: $(out "${d}")"
[[ "$(snapshot "${d}")" == "${before}" ]] || fail "the alias --clear LE dry run changed files"
has "${d}/out" "Would run: sbox-le-install.sh --hostname old.example.com --no-alias"
hasnt "${d}/log" "sbox-le-install" "alias --clear dry run"
run "${d}" -- hostname alias --clear
((rc == 0)) || fail "alias --clear with LE: rc ${rc}: $(out "${d}")"
grep -qx "sbox-le-install --hostname old.example.com --no-alias" "${d}/log" || fail "alias --clear: $(cat "${d}/log")"
hasnt "${d}/sbox.conf" "SBOX_WEB_ALIAS"
has "${d}/out" "Removed the secondary web hostname cdn.example.com."
ok "alias --clear: takes the name out of the certificate (sbox-le-install --no-alias)"

for args in "--clear --nossl" "--nossl --clear" "--clear --no-ssl"; do
  d=$(with_alias "clear-${args// /-}" "${san}")
  read -r -a words <<<"${args}"
  run "${d}" -- hostname alias "${words[@]}"
  ((rc == 0)) || fail "alias ${args}: rc ${rc}: $(out "${d}")"
  hasnt "${d}/log" "sbox-le-install" "alias ${args}"
  hasnt "${d}/sbox.conf" "SBOX_WEB_ALIAS"
done
d=$(with_alias clearuncovered)
run "${d}" -- hostname alias --clear
((rc == 0)) || fail "alias --clear, cert without it: rc ${rc}: $(out "${d}")"
hasnt "${d}/log" "sbox-le-install" "the certificate does not cover the alias"
hasnt "${d}/sbox.conf" "SBOX_WEB_ALIAS"
ok "alias --clear: no certbot run with --nossl or when the certificate lacks the name"

d=$(with_alias clearfail "${san}")
run "${d}" LE_FAIL=1 -- hostname alias --clear
((rc == 1)) || fail "alias --clear with failing LE: rc ${rc}, expected 1: $(out "${d}")"
hasnt "${d}/sbox.conf" "SBOX_WEB_ALIAS"
[[ "$(site_names "${d}")" == old.example.com ]] || fail "alias --clear with failing LE: server_name $(site_names "${d}")"
has "${d}/out" "The secondary web hostname cdn.example.com WAS removed"
has "${d}/out" "sudo sbox install letsencrypt"
ok "alias --clear: a failed certificate refresh warns and exits 1, the alias is gone"

d=$(san_case nosslalone)
before=$(snapshot "${d}")
expect_rc 2 hostname alias --nossl
has "${d}/out" "--nossl needs a host name or --clear"
expect_rc 2 hostname alias --no-ssl
expect_rc 2 hostname alias --nossl --dry-run
[[ "$(snapshot "${d}")" == "${before}" && ! -s "${d}/log" ]] || fail "--nossl alone did something: $(cat "${d}/log")"
ok "alias: --nossl without a host or --clear is a usage error"

# --- the certbot deploy hook with two names (the real script) ------------------------------
d=$(new_dir deploy)
lineage="${d}/live/old.example.com"
mkdir -p "${lineage}" "${d}/live/_other"
for dir in "${lineage}" "${d}/live/_other"; do
  cp "${san}" "${dir}/fullchain.pem"
  cp "${certs}/le-key.pem" "${dir}/privkey.pem"
done
deploy() { # $1 lineage, $2 RENEWED_DOMAINS
  env -i PATH="${bin}:/usr/bin:/bin" STUB_LOG="${d}/log" RENEWED_LINEAGE="$1" RENEWED_DOMAINS="$2" \
    SBOX_SSL_DIR="${d}/ssl" SBOX_RUN_STATE="${d}/run" bash "${ROOT}/letsencrypt/sbox-deploy" >"${d}/out" 2>&1 ||
    fail "sbox-deploy: $(out "${d}")"
}
# certbot sorts the names, so the alias can come first.
deploy "${lineage}/" "cdn.example.com old.example.com"
cmp -s "${san}" "${d}/ssl/old.example.com/fullchain.pem" || fail "sbox-deploy: not in ssl/old.example.com: $(out "${d}")"
[[ ! -e "${d}/ssl/cdn.example.com" ]] || fail "sbox-deploy: copied to the alias's folder"
has "${d}/run/cert.json" '"host": "old.example.com"'
deploy "${d}/live/_other" "cdn.example.com old.example.com"
[[ -f "${d}/ssl/cdn.example.com/fullchain.pem" ]] || fail "sbox-deploy: no fallback to the first domain: $(out "${d}")"
ok "sbox-deploy: the folder is named after the lineage, not the first domain"

# --- sbox-le-install.sh (the real script; arguments and dry runs) --------------------------
le_rc() { # $1 expected rc; the rest the arguments
  local want=$1 got=0
  shift
  env -i PATH=/usr/bin:/bin SBOX_ROOT="${ROOT}" SBOX_LOG="" bash "${ROOT}/letsencrypt/sbox-le-install.sh" "$@" >"${work}/le.out" 2>&1 || got=$?
  ((got == want)) || fail "sbox-le-install.sh $*: rc ${got}, expected ${want}: $(cat "${work}/le.out")"
}
le_rc 0 --help
grep -qF -- "--hostname HOST" "${work}/le.out" || fail "sbox-le-install.sh --help does not name --hostname"
le_rc 2 --hostname
le_rc 2 --email
le_rc 2 --bogus
le_rc 2 --status extra
le_rc 2 --test extra
grep -qF -- "--alias HOST | --no-alias" <(env -i PATH=/usr/bin:/bin SBOX_ROOT="${ROOT}" SBOX_LOG="" bash "${ROOT}/letsencrypt/sbox-le-install.sh" --help) ||
  fail "sbox-le-install.sh --help does not name --alias and --no-alias"
le_rc 2 --alias
le_rc 2 --alias ""
le_rc 2 --alias cdn.example.com --no-alias
grep -qF "exclude each other" "${work}/le.out" || fail "--alias with --no-alias: $(cat "${work}/le.out")"
le_rc 2 --no-alias --alias cdn.example.com
ok "sbox-le-install.sh: --help, --hostname/--email/--alias need a value, --alias/--no-alias exclude each other, --status/--test stand alone"

# Dry runs with their own getent: names under .invalid do not resolve.
lebin="${work}/lebin"
mkdir -p "${lebin}"
cp "${bin}/id" "${lebin}/id"
# shellcheck disable=SC2016 # the stub body runs later
printf '%s\n' '#!/usr/bin/env bash' 'if [[ "$1" == ahosts ]]; then [[ "$2" != *.invalid.example.com ]] || exit 2; echo "192.0.2.9 STREAM"; exit 0; fi' \
  'exec /usr/bin/getent "$@"' >"${lebin}/getent"
chmod 0755 "${lebin}/getent"
d=$(new_dir ledry)
le_old "${d}"
le_dry() { # $1 expected rc; the rest the arguments
  local want=$1 got=0
  shift
  env -i PATH="${lebin}:/usr/bin:/bin" SBOX_ROOT="${ROOT}" SBOX_LOG="" SBOX_CONF="${d}/sbox.conf" SBOX_NGINX_DIR="${d}/nginx" \
    SBOX_LE_DIR="${d}/le" SBOX_NONINTERACTIVE=1 bash "${ROOT}/letsencrypt/sbox-le-install.sh" --dry-run "$@" >"${d}/out" 2>&1 || got=$?
  ((got == want)) || fail "sbox-le-install.sh --dry-run $*: rc ${got}, expected ${want}: $(out "${d}")"
}
both="certificate for old.example.com and cdn.example.com ("
only="certificate for old.example.com (webroot"
le_dry 0 --hostname old.example.com
has "${d}/out" "${only}"
le_dry 0 --hostname old.example.com --alias CDN.example.com
has "${d}/out" "${both}"
has "${d}/out" "cdn.example.com resolves to 192.0.2.9"
printf 'SBOX_WEB_ALIAS=cdn.example.com\n' >>"${d}/sbox.conf"
le_dry 0 --hostname old.example.com
has "${d}/out" "${both}"
le_dry 0 --hostname old.example.com --no-alias
has "${d}/out" "${only}"
hasnt "${d}/out" "cdn.example.com"
sed -i 's/^SBOX_WEB_ALIAS=.*/SBOX_WEB_ALIAS=cdn.example.x1/' "${d}/sbox.conf"
le_dry 0 --hostname old.example.com
has "${d}/out" "cdn.example.x1 is not a public DNS name"
has "${d}/out" "${only}"
le_dry 1 --hostname old.example.com --alias 192.0.2.10
has "${d}/out" "192.0.2.10 is not a public DNS name"
le_dry 1 --hostname old.example.com --alias www.old.example.com
has "${d}/out" "a parent or a subdomain"
le_dry 1 --hostname old.example.com --alias cdn.invalid.example.com
has "${d}/out" "cdn.invalid.example.com does not resolve in DNS"
ok "sbox-le-install.sh: the alias comes from --alias, --no-alias or SBOX_WEB_ALIAS and is checked before any change"

printf 'hostname tests passed\n'
