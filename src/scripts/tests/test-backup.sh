#!/usr/bin/env bash
# test-backup.sh — sbox backup and sbox restore with a real 7z, everything else stubbed.
#
# The real commands stop containers and replace folders in the master user's
# home. Here the home is a scratch folder and every program that would touch
# the machine is a stub on PATH that logs its call: id (says root), runuser
# (runs the command as is; "test -r" fails with ROOT_ONLY=1), getent, chown,
# docker (containers kept as files that hold true or false = running) and
# apt-get. 7z is the real one behind a stub that can fail or signal on
# demand. The tree is a copy of src/; at the end of its lib/backup.sh the
# functions that need a real server are replaced: the update lock, the OS
# check, and the SFTPGo, qui and rTorrent refreshes (they write a marked file).
#
# 7z comes from PATH, or from Debian's 7zip package, unpacked without root into
# ~/.cache/sbox-pack (apt-get download checks its signature).
#
# No root, no network when 7z is there. Exit codes: 0 ok, 1 a test failed,
# 77 skipped (no 7z to be had).

set -Eeuo pipefail

script_path=$(readlink -f "${BASH_SOURCE[0]}")
ROOT=$(cd "$(dirname "${script_path}")/../.." && pwd)
work=$(mktemp -d)
trap 'chmod -R u+rwX "${work}"; rm -rf "${work:?}"' EXIT

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

ok() {
  printf 'ok: %s\n' "$*"
}

# --- 7z -------------------------------------------------------------------------
find_7z() {
  local cache="${XDG_CACHE_HOME:-${HOME}/.cache}/sbox-pack/7zip" deb="${work}/deb"
  if command -v 7z >/dev/null 2>&1; then
    command -v 7z
    return 0
  fi
  if [[ ! -x "${cache}/usr/lib/7zip/7z" ]]; then
    mkdir -p "${deb}"
    (cd "${deb}" && apt-get download 7zip) >/dev/null 2>&1 || return 1
    install -d -m 0700 "${cache}"
    dpkg-deb -x "${deb}"/7zip_*.deb "${cache}" || return 1
  fi
  printf '%s\n' "${cache}/usr/lib/7zip/7z"
}
if ! REAL_7Z=$(find_7z); then
  printf 'test-backup: no 7z here and no 7zip package to download; skipped (apt install 7zip)\n' >&2
  exit 77
fi

# --- the tree -------------------------------------------------------------------
tree="${work}/tree"
mkdir -p "${tree}"
cp -a "${ROOT}/." "${tree}/"
printf 'v9.8.7\n' >"${tree}/VERSION"
# shellcheck disable=SC2016 # the stub bodies run later
printf '%s\n' '#!/usr/bin/env bash' 'printf "sbox-docker-status\n" >>"${STUB_LOG}"' >"${tree}/scripts/sbox-docker-status"
chmod 0755 "${tree}/scripts/sbox-docker-status"
cat >>"${tree}/scripts/lib/backup.sh" <<'STUBS'
sbox_update_lock() { printf 'lock\n' >>"${STUB_LOG}"; }
sbox_assert_supported_os() { :; }
sbox_sftpgo_oidc_refresh() {
  printf 'sftpgo-refresh\n' >>"${STUB_LOG}"
  [[ "${FIXUP_FAIL:-0}" != 1 ]] || die "Authelia has no client secret."
  printf 'fresh\n' >"$(sbox_docker_dir)/sftpgo/oidc.env"
}
sbox_qui_oidc_refresh() {
  printf 'qui-refresh\n' >>"${STUB_LOG}"
  [[ "${FIXUP_FAIL:-0}" != 1 ]] || die "Authelia has no client secret."
  printf 'fresh\n' >"$(sbox_docker_dir)/qui/oidc.env"
}
sbox_rtorrent_passwd_refresh() {
  printf 'rtorrent-refresh\n' >>"${STUB_LOG}"
  mkdir -p "$(sbox_docker_dir)/rtorrent/passwd"
  printf 'fresh\n' >"$(sbox_docker_dir)/rtorrent/passwd/rpc.htpasswd"
}
STUBS

# --- stubs ----------------------------------------------------------------------
bin="${work}/bin"
mkdir -p "${bin}"
stub() {
  printf '#!/usr/bin/env bash\n%s\n' "$2" >"${bin}/$1"
  chmod 0755 "${bin}/$1"
}
# shellcheck disable=SC2016 # the stub bodies run later, inside the stubs
{
  stub id 'case "$*" in -u) echo "${STUB_UID:-0}" ;; "-gn "*) echo seed ;; *) exec /usr/bin/id "$@" ;; esac'
  stub runuser 'while (($#)); do [[ "$1" == -- ]] && { shift; break; }; shift; done
[[ "${ROOT_ONLY:-0}" != 1 || "$1 $2" != "test -r" ]] || exit 1
exec "$@"'
  stub getent 'case "$1 ${2:-}" in
  "passwd seed") echo "seed:x:1000:1000::${STUB_HOME}:/bin/bash" ;;
  "passwd "*) exit 2 ;;
  *) exec /usr/bin/getent "$@" ;;
