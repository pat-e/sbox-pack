#!/usr/bin/env bash
# test-compose.sh — sbox-compose, lint-compose.sh and the Docker app helpers
# in common.sh, in a scratch tree.
#
# The fragments here are made up (alpha, beta). render must concatenate the
# good ones and refuse the bad shapes; the lint must flag public ports, host
# networking, privileged containers and the Docker socket, and accept the
# real fragments in docker/compose.d. sbox_docker_app_install/remove run
# against stubs (id says root, runuser and docker only log), so the order of
# the steps is checked without Docker. When a working `docker compose` is on
# PATH, the rendered file must also pass `docker compose config`.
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

# A scratch sbox-pack tree with the library, sbox-compose and our fragments.
tree="${work}/tree"
mkdir -p "${tree}/scripts/lib" "${tree}/docker/compose.d"
cp "${ROOT}"/scripts/lib/{common,docker,web,security,dashboard,hostname,backup}.sh "${tree}/scripts/lib/"
cp "${ROOT}/scripts/sbox-compose" "${tree}/scripts/"
frag() { cat >"${tree}/docker/compose.d/$1.yml"; }

frag alpha <<'EOF'
# alpha: a test service
services:
  alpha:
    image: busybox:1.37
    container_name: alpha
    profiles: ["alpha"]
    restart: unless-stopped
    ports:
      - "127.0.0.1:18080:8080"
    volumes:
      - ./alpha:/config
EOF
frag beta <<'EOF'
services:
  beta:
    image: busybox:1.37
    profiles: ["beta"]
    restart: unless-stopped
    environment:
      - TZ=${TZ}
EOF

compose() { SBOX_ROOT="${tree}" bash "${tree}/scripts/sbox-compose" "$@"; }

# --- render ---------------------------------------------------------------
out=$(compose render) || fail "render failed"
[[ "$(grep -c '^services:' <<<"${out}")" == 1 ]] || fail "render: one services: key expected"
grep -q '^name: sbox$' <<<"${out}" || fail "render: no project name"
grep -q '^  alpha:$' <<<"${out}" || fail "render: alpha is missing"
grep -q '^  beta:$' <<<"${out}" || fail "render: beta is missing"
if grep -q '^# alpha: a test service' <<<"${out}"; then fail "render: a fragment's header comment leaked to the top level"; fi
ok "render concatenates the fragments"

