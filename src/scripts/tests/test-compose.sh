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

if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
  printf '%s\n' "${out}" >"${work}/docker-compose.yml"
  printf '%s\n' 'TZ=Etc/UTC' 'COMPOSE_PROFILES=alpha' >"${work}/.env"
  err=$(cd "${work}" && docker compose -f docker-compose.yml config --quiet 2>&1) || fail "docker compose config rejects the rendered file: ${err}"
  ok "docker compose config accepts it"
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
ok "render refuses bad fragment shapes"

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
      printf '%s\n' '/beta|old|false' '/alpha|current|true'
      return 1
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
up -d alpha gamma' ]] || fail "update calls: $(cat "${work}/log")"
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

# Record only Compose calls. A changed image exercises the per-app pass,
# while the project-wide pass must collect orphans exactly once.
update_calls() {
  : >"${work}/log"
  helper "
    _sbox_compose_images() { echo 'alpha image'; }
    docker() {
      case \"\$*\" in
        'image inspect '*) echo '$1|image|' ;;
        *) echo '/alpha|current|$2' ;;
      esac
    }
    sbox_compose() { echo \"\$*\" >>\"\$STUB_LOG\"; }
    SBOX_UPDATE_NO_BACKUP=1 sbox_docker_update_apps ${3:-}
  " || fail "update: $(cat "${work}/out")"
  calls=$(<"${work}/log")
}
update_calls current true
[[ "${calls}" == 'up -d --remove-orphans alpha' ]] || fail "full update: ${calls}"
update_calls new true
[[ "${calls}" == $'stop alpha\nup -d alpha\nup -d --remove-orphans --no-recreate' ]] || fail "all images changed: ${calls}"
update_calls current true alpha
[[ "${calls}" == 'up -d alpha' ]] || fail "targeted update: ${calls}"
update_calls current false alpha
[[ -z "${calls}" ]] || fail "stopped app: ${calls}"
update_calls new false alpha
[[ "${calls}" == $'stop alpha\nup --no-start --no-deps alpha' ]] || fail "stopped app with a new image: ${calls}"
ok "only full updates remove orphans, targeted updates keep stopped apps stopped"

printf 'compose tests passed\n'