esac'
  stub chown 'exit 0'
  stub apt-get 'printf "apt-get %s\n" "$*" >>"${STUB_LOG}"'
  stub 7z 'if [[ "$1" == "${Z_CMD:-}" && " $* " != *" -so "* ]]; then
  case "${Z_DO:-}" in
    fail) echo "7z: disk full" >&2; exit 2 ;;
    term) kill -TERM "${PPID}"; sleep 0.2; exit 0 ;;
  esac
fi
exec "${REAL_7Z}" "$@"'
  stub docker 'printf "docker %s\n" "$*" >>"${STUB_LOG}"
case "$1" in
  inspect)
    shift 5
    rc=0
    for c; do
      if [[ -f "${STUB_DIR}/containers/${c}" ]]; then printf "/%s|%s\n" "${c}" "$(cat "${STUB_DIR}/containers/${c}")"; else rc=1; fi
    done
    exit "${rc}" ;;
  network) [[ "${NO_GATEWAY:-0}" != 1 ]] || exit 1; echo "172.30.0.1 " ;;
  compose)
    act=$2
    shift 2
    [[ "${PWD}" == "${STUB_HOME}/docker" ]] || exit 9
    for c; do
      [[ -f "${STUB_DIR}/containers/${c}" ]] || exit 1
      case "${act}" in start) s=true ;; stop) s=false ;; *) exit 9 ;; esac
      printf "%s\n" "${s}" >"${STUB_DIR}/containers/${c}"
    done ;;
esac'
}

# --- a server ---------------------------------------------------------------------
# $1 = scenario folder, the rest = installed Docker apps (all stopped, no folder).
server() {
  local d="${work}/$1" a
  shift
  mkdir -p "${d}/markers" "${d}/state" "${d}/containers" "${d}/home/seed/docker" "${d}/out-of-home"
  : >"${d}/log"
  : >"${d}/install.log"
  for a in base nginx docker rclone "$@"; do
    touch "${d}/markers/${a}"
  done
  for a in "$@"; do
    printf 'false\n' >"${d}/containers/${a}"
  done
  printf '%s\n' SBOX_MASTER=seed SBOX_HOSTNAME=os.example.com SBOX_WEB_HOST=web.example.com >"${d}/sbox.conf"
  printf 'COMPOSE_PROFILES=here\n' >"${d}/home/seed/docker/.env"
  printf 'services: {here: {}}\n' >"${d}/home/seed/docker/docker-compose.yml"
  printf 'services: {mine: {}}\n' >"${d}/home/seed/docker/docker-compose.override.yml"
  printf '%s\n' "${d}"
}
running() {
  local d=$1 a
  shift
  for a in "$@"; do printf 'true\n' >"${d}/containers/${a}"; done
}
# put <file> [text]: a file with its folders.
put() {
  mkdir -p "$(dirname "$1")"
  printf '%s\n' "${2:-x}" >"$1"
}