# Every network gets the Linux bridge name br-<network>, with and without IPv6;
# "default" is declared even when no fragment names it.
printf '%s\n' 'SBOX_DOCKER_IPV6=no' >"${work}/v4.conf"
printf '%s\n' 'SBOX_DOCKER_IPV6=yes' >"${work}/v6.conf"
# networks_of <rendered file text>: its networks: section.
networks_of() { sed -n '/^networks:$/,$p' <<<"$1"; }
[[ "$(networks_of "$(SBOX_CONF="${work}/v4.conf" compose render)")" == 'networks:
  default:
    driver_opts:
      com.docker.network.bridge.name: br-default' ]] || fail "render: IPv4 networks"
v6_out=$(SBOX_CONF="${work}/v6.conf" compose render) || fail "render with IPv6 failed"
[[ "$(networks_of "${v6_out}")" == 'networks:
  default:
    enable_ipv6: true
    driver_opts:
      com.docker.network.bridge.name: br-default' ]] || fail "render: IPv6 networks"
ok "render names every bridge br-<network>"

if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
  printf '%s\n' "${out}" >"${work}/docker-compose.yml"
  printf '%s\n' 'TZ=Etc/UTC' 'COMPOSE_PROFILES=alpha' >"${work}/.env"
  err=$(cd "${work}" && docker compose -f docker-compose.yml config --quiet 2>&1) || fail "docker compose config rejects the rendered file: ${err}"
  printf '%s\n' "${v6_out}" >"${work}/docker-compose.yml"
  err=$(cd "${work}" && docker compose -f docker-compose.yml config --quiet 2>&1) || fail "docker compose config rejects the IPv6 file: ${err}"
  ok "docker compose config accepts it (IPv4 and IPv6)"
else
  printf 'skip: docker compose is not available; not validated with compose\n'
fi

empty="${work}/empty"
mkdir -p "${empty}/scripts/lib"
cp "${ROOT}"/scripts/lib/{common,docker,web,security,dashboard,hostname,backup}.sh "${empty}/scripts/lib/"
grep -qx 'services: {}' <(SBOX_ROOT="${empty}" bash "${tree}/scripts/sbox-compose" render) || fail "render: no fragments should give services: {}"
ok "render without fragments"

refuse() {
  local name=$1 want=$2
  local err
  if err=$(compose render 2>&1); then
    fail "render accepted ${name}"
  fi
  grep -q -- "${want}" <<<"${err}" || fail "render ${name}: expected '${want}', got: ${err}"
  rm -f "${tree}/docker/compose.d/gamma.yml"
}
printf '%s\n' 'services:' '  delta:' '    image: x' '    profiles: ["gamma"]' | frag gamma
refuse "a service named unlike its file" "must be named gamma"
printf '%s\n' 'services:' '  gamma:' '    image: x' | frag gamma
refuse "no profiles" 'needs profiles'
printf '%s\n' 'services:' '  gamma:' '    image: x' '    profiles: ["other"]' | frag gamma
refuse "the wrong profile" 'profiles must be'
printf '%s\n' 'services:' '  gamma:' '    profiles: ["gamma"]' 'volumes:' '  data: {}' | frag gamma
refuse "a second top-level key" 'nothing but services'
printf '%s\n' 'services:' '  gamma:' '    profiles: ["gamma"]' '  epsilon:' '    profiles: ["gamma"]' | frag gamma
refuse "two services" 'must be named gamma'
# br-<name> must fit in Linux's 15 characters.
printf '%s\n' 'services:' '  gamma:' '    profiles: ["gamma"]' '    networks:' '      - abcdefghijklm' | frag gamma
refuse "a network name of 13 characters" 'too long'
printf '%s\n' 'services:' '  gamma:' '    profiles: ["gamma"]' '    networks:' '      - abcdefghijkl' | frag gamma
compose render | grep -qx '      com.docker.network.bridge.name: br-abcdefghijkl' || fail "render refused a network name of 12 characters"
rm -f "${tree}/docker/compose.d/gamma.yml"
ok "render refuses bad fragment shapes and network names over 12 characters"

# --- lint -----------------------------------------------------------------
lint() { bash "${ROOT}/scripts/tests/lint-compose.sh" "$@"; }
lint "${tree}/docker/compose.d/alpha.yml" "${tree}/docker/compose.d/beta.yml" >/dev/null || fail "lint flags good fragments"
bad="${work}/bad.yml"
lint_refuses() {
  local name=$1 want=$2 msg
  if msg=$(lint "${bad}"); then fail "lint accepted ${name}"; fi
  grep -q -- "${want}" <<<"${msg}" || fail "lint ${name}: expected '${want}', got: ${msg}"
}
printf '%s\n' 'services:' '  x:' '    restart: unless-stopped' '    ports:' '      - "8989:8989"' >"${bad}"
lint_refuses "a public port" 'not on 127.0.0.1'
printf '%s\n' 'services:' '  x:' '    restart: unless-stopped' '    ports:' "      - '0.0.0.0:8989:8989'" >"${bad}"
lint_refuses "0.0.0.0" 'not on 127.0.0.1'
printf '%s\n' 'services:' '  x:' '    restart: unless-stopped' '    ports:' '      - target: 8989' '        published: 8989' >"${bad}"
lint_refuses "the long port syntax" 'not on 127.0.0.1'
printf '%s\n' 'services:' '  x:' '    restart: unless-stopped' '    ports: ["8989:8989"]' >"${bad}"
lint_refuses "an inline port list" 'one per line'
printf '%s\n' 'services:' '  x:' '    restart: unless-stopped' '    network_mode: host' >"${bad}"
lint_refuses "host networking" 'network_mode'
printf '%s\n' 'services:' '  x:' '    restart: unless-stopped' '    privileged: true' >"${bad}"
lint_refuses "privileged" 'privileged'
printf '%s\n' 'services:' '  x:' '    restart: unless-stopped' '    volumes:' '      - /var/run/docker.sock:/var/run/docker.sock' >"${bad}"
lint_refuses "the Docker socket" 'Docker socket'
printf '%s\n' 'services:' '  x:' '    restart: always' >"${bad}"
lint_refuses "restart: always" 'unless-stopped'
# The ports list ends where the indentation does: a later list is not ports.
printf '%s\n' 'services:' '  x:' '    restart: unless-stopped' '    ports:' '      - "127.0.0.1:1:1"' '    volumes:' '      - ./x:/config' >"${bad}"
lint "${bad}" >/dev/null || fail "lint: volumes after ports were read as ports"
# A P2P port with its comment passes.
printf '%s\n' 'services:' '  x:' '    restart: unless-stopped' '    ports:' '      - "42181:42181/udp" # public: peers (docs/apps/ports.md)' >"${bad}"
lint "${bad}" >/dev/null || fail "lint: a commented public port was refused"
printf '%s\n' 'services:' '  x:' '    restart: unless-stopped' '    ports:' '      - "50000-50020:50000-50020"' >"${bad}"
lint_refuses "a public port range" 'not on 127.0.0.1'
printf '%s\n' 'services:' '  x:' '    restart: unless-stopped' '    ports:' '      - "50000-50020:50000-50020" # public: Passive DCC' >"${bad}"
lint "${bad}" >/dev/null || fail "lint: a commented public port range was refused"
shopt -s nullglob
real=("${ROOT}"/docker/compose.d/*.yml)
if ((${#real[@]})); then
  lint "${real[@]}" || fail "lint: the real fragments break a rule"
fi
ok "lint (public ports, host network, privileged, socket, restart)"

# --- the real fragments ---------------------------------------------------
# Every fragment in docker/compose.d, rendered together, with all profiles
# on: the file `sbox install` would write with every Docker app selected.
real_out=$(SBOX_ROOT="${ROOT}" bash "${ROOT}/scripts/sbox-compose" render) || fail "render of docker/compose.d failed"
for f in "${real[@]}"; do
  app=$(basename "${f}" .yml)
  grep -q "^  ${app}:$" <<<"${real_out}" || fail "real render lacks ${app}"
  grep -q "^    container_name: ${app}$" "${f}" || fail "${f}: container_name must be ${app} (the dashboard and the hints use it)"
  # shellcheck disable=SC2016 # the literal compose variable, not a shell one
  grep -qF '    hostname: ${SBOX_HOSTNAME}' "${f}" || fail "${f}: needs hostname: \${SBOX_HOSTNAME} (every container carries the server's name)"
done
if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
  rd="${work}/real"
  mkdir -p "${rd}"
  printf '%s\n' "${real_out}" >"${rd}/docker-compose.yml"
  profiles=$(for f in "${real[@]}"; do basename "${f}" .yml; done | paste -sd, -)
  printf '%s\n' PUID=1000 PGID=1000 UMASK=002 TZ=Etc/UTC SBOX_HOME=/home/example SBOX_HOSTNAME=sbox.example.com "COMPOSE_PROFILES=${profiles}" >"${rd}/.env"
  cfg=$(cd "${rd}" && docker compose config 2>&1) || fail "docker compose config rejects docker/compose.d: ${cfg}"
  [[ "$(cd "${rd}" && docker compose config --services | wc -l)" == "${#real[@]}" ]] || fail "not every service is enabled by its profile"
  ok "docker/compose.d: ${#real[@]} services render and pass docker compose config with all profiles"
fi
for conf in v4 v6; do
  out6=$(SBOX_CONF="${work}/${conf}.conf" SBOX_ROOT="${ROOT}" bash "${ROOT}/scripts/sbox-compose" render) || fail "render of docker/compose.d (${conf}) failed"
  mapfile -t nets < <(sed -n '/^networks:$/,$s/^  \([a-z][a-z0-9-]*\):$/\1/p' <<<"${out6}")
  ((${#nets[@]})) || fail "real render (${conf}) declares no network"
  for net in "${nets[@]}"; do
    grep -qx "      com.docker.network.bridge.name: br-${net}" <<<"${out6}" || fail "real render (${conf}): network ${net} has no bridge name"
  done
  if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
    printf '%s\n' "${out6}" >"${rd}/docker-compose.yml"
    cfg=$(cd "${rd}" && docker compose config --quiet 2>&1) || fail "docker compose config rejects docker/compose.d (${conf}): ${cfg}"
  fi
done
ok "docker/compose.d: networks ${nets[*]} have br-<name> bridges (IPv4 and IPv6)"

# --- sbox_docker_app_install / remove against stubs -----------------------
bin="${work}/bin"
mkdir -p "${bin}"
stub() {
  printf '#!/usr/bin/env bash\n%s\n' "$2" >"${bin}/$1"
  chmod 0755 "${bin}/$1"
}
# shellcheck disable=SC2016 # the stub bodies run later, in the stubs
{
  stub id 'case "$1" in -u) [[ $# == 1 ]] && { echo 0; exit 0; } ;; -gn) echo seedgrp; exit 0 ;; -nG) echo seed; exit 0 ;; esac; exec /usr/bin/id "$@"'
  stub runuser 'printf "runuser %s (cwd %s)\n" "$*" "$PWD" >>"${STUB_LOG}"; while [[ "$1" != -- ]]; do shift; done; shift; exec "$@"'
  stub docker 'printf "docker %s\n" "$*" >>"${STUB_LOG}"'
  stub chown 'exit 0'
  stub install 'args=(); while (($#)); do case "$1" in -o|-g) shift 2 ;; *) args+=("$1"); shift ;; esac; done; exec /usr/bin/install "${args[@]}"'
}
dk="${work}/home/docker"
mkdir -p "${dk}"
printf '%s\n' 'SBOX_MASTER=seed' >"${work}/sbox.conf"
printf '%s\n' 'PUID=1000' 'COMPOSE_PROFILES=beta' >"${dk}/.env"
helper() {
  # shellcheck disable=SC2016 # the inner bash expands SBOX_ROOT
  env -i PATH="${bin}:/usr/bin:/bin" HOME="${work}" STUB_LOG="${work}/log" SBOX_FILES_DB="${work}/files.sha256" SBOX_EDITS_DIR="${work}/backup" \
    SBOX_ROOT="${tree}" SBOX_CONF="${work}/sbox.conf" SBOX_LOG="${work}/install.log" \
    SBOX_DOCKER_DIR="${dk}" SBOX_MARKERS="${work}/markers" \
    bash -c 'source "${SBOX_ROOT}/scripts/lib/common.sh"; '"$1" >"${work}/out" 2>&1
}
: >"${work}/log"
helper 'sbox_docker_app_install alpha "'"${work}"'/home/alpha-data"' || fail "install: $(cat "${work}/out")"
[[ -d "${dk}/alpha" && -d "${work}/home/alpha-data" ]] || fail "install: directories not created"
grep -q '^  alpha:$' "${dk}/docker-compose.yml" || fail "install: compose file not written"
grep -q '^SBOX_HOSTNAME=..*' "${dk}/.env" || fail "install: an old .env did not get SBOX_HOSTNAME: $(cat "${dk}/.env")"
[[ "$(awk -F= '$1 == "COMPOSE_PROFILES" { print $2 }' "${dk}/.env")" == beta,alpha ]] || fail "install: profile not added: $(cat "${dk}/.env")"
grep -q "^runuser -u seed -- docker compose -f .* config --quiet (cwd ${dk})$" "${work}/log" || fail "install: the new file was not validated as seed: $(cat "${work}/log")"
grep -q "^runuser -u seed -- docker compose up -d alpha (cwd ${dk})$" "${work}/log" || fail "install: not started as seed in ~/docker: $(cat "${work}/log")"
if compgen -G "${dk}/.docker-compose.*" >/dev/null; then fail "install: temp file left in ~/docker"; fi
ok "docker app install: dirs, compose file (validated), profile, up -d as the master user"

: >"${work}/log"
helper 'sbox_docker_app_install alpha' || fail "install again: $(cat "${work}/out")"
grep -q 'Unchanged: .*docker-compose.yml' "${work}/out" || fail "install again: the compose file was rewritten"
[[ "$(awk -F= '$1 == "COMPOSE_PROFILES" { print $2 }' "${dk}/.env")" == beta,alpha ]] || fail "install again: profiles changed"
ok "docker app install is idempotent"

: >"${work}/log"
helper 'sbox_docker_app_remove alpha 0' || fail "remove: $(cat "${work}/out")"
[[ "$(head -n 1 "${work}/log")" == "runuser -u seed -- docker compose stop alpha (cwd ${dk})" ]] || fail "remove: not stopped first: $(cat "${work}/log")"
grep -q 'docker compose rm -f alpha' "${work}/log" || fail "remove: container not removed"
[[ "$(awk -F= '$1 == "COMPOSE_PROFILES" { print $2 }' "${dk}/.env")" == beta ]] || fail "remove: profile still there"
[[ -d "${dk}/alpha" ]] || fail "remove: config deleted without --purge"
helper 'sbox_docker_app_remove alpha 1' || fail "purge: $(cat "${work}/out")"
[[ ! -e "${dk}/alpha" ]] || fail "purge: config dir kept"
[[ -d "${work}/home/alpha-data" ]] || fail "purge: a data directory was deleted"
ok "docker app remove: stop, rm, profile; --purge deletes only ~/docker/<app>"

ln -s /etc "${dk}/alpha"
if helper 'sbox_docker_app_install alpha'; then fail "install followed a symlinked app dir"; fi
grep -q 'symlink' "${work}/out" || fail "symlink: no reason given"
if helper 'sbox_docker_app_remove alpha 1'; then fail "purge followed a symlinked app dir"; fi
[[ -d /etc ]] || fail "unreachable"
rm -f "${dk}/alpha"
ok "symlinked ~/docker/<app> refused"

# sbox_docker_app_backup must pass -snl to 7z so in-container symlinks (dangling
# on the host, e.g. crazymax/rtorrent-rutorrent's /data/...) are stored as links
# instead of failing the backup with errno=2.
mkdir -p "${dk}/alpha"
ln -s /data/nonexistent "${dk}/alpha/in-container-link"
# shellcheck disable=SC2016 # the stub body runs later, in the stub
stub 7z 'printf "7z %s\n" "$*" >>"${STUB_LOG}"; prev=""; for a in "$@"; do [[ "$prev" == *".7z.new" ]] && break; prev=$a; done; : >"$prev"'
: >"${work}/log"
helper 'sbox_master_home() { printf "%s\n" "'"${work}/home"'"; }; sbox_docker_app_backup alpha' || fail "backup: $(cat "${work}/out")"
grep -q '^7z a -t7z -snl -mx=1 ' "${work}/log" || fail "backup did not pass -snl -mx=1 to 7z: $(cat "${work}/log")"
[[ -f "${work}/home/backup/docker/alpha-before-update.7z" ]] || fail "backup archive was not moved into place"
[[ "$(stat -c %a "${work}/home/backup/docker/alpha-before-update.7z")" == 600 ]] || fail "backup archive is not 0600"
ok "docker app backup passes -snl (preserves symlinks, ignores dangling targets)"

# sbox_nzbget_setup: never started and stopped = a note, nothing else; a
# change due = stop, write, start (a stopped one stays stopped); all set = no
# restart. The real applogin.py edits the file. No NZBGet runs here: the wait
# for it is stubbed, and so is the extension download for the names in
# $NZB_DOWNLOADS (it writes their manifest.json, as NZBGet unpacks it). With
# NZB_DOWNLOADS=offline the real download runs against a closed port.
cp "${ROOT}/scripts/lib/applogin.py" "${tree}/scripts/lib/"
NZB_DOWNLOADS="Completion ExtendedUnpacker"
nzb_case() {
  : >"${work}/log"
  # shellcheck disable=SC2016 # expanded by the helper's bash
  helper 'sbox_master_home() { printf "%s\n" "'"${work}/home"'"; }
    sbox_note() { log "$*"; }
    sbox_compose() { echo "$*" >>"$STUB_LOG"; }
    docker() { [[ $1 != ps ]] || echo "nzbget '"$1"'"; }
    _sbox_wait_url() { :; }
    _sbox_applogin() {
      local name
      if [[ $1 == nzbget-extensions-install && "'"${NZB_DOWNLOADS}"'" != offline ]]; then
        echo "download ${*:3}" >>"$STUB_LOG"
        for name in '"${NZB_DOWNLOADS}"'; do
          mkdir -p "'"${dk}"'/nzbget/scripts/${name}"
          printf "%s" "{\"options\": [{\"name\": \"Opt\", \"value\": 4}]}" >"'"${dk}"'/nzbget/scripts/${name}/manifest.json"
          echo "${name}"
        done
        [[ "'"${NZB_DOWNLOADS}"'" == "Completion ExtendedUnpacker" ]]
        return
      fi
      runuser -u seed -- python3 -I "${SBOX_ROOT}/scripts/lib/applogin.py" "$@"
    }
    SBOX_NZBGET_EXT_CATALOG=http://127.0.0.1:1/extensions.json
    SBOX_NZBGET_NEW='"${2:-0}"' sbox_nzbget_setup' || fail "sbox_nzbget_setup ($1): $(cat "${work}/out")"
  calls=$(grep -v '^runuser ' "${work}/log" || true)
}
mkdir -p "${dk}/nzbget"
nzb_case exited
[[ -z "${calls}" && "$(<"${work}/out")" == *"sudo sbox logins nzbget"* ]] || fail "nzbget stopped without settings: ${calls} $(cat "${work}/out")"
[[ -d "${work}/home/usenet/nzbget/import" && ! -e "${work}/home/Downloads" ]] || fail "nzbget: folders"
printf '%s\n' 'DestDir=/downloads/completed' 'ControlPort=6789' 'ControlPassword=x' >"${dk}/nzbget/nzbget.conf"
nzb_case running
[[ "${calls}" == $'stop nzbget\nstart nzbget' ]] || fail "nzbget setup while running: ${calls}"
for want in "DestDir=${work}/home/usenet/nzbget/complete" ControlPassword=; do
  grep -qx "${want}" "${dk}/nzbget/nzbget.conf" || fail "nzbget.conf lacks ${want}: $(cat "${dk}/nzbget/nzbget.conf")"
done
nzb_case running
[[ -z "${calls}" && "$(<"${work}/out")" == *"set up already"* ]] || fail "nzbget setup again restarted it: ${calls}"
printf '%s\n' 'ControlPort=6789' 'ControlPassword=x' >"${dk}/nzbget/nzbget.conf"
nzb_case exited
[[ -z "${calls}" ]] || fail "nzbget setup while stopped: ${calls}"
grep -qx 'ControlPassword=' "${dk}/nzbget/nzbget.conf" || fail "nzbget setup while stopped did not write nzbget.conf"
rm -rf "${dk}/nzbget" "${work}/home/usenet"
ok "nzbget setup: stop, edit, start only when a change is due; a stopped one stays stopped"

# A new install (SBOX_NZBGET_NEW=1) sets the buffers and DirectUnpack, sized by
# this machine's RAM; a later run keeps what the user changed.
mib=$(($(awk '$1 == "MemTotal:" { print $2 }' /proc/meminfo) / 1024))
cache=100
((mib < 3800)) || cache=250
((mib < 9800)) || cache=500
mkdir -p "${dk}/nzbget"
printf '%s\n' 'ControlPort=6789' 'ControlPassword=x' 'WriteBuffer=0' 'ArticleCache=0' 'ParBuffer=16' \
  'DirectUnpack=no' 'ContinuePartial=yes' 'AppendCategoryDir=yes' 'DirectRename=no' >"${dk}/nzbget/nzbget.conf"
nzb_case running 1
[[ "${calls}" == $'stop nzbget\nstart nzbget\ndownload --catalog http://127.0.0.1:1/extensions.json Completion ExtendedUnpacker\nstop nzbget\nstart nzbget' && "$(<"${work}/out")" == *"only on a new install"* ]] || fail "new nzbget: ${calls} $(cat "${work}/out")"
[[ "$(<"${work}/out")" == *"installed and enabled Completion and ExtendedUnpacker"* ]] || fail "new nzbget: no extension note: $(cat "${work}/out")"
for want in "Extensions=Completion, ExtendedUnpacker" Completion:Opt=4 ExtendedUnpacker:Opt=4; do
  grep -qx "${want}" "${dk}/nzbget/nzbget.conf" || fail "new nzbget.conf lacks ${want}: $(cat "${dk}/nzbget/nzbget.conf")"
done
for want in WriteBuffer=1024 "ArticleCache=${cache}" "ParBuffer=${cache}" DirectUnpack=yes ContinuePartial=no AppendCategoryDir=no DirectRename=no; do
  grep -qx "${want}" "${dk}/nzbget/nzbget.conf" || fail "new nzbget.conf lacks ${want}: $(cat "${dk}/nzbget/nzbget.conf")"
done
sed -i -e 's/^DirectUnpack=.*/DirectUnpack=no/' -e 's/^ArticleCache=.*/ArticleCache=0/' \
  -e 's/^ContinuePartial=.*/ContinuePartial=yes/' -e 's/^AppendCategoryDir=.*/AppendCategoryDir=yes/' \
  -e 's/^ControlPassword=.*/ControlPassword=x/' -e 's/^Extensions=.*/Extensions=/' "${dk}/nzbget/nzbget.conf"
nzb_case running
grep -qx 'Extensions=' "${dk}/nzbget/nzbget.conf" || fail "an existing NZBGet's disabled extensions were enabled again"
[[ "${calls}" == $'stop nzbget\nstart nzbget' && "$(<"${work}/out")" != *"performance settings"* ]] || fail "nzbget setup on an existing config: ${calls} $(cat "${work}/out")"
for want in ControlPassword= DirectUnpack=no ArticleCache=0 ContinuePartial=yes AppendCategoryDir=yes; do
  grep -qx "${want}" "${dk}/nzbget/nzbget.conf" || fail "user's nzbget.conf lacks ${want}: $(cat "${dk}/nzbget/nzbget.conf")"
done
rm -rf "${dk}/nzbget" "${work}/home/usenet"
ok "nzbget setup: first-run tuning on a new config only"

# The extensions of a new NZBGet: one of two, then none (GitHub unreachable,
# the real applogin.py). Neither fails the setup.
new_nzbget() {
  mkdir -p "${dk}/nzbget"
  printf '%s\n' 'ControlPort=6789' 'ControlPassword=x' 'Extensions=' >"${dk}/nzbget/nzbget.conf"
  nzb_case "$@"
}
NZB_DOWNLOADS=ExtendedUnpacker
new_nzbget running 1
grep -qx 'Extensions=ExtendedUnpacker' "${dk}/nzbget/nzbget.conf" || fail "one extension: $(cat "${dk}/nzbget/nzbget.conf")"
[[ "$(<"${work}/out")" == *"enabled ExtendedUnpacker ("* && "$(<"${work}/out")" == *"could not download Completion right now"* ]] || fail "one extension: $(cat "${work}/out")"
rm -rf "${dk}/nzbget"
NZB_DOWNLOADS=offline
new_nzbget running 1
[[ "${calls}" == $'stop nzbget\nstart nzbget' ]] || fail "no extension: restarted again: ${calls}"
grep -qx 'Extensions=' "${dk}/nzbget/nzbget.conf" || fail "no extension: $(cat "${dk}/nzbget/nzbget.conf")"
[[ "$(<"${work}/out")" == *"could not download the default extensions (Completion, ExtendedUnpacker)"* && "$(<"${work}/out")" == *"extension catalog http://127.0.0.1:1/"* ]] || fail "no extension: $(cat "${work}/out")"
rm -rf "${dk}/nzbget"
new_nzbget exited 1
[[ -z "${calls}" && "$(<"${work}/out")" != *Extension* ]] || fail "extensions of a stopped NZBGet: ${calls} $(cat "${work}/out")"
NZB_DOWNLOADS="Completion ExtendedUnpacker"
rm -rf "${dk}/nzbget" "${work}/home/usenet"
ok "nzbget extensions: enabled with their options on a new config; unreachable = a note"

# The log survives process substitution, just like a real CLI invocation.
: >"${work}/log"
helper "$(cat <<'TEST'
  sbox_compose_query() {
    echo "$*" >>"$STUB_LOG"
    echo '{"services":{"alpha":{"image":"busybox:1.37"}}}'
  }
  _sbox_compose_config_prime
  [[ "$(_sbox_compose_service_networks)" == "alpha sbox_default" ]]
  [[ "$(_sbox_compose_images)" == "alpha busybox:1.37" ]]
  [[ $(wc -l <"$STUB_LOG") == 1 ]]
  _sbox_compose_config_cache_clear
  [[ "$(_sbox_compose_images)" == "alpha busybox:1.37" ]]
TEST
)" || fail "compose snapshot: $(cat "${work}/out")"
[[ $(grep -cx 'config --format json' "${work}/log") == 2 ]] || fail "compose cache did not invalidate"
ok "one Compose render shared by network and image readers until cleared"

# gamma is missing. Docker emits the other rows and returns failure.
: >"${work}/log"
helper "$(cat <<'TEST'
  _sbox_compose_service_networks() { printf '%s\n' 'alpha a b' 'beta b' 'gamma c' 'delta d'; }
  sbox_docker_networks_prune() { :; }
  sbox_compose() { echo "$*" >>"$STUB_LOG"; }
  docker() {
    echo "${1} ${2} ${3} ${*:6}" >>"$STUB_LOG"
    printf '%s\n' '/beta|false|a ' '/alpha|true|b a ' '/delta|true|a '
    return 1
  }
  sbox_docker_networks_apply
TEST
)" || fail "network batch: $(cat "${work}/out")"
[[ $(<"${work}/log") == 'inspect --type container alpha beta gamma delta
up --no-start --no-deps --force-recreate beta
up -d --no-deps --force-recreate delta' ]] || fail "network calls: $(cat "${work}/log")"
ok "one network inspect skips missing and unchanged apps and preserves stopped state"

batch_stubs=$(cat <<'TEST'
  _sbox_compose_images() {
    printf '%s\n' 'alpha busybox:1.37' 'beta jlesage/jdownloader-2:latest' 'gamma busybox:1.37' 'other excluded'
  }
  sbox_compose() { echo "$*" >>"$STUB_LOG"; }
  docker() {
    if [[ $1 == inspect ]]; then
      echo "${1} ${2} ${3} ${*:6}" >>"$STUB_LOG"
      printf '%s\n' '/beta|old' '/alpha|current'
      return 1
    fi
    if [[ $1 == ps ]]; then
      printf '%s\n' 'beta exited' 'alpha running'
      return 0
    fi
    echo "images ${*:5}" >>"$STUB_LOG"
    if [[ $4 == '{{.Id}}' ]]; then
      echo current
    else
      printf '%s\n' 'new|alias:latest jlesage/jdownloader-2:latest|' 'current|busybox:1.37|busybox@sha256:example'
    fi
  }
TEST
)
: >"${work}/log"
helper "${batch_stubs}
  SBOX_UPDATE_NO_BACKUP=1 sbox_docker_update_apps alpha beta gamma" || fail "update batch: $(cat "${work}/out")"
[[ $(<"${work}/log") == 'inspect --type container alpha beta gamma
images busybox:1.37 jlesage/jdownloader-2:latest
stop beta
up --no-start --no-deps beta
up -d --no-deps alpha gamma' ]] || fail "update calls: $(cat "${work}/log")"
ok "targeted updates batch selected containers and unique images, including missing containers"

: >"${work}/log"
helper "${batch_stubs}
  sbox_docker_image_states() { printf '%s\n' 'alpha busybox@sha256:example same' 'beta custom same' 'gamma missing missing'; }
  sbox_docker_check_report" || fail "check batch: $(cat "${work}/out")"
[[ $(<"${work}/log") == 'inspect --type container alpha beta
images busybox@sha256:example custom
images custom' ]] || fail "check calls: $(cat "${work}/log")"
grep -q 'beta .*new image downloaded, not running yet' "${work}/out" || fail "check missed downloaded image"
ok "check matches digests and retries only unmatched image names"

# update_case <project> [app...]: sbox_docker_update_apps [app...] with only
# the Compose calls recorded (in ${calls}). <project> describes the enabled
# apps as "name:image:state ...": image same | new (the container runs an
# older one), state running | exited | created | none (no container).
# UPDATE_ENV sets variables, HOLD=<app> makes that app's backup fail.
UPDATE_ENV="SBOX_UPDATE_NO_BACKUP=1"
HOLD=""
update_case() {
  local project=$1
  shift
  : >"${work}/log"
  helper "
    project='${project}'
    $(cat <<'TEST'
    _sbox_compose_images() { local a; for a in ${project}; do echo "${a%%:*} img-${a%%:*}"; done; }
    docker() {
      local a name image state
      for a in ${project}; do
        IFS=: read -r name image state <<<"${a}"
        case "$*" in
          'image inspect '*) echo "current|img-${name}|" ;;
          'ps '*) [[ ${state} == none ]] || echo "${name} ${state}" ;;
          'inspect '*)
            [[ ${state} != none ]] || continue
            if [[ ${image} == new ]]; then echo "/${name}|old"; else echo "/${name}|current"; fi
            ;;
          *) echo "unexpected: docker $*" >>"$STUB_LOG" ;;
        esac
      done
    }
    sbox_compose() { echo "$*" >>"$STUB_LOG"; }
TEST
)
    sbox_docker_app_backup() { echo \"backup \$1\" >>\"\$STUB_LOG\"; [[ \$1 != '${HOLD}' ]]; }
    export ${UPDATE_ENV}
    sbox_docker_update_apps $*
  " || fail "update (${project}): $(cat "${work}/out")"
  calls=$(<"${work}/log")
  # Whatever the case: no `up` that starts containers names a stopped app,
  # and none is project-wide (that would start every stopped app).
  local call a
  while read -r call; do
    [[ "${call}" == up\ * && "${call}" != *--no-start* ]] || continue
    [[ "${call}" == *" --no-deps "* ]] || fail "update (${project}): up could start a dependency: ${call}"
    [[ "${call##* }" != -* ]] || fail "update (${project}): project-wide up -d: ${call}"
    for a in ${project}; do
      [[ "${a}" != *:exited && "${a}" != *:created ]] || [[ " ${call} " != *" ${a%%:*} "* ]] ||
        fail "update (${project}): starts the stopped ${a%%:*}: ${call}"
    done
  done <<<"${calls}"
}
expect() { [[ "${calls}" == "$2" ]] || fail "$1: ${calls}"; }

# Full update, no new image.
update_case 'alpha:same:running beta:same:running'
expect "full, all running" 'up -d --remove-orphans --no-deps alpha beta'
update_case 'alpha:same:exited beta:same:created'
expect "full, all stopped" 'up --no-start --remove-orphans --no-deps alpha beta'
grep -q 'left stopped: alpha beta' "${work}/out" || fail "full, all stopped: not said: $(cat "${work}/out")"
update_case 'alpha:same:exited beta:same:running gamma:same:none delta:same:created'
expect "full, mixed" 'up -d --remove-orphans --no-deps beta gamma
up --no-start --no-deps alpha delta'
ok "full update without new images: running and missing apps up -d, stopped ones (exited, created) only refreshed with --no-start, orphans removed once"

# Full update, new images.
update_case 'alpha:new:running'
expect "full, all images new" 'stop alpha
up -d --no-deps alpha
up --no-start --remove-orphans --no-recreate'
update_case 'alpha:new:exited beta:new:created'
expect "full, all stopped, images new" 'stop alpha
up --no-start --no-deps alpha
stop beta
up --no-start --no-deps beta
up --no-start --remove-orphans --no-recreate'
update_case 'alpha:new:exited beta:new:running gamma:same:exited delta:same:running'
expect "full, mixed, images new" 'stop alpha
up --no-start --no-deps alpha
stop beta
up -d --no-deps beta
up -d --remove-orphans --no-deps delta
up --no-start --no-deps gamma'
update_case 'alpha:new:running beta:same:exited'
expect "full, new image next to a stopped app" 'stop alpha
up -d --no-deps alpha
up --no-start --remove-orphans --no-deps beta'
update_case 'alpha:new:running beta:new:exited'
expect "full, every image new, one app stopped" 'stop alpha
up -d --no-deps alpha
stop beta
up --no-start --no-deps beta
up --no-start --remove-orphans --no-recreate'
ok "full update with new images: stopped apps recreated without a start, orphan cleanup starts nothing"

# A failed backup: the app stays on its old image, running or stopped.
UPDATE_ENV="SBOX_UPDATE_NO_BACKUP=0" HOLD=alpha
update_case 'alpha:new:running beta:new:exited'
expect "held running app" 'stop alpha
backup alpha
start alpha
stop beta
backup beta
up --no-start --no-deps beta
up --no-start --remove-orphans --no-recreate'
update_case 'alpha:new:exited beta:same:exited'
expect "held stopped app" 'stop alpha
backup alpha
up --no-start --remove-orphans --no-deps beta'
UPDATE_ENV="SBOX_UPDATE_NO_BACKUP=1" HOLD=""
ok "failed backup: the app keeps its old image and its state, also through the orphan cleanup"

# Targeted updates: only the named apps, no orphan cleanup.
update_case 'alpha:same:running beta:same:exited' alpha
expect "targeted, running" 'up -d --no-deps alpha'
update_case 'alpha:same:exited beta:same:running' alpha
expect "targeted, stopped" 'up --no-start --no-deps alpha'
update_case 'alpha:new:exited beta:same:running' alpha
expect "targeted, stopped, new image" 'stop alpha
up --no-start --no-deps alpha'
update_case 'alpha:new:running beta:new:exited' alpha
expect "targeted, new image" 'stop alpha
up -d --no-deps alpha'
UPDATE_ENV="SBOX_DRY_RUN=1"
update_case 'alpha:new:exited beta:new:running gamma:same:exited'
expect "dry run" ''
grep -q 'recreate it on the new image without starting it' "${work}/out" || fail "dry run: $(cat "${work}/out")"
UPDATE_ENV="SBOX_UPDATE_NO_BACKUP=1"
ok "targeted updates keep stopped apps stopped and leave the rest alone; --dry-run calls no Compose command"

# A network whose IPv6 setting or bridge name differs is removed and created
# again. alpha runs, beta was stopped, qbittorrent was stopped and re-created
# since (created), gamma has no container; "mine" is a container of the user's,
# "orphan" one of a service that is not enabled. The first `up` after the
# removal creates the network and moves its gateway.
# sync_case <qbittorrent state> <IPv6 wanted> <EnableIPv6 and bridge before>
sync_case() {
  : >"${work}/log"
  rm -f "${work}/switched"
  mkdir -p "${work}/markers" "${dk}/qbittorrent/qBittorrent"
  : >"${work}/markers/qbittorrent"
  : >"${dk}/qbittorrent/qBittorrent/qBittorrent.conf"
  helper "
    qbt_state=$1 want6=$2 before='$3'
    switched='${work}/switched'
    $(cat <<'TEST'
    sbox_docker_ipv6() { [[ ${want6} == true ]]; }
    sbox_docker_networks() { echo sbox_default; }
    sbox_docker_networks_prune() { :; }
    sbox_app_field() { echo "$1"; }
    sbox_compose_query() {
      if [[ "$*" == 'config --services' ]]; then
        printf '%s\n' alpha beta gamma qbittorrent
        return 0
      fi
      printf '{"networks":{"default":{"name":"sbox_default","enable_ipv6":%s,"driver_opts":{"com.docker.network.bridge.name":"br-default"}}},' "${want6}"
      printf '"services":{"alpha":{"image":"a"},"beta":{"image":"b"},"gamma":{"image":"new"},"qbittorrent":{"image":"q"}}}\n'
    }
    sbox_compose() { echo "$*" >>"$STUB_LOG"; [[ $1 != up ]] || : >"${switched}"; }
    _sbox_applogin() { echo "applogin $1 $3" >>"$STUB_LOG"; }
    docker() {
      case "$*" in
        'ps -a --filter network='*) printf '%s\n' 'alpha|sbox|alpha|False' 'mine|||' 'beta|sbox|beta|False' 'orphan|sbox|delta|False' ;;
        'ps '*) printf '%s\n' 'alpha running' 'beta exited' "qbittorrent ${qbt_state}" ;;
        'image inspect new') return 1 ;;
        'image inspect '*) ;;
        'network disconnect '* | 'network rm '* | 'network connect '*) echo "$*" >>"$STUB_LOG" ;;
        *EnableIPv6*) if [[ -e "${switched}" ]]; then echo "${want6} br-default"; else echo "${before}"; fi ;;
        *IPAM*) if [[ -e "${switched}" ]]; then echo '172.30.0.1 '; else echo '172.20.0.1 '; fi ;;
        *) echo "unexpected: docker $*" >>"$STUB_LOG" ;;
      esac
    }
    sbox_docker_network_sync
