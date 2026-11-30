#!/usr/bin/env bash
# test-applogin.sh — the apps' own logins end to end, with the real images:
#   a privileged debian:13 container runs a real Docker daemon; install.sh
#   --local installs nginx and docker, then `sbox install` installs
#   qBittorrent, FileBrowser, Syncthing, Sonarr, Prowlarr and qui. Each must
#   take the master user and password and refuse a wrong one; FileBrowser's
#   random admin is gone; `sbox logins` re-applies and refuses a wrong
#   master password. Jellyfin (a 1 GB image) is left out; its wizard helper
#   is the same code path as the others (applogin.py).
# Run by check.sh with SBOX_CHECK_FULL=1. Needs Docker with --privileged and
# network (downloads the images). Exit codes: 0 ok, 1 failed, 77 skipped.

set -Eeuo pipefail

script_path=$(readlink -f "${BASH_SOURCE[0]}")
ROOT=$(cd "$(dirname "${script_path}")/../.." && pwd)
IMAGE="${SBOX_TEST_IMAGE:-debian:13}"

if ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then
  printf 'skipped: Docker is not usable\n'
  exit 77
fi

src=$(mktemp -d)
trap 'rm -rf "${src}"' EXIT
# Only what git would publish: never the private brief or private/.
(
  cd "${ROOT}"
  git ls-files -z --cached --others --exclude-standard |
    while IFS= read -r -d '' f; do
      [[ -f "${f}" ]] && printf '%s\0' "${f}"
    done |
    tar --null -T - -cf -
) | tar -xf - -C "${src}"

printf 'app login test in %s with a Docker daemon inside (downloads images)\n' "${IMAGE}"
# /var/lib/docker and /var/lib/containerd on volumes: overlayfs cannot sit
# on the container's own overlay.
# The steps go in as a file, not on stdin: a command inside would read the
# rest of the script from stdin and end the test early.
cat >"${src}/.test-inner.sh" <<'INNER'
set -u
fail() { printf 'FAIL: %s\n' "$*"; exit 1; }
ok() { printf 'ok: %s\n' "$*"; }
export DEBIAN_FRONTEND=noninteractive
pw=$(head -c 24 /dev/urandom | base64 | tr -d '/+=' | head -c 20)
umask 077; printf '%s\n' "${pw}" >/root/pw; printf 'not-the-password\n' >/root/badpw; umask 022
printf '%s\n' 'SBOX_MASTER=seed' 'SBOX_APPS=nginx,docker' 'SBOX_SSH_PORT=2222' 'SBOX_TZ=Etc/UTC' >/root/answers
bash /src/install.sh --local --answers /root/answers --password-stdin </root/pw >/tmp/install.out 2>&1 || { tail -n 30 /tmp/install.out; fail "install nginx, docker"; }
# No systemd here: start the daemon the docker app installed.
(containerd >/tmp/containerd.log 2>&1 &)
(dockerd >/tmp/dockerd.log 2>&1 &)
for i in $(seq 60); do docker info >/dev/null 2>&1 && break; sleep 1; done
docker info >/dev/null 2>&1 || { tail -n 20 /tmp/dockerd.log; fail "dockerd did not start"; }
ok "nginx and docker installed, Docker daemon running"

export SBOX_NONINTERACTIVE=1 SBOX_MASTER_PASSWORD_FILE=/root/pw
sbox install qbittorrent filebrowser syncthing sonarr prowlarr qui >/tmp/apps.out 2>&1 || { tail -n 40 /tmp/apps.out; fail "sbox install of the login apps"; }
if grep -qF -f /root/pw /tmp/apps.out /var/log/sbox-pack/install.log /home/seed/install_log.txt; then fail "the password was printed or logged"; fi
ok "six apps installed"