# Run the tree's sbox. $1 = scenario; then VAR=value up to "--"; then the
# arguments. stdin is passed on. Exit code in rc.
run() {
  local d=$1
  shift
  local -a vars=()
  while [[ "$1" != -- ]]; do
    vars+=("$1")
    shift
  done
  shift
  rc=0
  : >"${d}/log"
  (cd "${d}" && env -i PATH="${bin}:/usr/bin:/bin" HOME="${d}/home/seed" STUB_HOME="${d}/home/seed" STUB_LOG="${d}/log" \
    STUB_DIR="${d}" REAL_7Z="${REAL_7Z}" SBOX_CONF="${d}/sbox.conf" SBOX_MARKERS="${d}/markers" SBOX_STATE="${d}/state" \
    SBOX_LOG="${d}/install.log" "${vars[@]+"${vars[@]}"}" \
    bash "${tree}/scripts/sbox" "$@") >"${d}/out" 2>&1 || rc=$?
}
expect_rc() { ((rc == $2)) || fail "$3: exit code ${rc}, expected $2"$'\n'"$(cat "$1/out")"; }
has() { grep -qF -- "$2" "$1" || fail "expected '$2' in $1"$'\n'"$(cat "$1")"; }
hasnt() { if grep -qF -- "$2" "$1"; then fail "did not expect '$2' in $1"$'\n'"$(cat "$1")"; fi; }
content() { [[ "$(cat "$1" 2>/dev/null)" == "$2" ]] || fail "$1: expected '$2', got '$(cat "$1" 2>&1)'"; }
gone() { [[ ! -e "$1" && ! -L "$1" ]] || fail "$1 should not exist"; }
state() { content "$1/containers/$2" "$3"; }
# The compose calls of the last run must be exactly these lines.
compose_calls() {
  local d=$1 want
  shift
  want=$(printf 'docker compose %s\n' "$@")
  (($#)) || want=""
  [[ "$(grep '^docker compose' "${d}/log" || true)" == "${want}" ]] || fail "compose calls: expected"$'\n'"${want}"$'\n'"got"$'\n'"$(cat "${d}/log")"
}
# Everything in the home and the containers' state: path, mode, link target, content.
snapshot() {
  (cd "$1" && find home containers out-of-home -printf '%p %M %l\n' | sort && find home containers out-of-home -type f -print0 | sort -z | xargs -0 -r sha256sum)
}
no_leftovers() {
  local left
  left=$(find "$1/home" "$1/out-of-home" -name '.backup-sbox.*' -o -name '.sbox-restore.*')
  [[ -z "${left}" ]] || fail "scratch files left: ${left}"
}
entries() { "${REAL_7Z}" l -slt -- "$1" | sed -n '1,/^----------$/d; s/^Path = //p' | sort; }
in_archive() { grep -qxF -- "$2" <<<"$1" || fail "archive: $2 is missing"$'\n'"$1"; }
not_in_archive() { if grep -qE -- "$2" <<<"$1"; then fail "archive: nothing should match $2"$'\n'"$1"; fi; }

# --- help and usage -----------------------------------------------------------------
d=$(server help sonarr)
run "${d}" STUB_UID=1000 -- backup --help
expect_rc "${d}" 0 "backup --help"
has "${d}/out" "Usage: sudo sbox backup [app...] [--output PATH] [--dry-run]"
run "${d}" STUB_UID=1000 -- restore --help
expect_rc "${d}" 0 "restore --help"
has "${d}/out" "Usage: sudo sbox restore <archive.7z> [app...] [--yes] [--dry-run]"
run "${d}" -- --help
has "${d}/out" "sbox backup [app...]"
has "${d}/out" "sbox restore <archive>"
run "${d}" STUB_UID=1000 -- backup
expect_rc "${d}" 2 "backup without root"
run "${d}" STUB_UID=1000 -- restore x.7z
expect_rc "${d}" 2 "restore without root"
run "${d}" -- restore
expect_rc "${d}" 2 "restore without an archive"
run "${d}" -- backup --output ""
expect_rc "${d}" 2 "backup with an empty --output"
run "${d}" -- backup nosuchapp
expect_rc "${d}" 2 "backup of an unknown app"
run "${d}" -- backup rclone
expect_rc "${d}" 1 "backup of a bare app"
run "${d}" -- backup docker
expect_rc "${d}" 1 "backup of docker itself"
run "${d}" -- backup prowlarr
expect_rc "${d}" 1 "backup of an app that is not installed"
has "${d}/out" "prowlarr is not installed"
run "${d}" -- backup sonarr
expect_rc "${d}" 1 "backup of an app without a folder"
run "${d}" -- backup
expect_rc "${d}" 1 "backup with no app folder at all"
has "${d}/out" "nothing to back up"
run "${d}" -- restore missing.7z
expect_rc "${d}" 1 "restore of a missing archive"
rm "${d}/markers/docker"
run "${d}" -- backup
expect_rc "${d}" 1 "backup without the docker app"
has "${d}/out" "the docker app is not installed"
ok "help, usage and refusals"

# --- backup ---------------------------------------------------------------------------
src=$(server source sonarr rtorrent sftpgo jellyfin website qbittorrent flaresolverr)
h="${src}/home/seed"
running "${src}" sonarr sftpgo website flaresolverr
put "${h}/docker/sonarr/config.xml" source-sonarr
put "${h}/docker/sonarr/logs/sonarr.txt"
put "${h}/docker/sonarr/deep/app.log"
put "${h}/docker/sonarr/Ünï cödé"
put "${h}/docker/rtorrent/data/rtorrent/.rtorrent.rc" source-rtorrent
put "${h}/docker/rtorrent/passwd/rpc.htpasswd" source-hash
put "${h}/docker/rtorrent/downloads/big.iso"
ln -s /data/rtorrent/session "${h}/docker/rtorrent/data/session"
ln -s ../../../../../nowhere "${h}/docker/rtorrent/data/outside"
ln -s .rtorrent.rc "${h}/docker/rtorrent/data/rtorrent/good"
put "${h}/docker/sftpgo/sftpgo.db" source-sftpgo
put "${h}/docker/sftpgo/oidc.env" source-secret
put "${h}/docker/sftpgo/ca-bundle.pem" source-ca
put "${h}/docker/jellyfin/data/jellyfin.db"
put "${h}/docker/jellyfin/cache/c"
put "${h}/docker/jellyfin/transcodes/t"
put "${h}/docker/website/nginx/site-confs/default.conf" source-conf
put "${h}/website/index.html" source-site
put "${h}/docker/qbittorrent/qBittorrent/qBittorrent.conf" $'[WebUI]\nAuthSubnetWhitelist=10.9.9.1/32\nAuthSubnetWhitelistEnabled=true'
put "${h}/.config/rclone/rclone.conf" source-rclone
put "${h}/torrents/film.mkv"
chmod 0600 "${h}/docker/sonarr/config.xml"
chmod 0750 "${h}/docker/sonarr"

before=$(snapshot "${src}")
run "${src}" -- backup --dry-run
expect_rc "${src}" 0 "backup --dry-run"
has "${src}/out" "Would back up: jellyfin qbittorrent rtorrent sftpgo sonarr website."
has "${src}/out" "Would stop while saving and start again: sftpgo sonarr website."
has "${src}/out" "would stay stopped: jellyfin qbittorrent rtorrent."
has "${src}/out" "${h}/website"
has "${src}/out" "Would write ${h}/backup/backup-sbox.7z."
hasnt "${src}/log" lock
compose_calls "${src}"
[[ "$(snapshot "${src}")" == "${before}" ]] || fail "backup --dry-run changed something"
ok "backup --dry-run changes nothing"

run "${src}" -- backup
expect_rc "${src}" 0 "backup"
has "${src}/log" lock
compose_calls "${src}" "stop sftpgo sonarr website" "start sftpgo sonarr website"
state "${src}" flaresolverr true
state "${src}" sonarr true
state "${src}" rtorrent false
has "${src}/log" sbox-docker-status
hasnt "${src}/log" "inspect --type container -f {{.Name}}|{{.State.Running}} flaresolverr"
has "${src}/out" "left stopped, as before: jellyfin qbittorrent rtorrent"
archive="${h}/backup/backup-sbox.7z"
[[ "$(stat -c %a "${archive}")" == 600 ]] || fail "the archive is not 0600"
[[ "$(stat -c %a "${h}/backup")" == 700 ]] || fail "the backup folder is not 0700"
no_leftovers "${src}"
list=$(entries "${archive}")
for p in sbox-backup.txt docker/sonarr/config.xml "docker/sonarr/Ünï cödé" docker/rtorrent/data/session docker/rtorrent/data/outside \
  docker/rtorrent/data/rtorrent/good docker/rtorrent/downloads docker/sftpgo/sftpgo.db docker/jellyfin/data/jellyfin.db \
  docker/website/nginx/site-confs/default.conf website/index.html; do
  in_archive "${list}" "${p}"
done
not_in_archive "${list}" '^docker/(docker-compose|\.env)'
not_in_archive "${list}" '^docker/sftpgo/(oidc\.env|ca-bundle\.pem)'
not_in_archive "${list}" '^docker/rtorrent/(passwd|downloads/)'
not_in_archive "${list}" '^docker/jellyfin/(cache|transcodes)'
not_in_archive "${list}" '(^|/)logs(/|$)|\.log$|rclone|torrents/|film'
manifest=$("${REAL_7Z}" x -so -- "${archive}" sbox-backup.txt)
[[ "$(sed '/^created=/d' <<<"${manifest}")" == "format=1
hostname=web.example.com
master=seed
sbox_version=v9.8.7
apps=jellyfin qbittorrent rtorrent sftpgo sonarr website
website_root=yes" ]] || fail "manifest: ${manifest}"
grep -Eq '^created=[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z$' <<<"${manifest}" || fail "manifest date: ${manifest}"
ok "backup: contents, exclusions, manifest, modes, only running containers stopped and started"

run "${src}" -- backup sonarr sonarr jellyfin --output "${h}/copies/new/subset.7z"
expect_rc "${src}" 0 "backup of two apps"
compose_calls "${src}" "stop sonarr" "start sonarr"
list=$(entries "${h}/copies/new/subset.7z")
in_archive "${list}" docker/jellyfin/data/jellyfin.db
not_in_archive "${list}" 'website|rtorrent|sftpgo'
[[ "$(stat -c %a "${h}/copies/new/subset.7z")" == 600 ]] || fail "--output in the home: not 0600"
run "${src}" -- backup jellyfin -o out-of-home/sub/rel.7z
expect_rc "${src}" 0 "backup to a relative path outside the home"
compose_calls "${src}"
[[ "$(stat -c %a "${src}/out-of-home/sub/rel.7z")" == 600 ]] || fail "--output outside the home: not 0600"
in_archive "$(entries "${src}/out-of-home/sub/rel.7z")" docker/jellyfin/data/jellyfin.db
no_leftovers "${src}"
run "${src}" -- backup jellyfin --output "${src}/out-of-home"
expect_rc "${src}" 1 "--output is a directory"
ln -s /etc/hostname "${src}/link.7z"
run "${src}" -- backup jellyfin --output="${src}/link.7z"
expect_rc "${src}" 1 "--output is a symlink"
hasnt "${src}/log" lock
ok "backup: app selection and --output"

sum=$(sha256sum <"${archive}")
for how in fail term; do
  run "${src}" Z_CMD=a Z_DO="${how}" -- backup
  ((rc != 0)) || fail "backup with 7z ${how}: exit code 0"
  compose_calls "${src}" "stop sftpgo sonarr website" "start sftpgo sonarr website"
  state "${src}" sonarr true
  state "${src}" rtorrent false
  has "${src}/log" sbox-docker-status
  no_leftovers "${src}"
  [[ "$(sha256sum <"${archive}")" == "${sum}" ]] || fail "7z ${how} damaged the older backup"
done
has "${src}/out" "exit code 143"
run "${src}" Z_CMD=a Z_DO=fail -- backup -o "${src}/out-of-home/failed.7z"
gone "${src}/out-of-home/failed.7z"
no_leftovers "${src}"
ok "backup: a failing or interrupted 7z starts the containers again and keeps the older archive"

ln -s /etc "${h}/docker/prowlarr"
touch "${src}/markers/prowlarr"
run "${src}" -- backup prowlarr
expect_rc "${src}" 1 "backup of a symlinked app folder"
run "${src}" -- backup --dry-run
has "${src}/out" "prowlarr is a symlink: prowlarr is not in this backup."
has "${src}/out" "Would back up: jellyfin qbittorrent rtorrent sftpgo sonarr website."
ok "backup: a symlinked app folder is refused"

# --- restore to a new server ------------------------------------------------------------
# Installed: some apps of the archive (sonarr empty, website and rtorrent
# without a folder), and qui, which is not in it. Not installed: jellyfin.
d=$(server fresh sonarr rtorrent sftpgo website qbittorrent qui)
h="${d}/home/seed"
running "${d}" sonarr sftpgo qui
mkdir -p "${h}/docker/sonarr" "${h}/docker/sftpgo"
put "${h}/docker/qui/config.toml" mine
cp "${archive}" "${d}/a.7z"
before=$(snapshot "${d}")
run "${d}" -- restore a.7z --dry-run
expect_rc "${d}" 0 "restore --dry-run"
has "${d}/out" "Would restore: qbittorrent rtorrent sftpgo sonarr website."
has "${d}/out" "Would skip (not installed): jellyfin."
has "${d}/out" "(of the apps restored): sftpgo sonarr."
has "${d}/out" "Would refresh after restoring qbittorrent"
hasnt "${d}/log" lock
[[ "$(snapshot "${d}")" == "${before}" ]] || fail "restore --dry-run changed something"
ok "restore --dry-run changes nothing"

run "${d}" -- restore a.7z </dev/null
expect_rc "${d}" 0 "restore into empty folders"
hasnt "${d}/out" "[y/N]"
hasnt "${d}/out" "warning"
has "${d}/log" lock
has "${d}/out" "Backup of web.example.com, made 2"
has "${d}/out" "Skipping jellyfin: not installed on this server (install it first with: sudo sbox install jellyfin)."
compose_calls "${d}" "stop sftpgo sonarr" "start sftpgo sonarr"
state "${d}" sonarr true
state "${d}" rtorrent false
state "${d}" qui true
content "${h}/docker/qui/config.toml" mine
gone "${h}/docker/jellyfin"
gone "${h}/sbox-backup.txt"
gone "${h}/.config"
content "${h}/docker/sonarr/config.xml" source-sonarr
[[ -f "${h}/docker/sonarr/Ünï cödé" ]] || fail "a non-ASCII name was lost"
[[ "$(stat -c %a "${h}/docker/sonarr")" == 750 ]] || fail "docker/sonarr is not 0750"
[[ "$(stat -c %a "${h}/docker/sonarr/config.xml")" == 600 ]] || fail "a file mode was not kept"
content "${h}/docker/website/nginx/site-confs/default.conf" source-conf
content "${h}/website/index.html" source-site
[[ "$(readlink "${h}/docker/rtorrent/data/session")" == /data/rtorrent/session ]] || fail "absolute link: $(readlink "${h}/docker/rtorrent/data/session")"
[[ "$(readlink "${h}/docker/rtorrent/data/outside")" == ../../../../../nowhere ]] || fail "relative link lost"
[[ "$(readlink "${h}/docker/rtorrent/data/rtorrent/good")" == .rtorrent.rc ]] || fail "inner link lost"
[[ -d "${h}/docker/rtorrent/downloads" ]] || fail "rtorrent/downloads is missing"
content "${h}/docker/.env" "COMPOSE_PROFILES=here"
content "${h}/docker/docker-compose.yml" "services: {here: {}}"
content "${h}/docker/docker-compose.override.yml" "services: {mine: {}}"
content "${h}/docker/sftpgo/oidc.env" fresh
content "${h}/docker/rtorrent/passwd/rpc.htpasswd" fresh
has "${d}/log" sftpgo-refresh
has "${d}/log" rtorrent-refresh
has "${h}/docker/qbittorrent/qBittorrent/qBittorrent.conf" "172.30.0.1/32"
hasnt "${h}/docker/qbittorrent/qBittorrent/qBittorrent.conf" "10.9.9.1"
no_leftovers "${d}"
ok "restore: empty folders without a question, links, modes, server files, refreshes, other apps untouched"

# --- restore over existing settings ---------------------------------------------------------
d=$(server over sonarr rtorrent sftpgo website qbittorrent qui jellyfin)
h="${d}/home/seed"
running "${d}" sonarr sftpgo qbittorrent qui website
fill() {
  put "${h}/docker/sonarr/config.xml" mine
  put "${h}/docker/sonarr/stale" stale
  put "${h}/docker/sonarr/.hidden" stale
  put "${h}/docker/sftpgo/sftpgo.db" mine
  put "${h}/docker/sftpgo/oidc.env" my-secret
  put "${h}/docker/sftpgo/ca-bundle.pem" my-ca
  put "${h}/docker/rtorrent/passwd/webdav.htpasswd" my-hash
  put "${h}/docker/rtorrent/downloads/mine.iso" mine
  put "${h}/website/mine.html" mine
}
fill
cp "${archive}" "${d}/a.7z"
before=$(snapshot "${d}")
run "${d}" -- restore a.7z sonarr sftpgo website <<<$'n\n\nno'
expect_rc "${d}" 0 "restore, every question answered no"
has "${d}/out" "Overwrite ~/docker/sonarr (3 items) with backup? [y/N]: "
has "${d}/out" "Overwrite ~/website (1 items) with backup? [y/N]: "
has "${d}/out" "Nothing to restore."
compose_calls "${d}"
[[ "$(snapshot "${d}")" == "${before}" ]] || fail "restore changed something after no"
run "${d}" SBOX_NONINTERACTIVE=1 -- restore a.7z sonarr
expect_rc "${d}" 0 "unattended restore without --yes"
has "${d}/out" "warning: Skipping sonarr: ~/docker/sonarr (3 items) is not empty (pass --yes to overwrite)."
[[ "$(snapshot "${d}")" == "${before}" ]] || fail "an unattended restore changed something without --yes"
run "${d}" -- restore a.7z --dry-run
has "${d}/out" "Would restore: jellyfin qbittorrent."
has "${d}/out" "Would ask first: rtorrent sftpgo sonarr website."
[[ "$(snapshot "${d}")" == "${before}" ]] || fail "restore --dry-run changed something"
run "${d}" -- restore a.7z prowlarr
expect_rc "${d}" 1 "restore of an app that is not in the archive"
has "${d}/out" "prowlarr is not in"
ok "restore: no, unattended and --dry-run leave a filled folder alone"

run "${d}" -- restore a.7z sonarr sftpgo <<<$'y\nn'
expect_rc "${d}" 0 "restore, yes and no"
# sftpgo comes second on the command line.
compose_calls "${d}" "stop sonarr" "start sonarr"
content "${h}/docker/sonarr/config.xml" source-sonarr
gone "${h}/docker/sonarr/stale"
gone "${h}/docker/sonarr/.hidden"
content "${h}/docker/sftpgo/sftpgo.db" mine
has "${d}/out" "left as they were: sftpgo"
content "${h}/docker/sftpgo/oidc.env" my-secret
hasnt "${d}/log" sftpgo-refresh
gone "${h}/docker/jellyfin"
no_leftovers "${d}"
ok "restore: yes replaces the whole folder, no leaves that app running"

fill
run "${d}" SBOX_NONINTERACTIVE=1 -- restore --yes a.7z sonarr rtorrent sftpgo website
expect_rc "${d}" 0 "restore --yes"
hasnt "${d}/out" "[y/N]"
compose_calls "${d}" "stop sonarr sftpgo website" "start sonarr sftpgo website"
gone "${h}/docker/sonarr/stale"
gone "${h}/website/mine.html"
content "${h}/website/index.html" source-site
content "${h}/docker/sftpgo/sftpgo.db" source-sftpgo
content "${h}/docker/sftpgo/ca-bundle.pem" my-ca
content "${h}/docker/rtorrent/passwd/webdav.htpasswd" my-hash
content "${h}/docker/rtorrent/downloads/mine.iso" mine
content "${h}/docker/rtorrent/data/rtorrent/.rtorrent.rc" source-rtorrent
no_leftovers "${d}"
ok "restore --yes overwrites, this server's own files stay"

# --- restore: things that go wrong ------------------------------------------------------------
fill
before=$(snapshot "${d}")
for how in fail term; do
  run "${d}" Z_CMD=x Z_DO="${how}" -- restore a.7z sonarr --yes
  ((rc != 0)) || fail "restore with 7z ${how}: exit code 0"
  compose_calls "${d}" "stop sonarr" "start sonarr"
  [[ "$(snapshot "${d}")" == "${before}" ]] || fail "restore with 7z ${how} changed something"
done
# shellcheck disable=SC2016 # the stub body runs later
stub mv 'if [[ "$*" == *"/extract/docker/sonarr "* ]]; then echo "mv: no" >&2; exit 1; fi; exec /usr/bin/mv "$@"'
run "${d}" -- restore a.7z sonarr --yes
rm "${bin}/mv"
expect_rc "${d}" 1 "restore with a failing mv"
[[ "$(snapshot "${d}")" == "${before}" ]] || fail "a failed swap did not put the old folder back"
# Killed between the two moves: the trap puts the old folder back.
# shellcheck disable=SC2016 # the stub body runs later
stub mv 'if [[ "$*" == *"/extract/docker/sonarr "* ]]; then kill -KILL "${PPID}"; exit 1; fi; exec /usr/bin/mv "$@"'
run "${d}" -- restore a.7z sonarr --yes
rm "${bin}/mv"
expect_rc "${d}" 1 "restore killed in the middle of a swap"
[[ "$(snapshot "${d}")" == "${before}" ]] || fail "a killed swap did not put the old folder back"
ok "restore: a failure puts the old folder back and starts the containers"

run "${d}" FIXUP_FAIL=1 -- restore a.7z sftpgo sonarr --yes
expect_rc "${d}" 1 "restore with a failing refresh"
has "${d}/out" "still to do, once sftpgo is running: sudo sbox logins sftpgo"
content "${h}/docker/sonarr/config.xml" source-sonarr
content "${h}/docker/sftpgo/oidc.env" my-secret
compose_calls "${d}" "stop sftpgo sonarr" "start sftpgo sonarr"
run "${d}" NO_GATEWAY=1 -- restore a.7z qbittorrent --yes
expect_rc "${d}" 1 "restore of qbittorrent without the Docker network"
has "${d}/out" "sudo sbox logins qbittorrent"
state "${d}" qbittorrent true
ok "restore: a failed refresh is named and does not stop the rest"

run "${d}" ROOT_ONLY=1 -- restore a.7z sonarr --yes
expect_rc "${d}" 0 "restore of an archive only root can read"
content "${h}/docker/sonarr/config.xml" source-sonarr
no_leftovers "${d}"
sed -i 's/^SBOX_MASTER=.*/SBOX_MASTER=other/' "${d}/sbox.conf"
sed 's/passwd seed/passwd other/' "${bin}/getent" >"${bin}/getent.new"
cp "${bin}/getent" "${work}/getent.seed"
cat "${bin}/getent.new" >"${bin}/getent"
run "${d}" -- restore a.7z sonarr --yes
cat "${work}/getent.seed" >"${bin}/getent"
expect_rc "${d}" 0 "restore for another master user"
has "${d}/out" "warning: This backup is from master user seed; here it is other."
sed -i 's/^SBOX_MASTER=.*/SBOX_MASTER=seed/' "${d}/sbox.conf"
ok "restore: a root-only archive, and a warning for another master user"

mkdir -p "${d}/elsewhere"
/usr/bin/mv "${h}/docker/sonarr" "${d}/elsewhere/sonarr"
ln -s "${d}/elsewhere/sonarr" "${h}/docker/sonarr"
run "${d}" -- restore a.7z --yes
expect_rc "${d}" 1 "restore over a symlink"
has "${d}/out" "it is a symlink"
compose_calls "${d}"
content "${d}/elsewhere/sonarr/config.xml" source-sonarr
rm "${h}/docker/sonarr"
cp "${archive}" "${h}/docker/sftpgo/a.7z"
run "${d}" -- restore "${h}/docker/sftpgo/a.7z" --yes
expect_rc "${d}" 1 "restore of an archive inside the folder it replaces"
[[ -f "${h}/docker/sftpgo/a.7z" ]] || fail "the archive was deleted"
ok "restore: refuses a symlinked folder and an archive inside a target"

# --- restore: archives not made by sbox backup ---------------------------------------------------
# 7z rn renames an entry to any name, which makes the bad paths.
bad="${work}/bad"
mkdir -p "${bad}/docker/sonarr" "${bad}/docker/link"
put "${bad}/docker/sonarr/f" evil
before=$(snapshot "${d}")
refused() { # <label> <archive>
  run "${d}" -- restore "$2" --yes
  expect_rc "${d}" 1 "$1"
  has "${d}/out" "Nothing was changed."
  compose_calls "${d}"
  [[ "$(snapshot "${d}")" == "${before}" ]] || fail "$1: something changed"
  gone "${d}/home/evil"
}
n=0
for name in ../evil docker/sonarr/../../../evil /tmp/evil 'docker/sonarr/x\..\..\evil' 'C:evil' .bashrc docker/evil.txt docker/Bad/f \
  docker/sonarr docker/.env/f docker//f sbox-backup.txt/f; do
  n=$((n + 1))
  (cd "${bad}" && "${REAL_7Z}" a -bso0 -bsp0 "${work}/bad-${n}.7z" docker/sonarr/f && "${REAL_7Z}" rn -bso0 -bsp0 "${work}/bad-${n}.7z" docker/sonarr/f "${name}")
  refused "archive with ${name}" "${work}/bad-${n}.7z"
  has "${d}/out" "refusing the archive"
done
# A link and an entry below it: 7z would write through the link.
ln -s "${d}/home" "${bad}/docker/sonarr/l"
(cd "${bad}" && "${REAL_7Z}" a -snl -bso0 -bsp0 "${work}/bad-link.7z" docker/sonarr/l docker/sonarr/f &&
  "${REAL_7Z}" rn -bso0 -bsp0 "${work}/bad-link.7z" docker/sonarr/f docker/sonarr/l/evil)
refused "archive with an entry below a link" "${work}/bad-link.7z"
has "${d}/out" "path below a symbolic link"
ln -s "${d}/home" "${bad}/docker/prowlarr"
(cd "${bad}" && "${REAL_7Z}" a -snl -bso0 -bsp0 "${work}/bad-top.7z" docker/prowlarr)
refused "archive with a link as the app folder" "${work}/bad-top.7z"
put "${work}/text.7z" "not an archive"
refused "a file that is no archive" "${work}/text.7z"
(cd "${bad}" && "${REAL_7Z}" a -psecret -mhe=on -bso0 -bsp0 "${work}/enc.7z" docker/sonarr/f)
refused "an encrypted archive" "${work}/enc.7z"
ok "restore: archives with paths outside the app folders are refused"

# Files of another server, added by hand: not refused, not restored.
mkdir -p "${bad}/ok/docker/sonarr" "${bad}/ok/docker/sftpgo" "${bad}/ok/docker/rtorrent/passwd" "${bad}/ok/docker/newapp"
for f in .env docker-compose.yml docker-compose.override.yml sonarr/config.xml sftpgo/oidc.env sftpgo/ca-bundle.pem sftpgo/sftpgo.db \
  rtorrent/passwd/rpc.htpasswd rtorrent/x newapp/x; do
  put "${bad}/ok/docker/${f}" foreign
done
(cd "${bad}/ok" && "${REAL_7Z}" a -bso0 -bsp0 "${work}/foreign.7z" docker)
run "${d}" -- restore "${work}/foreign.7z" --yes
expect_rc "${d}" 0 "restore of an archive with another server's files"
has "${d}/out" "Skipping newapp: not a Docker app of this sbox-pack."
content "${h}/docker/.env" "COMPOSE_PROFILES=here"
content "${h}/docker/docker-compose.yml" "services: {here: {}}"
content "${h}/docker/docker-compose.override.yml" "services: {mine: {}}"
content "${h}/docker/sonarr/config.xml" foreign
content "${h}/docker/sftpgo/sftpgo.db" foreign
content "${h}/docker/sftpgo/oidc.env" fresh
content "${h}/docker/sftpgo/ca-bundle.pem" my-ca
content "${h}/docker/rtorrent/passwd/rpc.htpasswd" fresh
gone "${h}/docker/newapp"
no_leftovers "${d}"
ok "restore: another server's Compose, .env and login files are never taken over"

# --- qui: its sign-in settings belong to one server, as SFTPGo's do --------------------------
src=$(server quisrc qui)
h="${src}/home/seed"
put "${h}/docker/qui/qui.db" source-qui
put "${h}/docker/qui/config.toml" source-config
put "${h}/docker/qui/oidc.env" source-secret
put "${h}/docker/qui/ca-bundle.pem" source-ca
run "${src}" -- backup
expect_rc "${src}" 0 "backup of qui"
list=$(entries "${h}/backup/backup-sbox.7z")
in_archive "${list}" docker/qui/qui.db
in_archive "${list}" docker/qui/config.toml
not_in_archive "${list}" '^docker/qui/(oidc\.env|ca-bundle\.pem)'
d=$(server quidst qui)
cp "${h}/backup/backup-sbox.7z" "${d}/a.7z"
h="${d}/home/seed"
running "${d}" qui
put "${h}/docker/qui/qui.db" mine
put "${h}/docker/qui/oidc.env" my-secret
put "${h}/docker/qui/ca-bundle.pem" my-ca
run "${d}" FIXUP_FAIL=1 -- restore a.7z --yes
expect_rc "${d}" 1 "restore of qui with a failing refresh"
has "${d}/out" "still to do, once qui is running: sudo sbox logins qui"
content "${h}/docker/qui/oidc.env" my-secret
run "${d}" -- restore a.7z --yes
expect_rc "${d}" 0 "restore of qui"
compose_calls "${d}" "stop qui" "start qui"
content "${h}/docker/qui/qui.db" source-qui
content "${h}/docker/qui/oidc.env" fresh
content "${h}/docker/qui/ca-bundle.pem" my-ca
has "${d}/log" qui-refresh
no_leftovers "${d}"
ok "qui: sign-in settings neither saved nor taken over, refreshed for this server after a restore"

printf 'test-backup: ok\n'