TEST
)" || fail "network sync ($*): $(cat "${work}/out")"
  calls=$(<"${work}/log")
}
# The parts every switch shares; $1 = services started, $2 = the rest.
switch_calls() {
  printf '%s\n' 'pull gamma' 'stop' 'network disconnect -f sbox_default mine' \
    'network disconnect -f sbox_default orphan' 'network rm sbox_default' \
    'up --no-start --force-recreate' "up -d --no-deps $1" \
    'network connect sbox_default mine' 'network connect sbox_default orphan'
  printf '%s' "$2"
}
for state in exited created; do
  # IPv6 switched on; the bridge is named already.
  sync_case "${state}" true 'false br-default'
  expect "network sync (IPv6), qbittorrent ${state}" "$(switch_calls 'alpha gamma' 'applogin qbittorrent-bypass 172.30.0.1/32')"
  grep -q 'change (IPv6 on)' "${work}/out" || fail "no IPv6 message: $(cat "${work}/out")"
done
sync_case running false 'false <no value>'
expect "network sync (bridge name), qbittorrent running" "$(switch_calls 'alpha gamma qbittorrent' 'stop qbittorrent
applogin qbittorrent-bypass 172.30.0.1/32
start qbittorrent')"
grep -q 'change (bridges named br-<network>)' "${work}/out" || fail "no bridge message: $(cat "${work}/out")"
grep -q '(left stopped: beta)' "${work}/out" || fail "no note naming the stopped app: $(cat "${work}/out")"
sync_case exited true 'false <no value>'
grep -q 'change (IPv6 on, bridges named br-<network>)' "${work}/out" || fail "no combined message: $(cat "${work}/out")"
sync_case running false 'false br-default'
expect "network sync, nothing to change" ''
printf '%s\n' 'PUID=1000' 'COMPOSE_PROFILES=' >"${work}/noprofiles.env"
helper "export SBOX_COMPOSE_ENV='${work}/noprofiles.env'
  sbox_docker_networks() { echo sbox_default; }
  sbox_docker_networks_prune() { echo pruned >>\"\$STUB_LOG\"; }
  sbox_compose() { echo \"\$*\" >>\"\$STUB_LOG\"; }
  : >\"\$STUB_LOG\"
  sbox_docker_network_sync" || fail "network sync without profiles: $(cat "${work}/out")"
[[ $(<"${work}/log") == pruned ]] || fail "network sync without profiles: $(cat "${work}/log")"
ok "network switch (IPv6, bridge name): stopped apps are re-created but never started, other containers are attached again, qBittorrent's bypass follows the gateway; nothing to do = no call"

# The same against the real Docker daemon, in a scratch Compose project: two
# networks Docker named br-<12 hex> (one without Compose's config hash, which
# Compose alone would keep) become br-<name>. Nothing is downloaded; skipped
# without a daemon or a local Debian/Alpine/BusyBox image.
real_image=""
if env -i PATH=/usr/bin:/bin HOME="${work}" docker info >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
  real_image=$(docker image ls --format '{{.Repository}}:{{.Tag}}' | grep -E -m1 '^(alpine|debian|busybox):[^<]+$' || true)
fi
if [[ -z "${real_image}" ]]; then
  printf 'skip: no Docker daemon with a local Debian/Alpine/BusyBox image; bridge names not tried for real\n'
else
  proj="sbxt$$" na="t$$a" nb="t$$b"
  real_cleanup() {
    local ids
    mapfile -t ids < <(docker ps -aq --filter "label=com.docker.compose.project=${proj}"; docker ps -aq --filter "name=^${proj}-mine")
    ((${#ids[@]} == 0)) || docker rm -f -v "${ids[@]}" >/dev/null 2>&1 || true
    docker network rm "${proj}_${na}" "${proj}_${nb}" >/dev/null 2>&1 || true
  }
  trap 'real_cleanup; rm -rf "${work}"' EXIT
  rtree="${work}/rtree" rdk="${work}/rdocker" rbin="${work}/rbin"
  mkdir -p "${rtree}/scripts/lib" "${rtree}/docker/compose.d" "${rdk}" "${rbin}"
  cp "${tree}"/scripts/lib/*.sh "${rtree}/scripts/lib/"
  cp "${tree}/scripts/sbox-compose" "${rtree}/scripts/"
  cp "${bin}/runuser" "${rbin}/"
  rfrag() {
    local app=$1
    shift
    {
      printf '%s\n' 'services:' "  ${app}:" "    image: ${real_image}" "    profiles: [\"${app}\"]" \
        '    command: ["sleep", "600"]' '    stop_grace_period: 1s' '    volumes:' '      - /anon' '    networks:'
      printf '      - %s\n' "$@"
    } >"${rtree}/docker/compose.d/${app}.yml"
  }
  rfrag xrun "${na}" "${nb}"
  rfrag xexit "${na}"
  rfrag xnew "${nb}"
  printf '%s\n' 'COMPOSE_PROFILES=xrun,xexit,xnew' >"${rdk}/.env"
  SBOX_CONF="${work}/v4.conf" SBOX_ROOT="${rtree}" bash "${rtree}/scripts/sbox-compose" render >"${work}/named.yml" || fail "render for the real test"
  # The file as earlier releases wrote it: no driver_opts.
  sed '/^    driver_opts:$/,+1d' "${work}/named.yml" >"${rdk}/docker-compose.yml"
  dc() { (cd "${rdk}" && COMPOSE_PROJECT_NAME="${proj}" docker compose "$@" >"${work}/dc.out" 2>&1) || fail "docker compose $*: $(cat "${work}/dc.out")"; }
  docker network create --label "com.docker.compose.project=${proj}" --label "com.docker.compose.network=${nb}" "${proj}_${nb}" >/dev/null
  dc up -d
  dc stop xexit
  dc rm -sf xnew
  dc up --no-start xnew
  docker exec "${proj}-xrun-1" sh -c 'echo kept >/anon/file'
  docker run -d --name "${proj}-mine" --network "${proj}_${na}" "${real_image}" sleep 600 >/dev/null
  docker create --name "${proj}-mine2" --network "${proj}_${na}" "${real_image}" sleep 600 >/dev/null
  state_of() { docker inspect -f '{{.State.Status}}' "$1"; }
  bridge_of() { docker network inspect "$1" -f '{{index .Options "com.docker.network.bridge.name"}}'; }
  [[ "$(bridge_of "${proj}_${na}")$(bridge_of "${proj}_${nb}")" != *br-* && "$(state_of "${proj}-xnew-1")" == created ]] || fail "real test: setup"
  cp "${work}/named.yml" "${rdk}/docker-compose.yml"
  real_sync() {
    # shellcheck disable=SC2016 # the inner bash expands SBOX_ROOT
    env -i PATH="${rbin}:/usr/bin:/bin" HOME="${work}" STUB_LOG="${work}/log" SBOX_ROOT="${rtree}" \
      SBOX_CONF="${work}/sbox.conf" SBOX_LOG="${work}/install.log" SBOX_DOCKER_DIR="${rdk}" SBOX_MARKERS="${work}/rmarkers" \
      SBOX_FILES_DB="${work}/files.sha256" SBOX_EDITS_DIR="${work}/backup" \
      SBOX_COMPOSE_PROJECT="${proj}" COMPOSE_PROJECT_NAME="${proj}" \
      bash -c 'source "${SBOX_ROOT}/scripts/lib/common.sh"; sbox_docker_network_sync' >"${work}/out" 2>&1
  }
  real_sync || fail "real network sync: $(cat "${work}/out")"
  for net in "${na}" "${nb}"; do
    [[ "$(bridge_of "${proj}_${net}")" == "br-${net}" && -e "/sys/class/net/br-${net}" ]] ||
      fail "real network sync: ${net} has no bridge br-${net}: $(cat "${work}/out")"
  done
  [[ "$(state_of "${proj}-xrun-1") $(state_of "${proj}-xexit-1") $(state_of "${proj}-xnew-1")" == 'running created created' ]] ||
    fail "real network sync: states $(docker ps -a --filter "label=com.docker.compose.project=${proj}" --format '{{.Names}} {{.State}}')"
  [[ "$(docker exec "${proj}-xrun-1" cat /anon/file)" == kept ]] || fail "real network sync lost an anonymous volume"
  [[ "$(state_of "${proj}-mine") $(state_of "${proj}-mine2")" == 'running created' ]] || fail "real network sync changed the state of other containers"
  for c in mine mine2; do
    docker inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}}{{end}}' "${proj}-${c}" | grep -qx "${proj}_${na}" ||
      fail "real network sync: ${c} is not attached again: $(cat "${work}/out")"
  done
  docker start "${proj}-mine2" "${proj}-xexit-1" "${proj}-xnew-1" >/dev/null || fail "real network sync: a stopped container cannot start on the new network"
  real_sync || fail "second real network sync: $(cat "${work}/out")"
  if grep -q 'The Docker networks change' "${work}/out"; then fail "a second run switched again: $(cat "${work}/out")"; fi
  real_cleanup
  ok "real Docker: br-<12 hex> bridges become br-<name> (also without a config hash); stopped stay stopped, anonymous volumes and other containers kept, a re-run changes nothing"
fi

# The helpers behind the login migrations (0004, 0005, 0035, 0036, 0049), which
# sbox update runs as well: each restores the state it found.
state_case() {
  : >"${work}/log"
  mkdir -p "${dk}/syncthing" "${dk}/sftpgo"
  printf '<gui></gui>\n' >"${dk}/syncthing/config.xml"
  helper "
    state=$1
    $(cat <<'TEST'
    sbox_app_field() { echo "$1"; }
    sbox_master_home() { echo /home/seed; }
    sbox_docker_gateway() { echo 172.20.0.1; }
    sbox_sftpgo_oidc_refresh() { :; }
    sbox_qui_oidc_refresh() { :; }
    _sbox_qui_oidc_ready() { :; }
    sbox_authelia_host() { echo sbox.example.com; }
    _sbox_wait_url() { :; }
    curl() { echo oidc; }
    sbox_compose() { echo "${*:1:4}" >>"$STUB_LOG"; }
    _sbox_applogin() { echo "applogin $1" >>"$STUB_LOG"; }
    docker() { printf '%s\n' "qbittorrent ${state}" "syncthing ${state}" "sftpgo ${state}" "qui ${state}"; }
    sbox_qbt_save_path
    sbox_app_sso qbittorrent
    sbox_app_sso syncthing
    sbox_app_sso sftpgo
    sbox_app_sso qui
TEST
)" || fail "app helpers ($1): $(cat "${work}/out")"
  calls=$(grep -v '^applogin' "${work}/log")
  [[ $(grep -c '^applogin' "${work}/log") == 6 ]] || fail "app helpers ($1): settings not applied: $(cat "${work}/log")"
}
for state in exited created; do
  state_case "${state}"
  expect "app helpers, ${state}" 'run --rm --no-deps -T
up --no-start --no-deps --force-recreate
run --rm --no-deps -T
up --no-start --no-deps --force-recreate'
done
state_case running
expect "app helpers, running" 'stop qbittorrent
start qbittorrent
stop qbittorrent
start qbittorrent
stop syncthing
start syncthing
stop sftpgo
run --rm --no-deps -T
up -d --force-recreate sftpgo
stop qui
run --rm --no-deps -T
up -d --no-deps --force-recreate'
ok "login helpers apply their settings to a stopped app without starting it"

printf 'compose tests passed\n'