code() { curl -s -o /dev/null -w '%{http_code}' "$@"; }
check_logins() {
  local p=$1 want=$2 got
  # qBittorrent: 204 + cookie when right; "Fails." / 401 when wrong
  got=$(code --data-urlencode username=seed --data-urlencode "password=${p}" -H 'Referer: http://127.0.0.1:10767' http://127.0.0.1:10767/api/v2/auth/login)
  [ "${got}" = "$([ "${want}" = ok ] && echo 204 || echo 401)" ] || fail "qbittorrent with the ${want} password: ${got}"
  got=$(code -X POST -H 'Content-Type: application/json' -d "{\"username\":\"seed\",\"password\":\"${p}\"}" http://127.0.0.1:19754/filebrowser/api/login)
  [ "${got}" = "$([ "${want}" = ok ] && echo 200 || echo 403)" ] || fail "filebrowser with the ${want} password: ${got}"
  got=$(code -X POST -H 'Content-Type: application/json' -d "{\"username\":\"seed\",\"password\":\"${p}\",\"stayLoggedIn\":false}" http://127.0.0.1:8384/rest/noauth/auth/password)
  [ "${got}" = "$([ "${want}" = ok ] && echo 204 || echo 403)" ] || fail "syncthing with the ${want} password: ${got}"
  for a in sonarr:8989 prowlarr:9696; do
    got=$(curl -s -o /dev/null -w '%{redirect_url}' --data-urlencode username=seed --data-urlencode "password=${p}" "http://127.0.0.1:${a#*:}/${a%%:*}/login")
    case "${want}:${got}" in
      ok:*loginFailed*|bad:*) [ "${want}" = bad ] && [[ "${got}" == *loginFailed* ]] || fail "${a%%:*} with the ${want} password: ${got}" ;;
    esac
  done
  got=$(code -X POST -H 'Content-Type: application/json' -d "{\"username\":\"seed\",\"password\":\"${p}\"}" http://127.0.0.1:10334/qui/api/auth/login)
  [ "${got}" = "$([ "${want}" = ok ] && echo 200 || echo 401)" ] || fail "qui with the ${want} password: ${got}"
}
for i in $(seq 60); do [ "$(code http://127.0.0.1:10767/)" = 200 ] && [ "$(code http://127.0.0.1:19754/filebrowser/)" = 200 ] && break; sleep 2; done
check_logins "${pw}" ok
check_logins "wrong-${pw}" bad
[ "$(code -X POST -H 'Content-Type: application/json' -d '{"username":"admin","password":"x"}' http://127.0.0.1:19754/filebrowser/api/login)" = 403 ] || fail "filebrowser admin"
docker run --rm -v /home/seed/docker/filebrowser/database:/database --entrypoint filebrowser filebrowser/filebrowser:v2 users ls -d /database/filebrowser.db 2>/dev/null | grep -qw admin && fail "FileBrowser's random admin is still there"
for f in .sbox-users.json .sbox-users-in.json users.backup.json; do [ ! -e "/home/seed/docker/filebrowser/database/$f" ] || fail "FileBrowser's $f was left behind"; done
grep -q 'Sonarr login: seed with the master password' /home/seed/install_log.txt || fail "no login note"
grep -A3 '^\[WebUI\]' /home/seed/docker/qbittorrent/qBittorrent/qBittorrent.conf | grep -qx 'Username=seed' || fail "qBittorrent.conf has no [WebUI] Username=seed"
grep -qx 'Session\\DefaultSavePath=/home/seed/torrents/qbittorrent' /home/seed/docker/qbittorrent/qBittorrent/qBittorrent.conf || fail "qBittorrent's save path: $(grep -i savepath /home/seed/docker/qbittorrent/qBittorrent/qBittorrent.conf)"
sid=$(curl -s -i --data-urlencode username=seed --data-urlencode "password=${pw}" -H 'Referer: http://127.0.0.1:10767' http://127.0.0.1:10767/api/v2/auth/login | sed -n 's/^set-cookie: \([^;]*\).*/\1/Ip' | head -n 1)
curl -s -b "${sid}" http://127.0.0.1:10767/api/v2/app/defaultSavePath | grep -qx '/home/seed/torrents/qbittorrent' || fail "qBittorrent reports another default save path: $(curl -s -b "${sid}" http://127.0.0.1:10767/api/v2/app/defaultSavePath)"
ok "qBittorrent, FileBrowser (admin gone), Syncthing, Sonarr, Prowlarr, qui: master login works, a wrong password is refused"

SBOX_MASTER_PASSWORD_FILE=/root/badpw sbox logins >/tmp/bad.out 2>&1 && fail "sbox logins took a wrong master password"
grep -q 'that is not the master password' /tmp/bad.out || { cat /tmp/bad.out; fail "no wrong-password message"; }
sbox logins >/tmp/logins.out 2>&1 || { tail -n 30 /tmp/logins.out; fail "sbox logins"; }
grep -q 'Done: filebrowser prowlarr qbittorrent qui sonarr syncthing use the master user (seed)' /tmp/logins.out || { tail -n 5 /tmp/logins.out; fail "sbox logins summary"; }
for i in $(seq 60); do [ "$(code http://127.0.0.1:10767/)" = 200 ] && [ "$(code http://127.0.0.1:8384/)" = 200 ] && break; sleep 2; done
check_logins "${pw}" ok
ok "sbox logins: refuses a wrong master password, re-applies on all six, logins still work"
printf 'all steps done\n'
INNER
out=$(docker run --rm --privileged -v /var/lib/docker -v /var/lib/containerd -v "${src}:/src:ro" "${IMAGE}" bash /src/.test-inner.sh </dev/null 2>&1) || status=$?
grep -E '^(ok|FAIL):' <<<"${out}" || true
if [[ "${status:-0}" -ne 0 || "$(tail -n 1 <<<"${out}")" != "all steps done" ]]; then
  tail -n 40 <<<"${out}"
  printf 'FAIL: app login test (status %s)\n' "${status:-0}"
  exit 1
fi
printf 'app login tests passed\n'
