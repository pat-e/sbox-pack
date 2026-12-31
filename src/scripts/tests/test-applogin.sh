#!/usr/bin/env bash
# test-applogin.sh — the apps' own logins end to end, with the real images:
#   a privileged debian:13 container runs a real Docker daemon; install.sh
#   --local installs nginx and docker, then `sbox install` installs
#   qBittorrent, SFTPGo, Syncthing, Sonarr, Prowlarr and qui. Single
#   sign-on: Sonarr/Prowlarr External (API still needs the key), Syncthing
#   without a GUI login, qBittorrent open only for the gateway nginx uses;
#   SFTPGo signs in through Authelia (OpenID Connect: the whole redirect
#   flow through nginx, the container reaching nginx by host-gateway; its
#   own password form is closed; its WebClient hides 2FA, Change password and
#   the key/API key controls, migration 0036 applies that to an old record
#   with TOTP on and keeps the shares); qui signs in the same way (its API
#   keys work without it; migration 0049 converts a qui with a local account
#   and keeps its instances and keys); qBittorrent (for other containers)
#   takes the master login and refuses a wrong one. `sbox logins` re-applies and
#   refuses a wrong master password; migration 0005 converts an old setup.
#   Sonarr gets ~/tv as its root folder (install, migration 0012). Jellyfin (a 1 GB image) is left out; its wizard helper
#   is the same code path as the others (applogin.py).
# Run by check.sh with SBOX_CHECK_FULL=1. Needs Docker with --privileged and
# network (downloads the images). Exit codes: 0 ok, 1 failed, 77 skipped.

set -Eeuo pipefail

script_path=$(readlink -f "${BASH_SOURCE[0]}")
# The repository's top (this file is src/scripts/tests/test-applogin.sh). The test
# mounts the public files as /src, src/ included; install.sh --local copies
# src/<path> to /opt/sbox-pack/<path>, as a release has it.
ROOT=$(cd "$(dirname "${script_path}")/../../.." && pwd)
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
# Settings sized to the server must not depend on the machine running this.
export SBOX_STORAGE_TYPE=hdd SBOX_LINK_SPEED_MBPS=1000
bash /src/install.sh --local --answers /root/answers --password-stdin </root/pw >/tmp/install.out 2>&1 || { tail -n 30 /tmp/install.out; fail "install nginx, docker"; }
# No systemd here: start the daemon the docker app installed.
(containerd >/tmp/containerd.log 2>&1 &)
(dockerd >/tmp/dockerd.log 2>&1 &)
for i in $(seq 60); do docker info >/dev/null 2>&1 && break; sleep 1; done
docker info >/dev/null 2>&1 || { tail -n 20 /tmp/dockerd.log; fail "dockerd did not start"; }
ok "nginx and docker installed, Docker daemon running"

# SFTPGo fetches Authelia's OpenID Connect discovery document through nginx
# when it starts, so both run (no systemd here) before the apps are installed.
(runuser -u authelia -- authelia --config /etc/authelia/configuration.yml >/tmp/authelia.log 2>&1 &)
for i in $(seq 50); do curl -s -o /dev/null http://127.0.0.1:9091/authelia/api/health && break; sleep 0.3; done
curl -fsS http://127.0.0.1:9091/authelia/api/health >/dev/null || { cat /tmp/authelia.log; fail "authelia did not start"; }
nginx -t 2>/tmp/nginx-t || { cat /tmp/nginx-t; fail "nginx -t before the apps"; }
nginx
export SBOX_NONINTERACTIVE=1 SBOX_MASTER_PASSWORD_FILE=/root/pw
sbox install qbittorrent sftpgo syncthing sonarr prowlarr qui >/tmp/apps.out 2>&1 || { tail -n 40 /tmp/apps.out; fail "sbox install of the login apps"; }
if grep -qF -f /root/pw /tmp/apps.out /var/log/sbox-pack/install.log /home/seed/install_log.txt; then fail "the password was printed or logged"; fi
ok "six apps installed"

code() { curl -s -o /dev/null -w '%{http_code}' "$@"; }
qbt_login() { curl -s -o /dev/null -w '%{http_code}' --data-urlencode username=seed --data-urlencode "password=$2" -H "Referer: http://$1" "http://$1/api/v2/auth/login"; }
# What a browser behind nginx and the other containers get. Requests from
# this host reach the containers through Docker's gateway, as nginx's do.
# SFTPGo WebClient login: returns 0 when CSRF login redirects to /web/client/files.
sg_login() {
  printf '%s\n' "$1" | python3 -I /opt/sbox-pack/scripts/lib/applogin.py sftpgo-login http://127.0.0.1:8089/sftpgo seed >/dev/null 2>&1
}
# SFTPGo through Authelia: log in at Authelia with $1, then follow the
# OpenID Connect flow from SFTPGo's "Sign in with OpenID" button; 0 when it
# ends in the WebClient's file list. The name is Authelia's cookie host
# (.local added to a name without a dot), resolved to this host.
sg_host=$(. /etc/sbox-pack/sbox.conf; printf '%s' "${SBOX_WEB_HOST:-${SBOX_HOSTNAME}}")
case "${sg_host}" in *.*) sg_ahost=${sg_host} ;; *) sg_ahost=${sg_host}.local ;; esac
sg_curl() { curl -sk --resolve "${sg_ahost}:443:127.0.0.1" "$@"; }
sg_oidc() {
  rm -f /tmp/sgcj
  [ "$(sg_curl -c /tmp/sgcj -o /dev/null -w '%{http_code}' -X POST -H 'Content-Type: application/json' \
    -d "{\"username\":\"seed\",\"password\":\"$1\"}" "https://${sg_ahost}/authelia/api/firstfactor")" = 200 ] || return 1
  [ "$(sg_curl -b /tmp/sgcj -c /tmp/sgcj -L -o /dev/null -w '%{url_effective}' "https://${sg_ahost}/sftpgo/web/client/oidclogin")" = "https://${sg_ahost}/sftpgo/web/client/files" ]
}
# qui through Authelia, as its page does it: the web login with $1, qui's
# "OpenID Connect" button (the authorization URL from oidc/config), Authelia,
# the callback; 0 when it ends on qui's dashboard with a session of seed. The
# cookies stay in /tmp/quicj, for qui_api.
qui_oidc() {
  local url
  rm -f /tmp/quicj
  [ "$(sg_curl -c /tmp/quicj -o /dev/null -w '%{http_code}' -X POST -H 'Content-Type: application/json' \
    -d "{\"username\":\"seed\",\"password\":\"$1\"}" "https://${sg_ahost}/authelia/api/firstfactor")" = 200 ] || return 1
  url=$(qui_api auth/oidc/config | python3 -I -c 'import json, sys; print(json.load(sys.stdin)["authorizationUrl"])') || return 1
  case "${url}" in "https://${sg_ahost}/authelia/api/oidc/authorization?"*code_challenge_method=S256*) ;; *) echo "authorization URL: ${url}"; return 1 ;; esac
  [ "$(sg_curl -b /tmp/quicj -c /tmp/quicj -L -o /dev/null -w '%{http_code} %{url_effective}' "${url}")" = "200 https://${sg_ahost}/qui/dashboard" ] || return 1
  qui_api auth/me | python3 -I -c 'import json, sys; m = json.load(sys.stdin); sys.exit(0 if (m["username"], m["auth_method"]) == ("seed", "oidc") else 1)'
}
qui_api() { local p=$1; shift; sg_curl -b /tmp/quicj -c /tmp/quicj -H 'X-Requested-With: XMLHttpRequest' "$@" "https://${sg_ahost}/qui/api/${p}"; }
# qui's own password login (its form is hidden, its API still has it).
qui_login() { code -X POST -H 'Content-Type: application/json' -d "{\"username\":\"seed\",\"password\":\"$1\"}" http://127.0.0.1:10334/qui/api/auth/login; }
# SFTPGo's WebClient as the signed-in user sees it (the cookie jar sg_oidc
# leaves). hidden: 2FA and Change password are gone from the menu, Shares
# stays, the 2FA page is refused, and Profile has no SSH key / TLS certificate
# sections and a disabled API key checkbox (filters.web_client, migration
# 0036); shown: the same links are there (a record from before 0036).
sg_ui() {
  local mode=$1 base="https://${sg_ahost}/sftpgo/web/client" files profile mfa
  files=$(sg_curl -b /tmp/sgcj "${base}/files")
  profile=$(sg_curl -b /tmp/sgcj "${base}/profile")
  mfa=$(sg_curl -b /tmp/sgcj -o /dev/null -w '%{http_code}' "${base}/mfa")
  grep -q 'title.shares' <<<"${files}" || { echo "no Shares link"; return 1; }
  if [ "${mode}" = hidden ]; then
    ! grep -q 'title.two_factor_auth_short' <<<"${files}" || { echo "2FA link shown"; return 1; }
    ! grep -q 'title.change_password' <<<"${files}" || { echo "Change password shown"; return 1; }
    [ "${mfa}" = 403 ] || { echo "GET /web/client/mfa: ${mfa}"; return 1; }
    ! grep -q 'id="public_keys"' <<<"${profile}" || { echo "SSH public keys shown on Profile"; return 1; }
    ! grep -q 'id="tls_certs"' <<<"${profile}" || { echo "TLS certificates shown on Profile"; return 1; }
    grep 'id="idAllowAPIKeyAuth"' <<<"${profile}" | grep -q 'disabled="disabled"' || { echo "API key checkbox is not disabled"; return 1; }
  else
    grep -q 'title.two_factor_auth_short' <<<"${files}" && grep -q 'title.change_password' <<<"${files}" || { echo "2FA / Change password missing"; return 1; }
    [ "${mfa}" = 200 ] || { echo "GET /web/client/mfa: ${mfa}"; return 1; }
    grep -q 'id="public_keys"' <<<"${profile}" && grep -q 'id="tls_certs"' <<<"${profile}" || { echo "key sections missing on Profile"; return 1; }
  fi
}
check_access() {
  local got
  # qBittorrent: no login from the gateway (nginx); other containers log in.
  [ "$(code http://127.0.0.1:10767/api/v2/app/version)" = 200 ] || fail "qbittorrent asks the gateway (nginx) for a login"
  got=$(docker exec prowlarr curl -s -o /dev/null -w '%{http_code}' http://qbittorrent:10767/api/v2/app/version)
  [ "${got}" = 403 ] || fail "qbittorrent lets another container in without a login: ${got}"
  got=$(docker exec prowlarr curl -s -o /dev/null -w '%{http_code}' --data-urlencode username=seed --data-urlencode "password=${pw}" -H 'Referer: http://qbittorrent:10767' http://qbittorrent:10767/api/v2/auth/login)
  [ "${got}" = 204 ] || fail "qbittorrent refuses the master login from another container: ${got}"
  got=$(docker exec prowlarr curl -s -o /dev/null -w '%{http_code}' --data-urlencode username=seed --data-urlencode "password=wrong" -H 'Referer: http://qbittorrent:10767' http://qbittorrent:10767/api/v2/auth/login)
  [ "${got}" = 401 ] || fail "qbittorrent takes a wrong password from another container: ${got}"
  # SFTPGo: signs in through Authelia (OpenID Connect) and nowhere else: its
  # own password form is closed (the record's password is random), WebAdmin
  # and REST API are off.
  sg_oidc "${pw}" || fail "sftpgo: the sign-in through Authelia does not end in the WebClient"
  ! sg_oidc wrong || fail "sftpgo: signed in with a wrong Authelia password"
  ! sg_login "${pw}" || fail "sftpgo takes the master password in its own form"
  [ "$(code http://127.0.0.1:8089/sftpgo/web/client/login | head -c 3)" = 200 ] && curl -s http://127.0.0.1:8089/sftpgo/web/client/login | grep -q 'oidclogin' || fail "sftpgo: no OpenID button on the login page"
  grep -qx 'SSL_CERT_FILE=/var/lib/sftpgo/ca-bundle.pem' /home/seed/docker/sftpgo/oidc.env && [ "$(stat -c '%a %U' /home/seed/docker/sftpgo/oidc.env)" = "600 seed" ] || fail "sftpgo oidc.env"
  if grep -qs 'CLIENT_SECRET' /home/seed/docker/.env /home/seed/docker/docker-compose.yml; then fail "the SFTPGo client secret is in ~/docker/.env or docker-compose.yml"; fi
  grep -qF -f <(sed -n 's/^AUTHELIA_SFTPGO_CLIENT_SECRET=//p' /etc/sbox-pack/authelia-secrets.conf) /home/seed/docker/sftpgo/oidc.env || fail "oidc.env does not hold Authelia's client secret"
  [ "$(code http://127.0.0.1:8089/api/v2/token)" = 404 ] && [ "$(code http://127.0.0.1:8089/sftpgo/web/admin/login)" = 404 ] || fail "sftpgo exposes admin or REST API"
  # Syncthing: no GUI login of its own.
  if grep -q '<user>\|<password>' /home/seed/docker/syncthing/config.xml; then fail "syncthing still has a GUI login"; fi
  [ "$(code http://127.0.0.1:8384/)" = 200 ] || fail "syncthing GUI"
  # Sonarr, Prowlarr: the UI without a login; the API still needs the key.
  for a in sonarr:8989 prowlarr:9696; do
    got=$(curl -s -o /dev/null -w '%{http_code} %{redirect_url}' "http://127.0.0.1:${a#*:}/${a%%:*}/")
    [ "${got}" = "200 " ] || fail "${a%%:*} UI asks for a login: ${got}"
    grep -q '<AuthenticationMethod>External</AuthenticationMethod>' "/home/seed/docker/${a%%:*}/config.xml" || fail "${a%%:*} is not External"
    got=$(code "http://127.0.0.1:${a#*:}/${a%%:*}/api/$([ "${a%%:*}" = sonarr ] && echo v3 || echo v1)/system/status")
    [ "${got}" = 401 ] || fail "${a%%:*} API without the key: ${got}"
  done
  # qui: signs in through Authelia (OpenID Connect) and nowhere else.
  qui_oidc "${pw}" || { docker logs --tail 20 qui; fail "qui: the sign-in through Authelia does not end on its dashboard"; }
  curl -s http://127.0.0.1:10334/qui/api/auth/oidc/config | python3 -I -c 'import json, sys; c = json.load(sys.stdin); sys.exit(0 if c["enabled"] and c["disableBuiltInLogin"] and c["issuerUrl"] == sys.argv[1] else 1)' "https://${sg_ahost}/authelia" || fail "qui: OpenID settings, or its password form is shown"
  [ "$(code http://127.0.0.1:10334/qui/api/instances)" = 403 ] || fail "qui's API answers without a session or key"
  [ "$(sg_curl -o /dev/null -w '%{http_code}' "https://${sg_ahost}/qui/api/auth/oidc/callback?code=x&state=y")" = 302 ] || fail "qui's OIDC callback answers without the web login"
  got=$(qui_login "${pw}")
  [ "${got}" != 200 ] || fail "qui takes the master password in its own login"
  [ "$(stat -c '%a %U' /home/seed/docker/qui/oidc.env)" = "600 seed" ] && grep -qx 'SSL_CERT_FILE=/config/ca-bundle.pem' /home/seed/docker/qui/oidc.env || fail "qui oidc.env"
  grep -qF -f <(sed -n 's/^AUTHELIA_QUI_CLIENT_SECRET=//p' /etc/sbox-pack/authelia-secrets.conf) /home/seed/docker/qui/oidc.env || fail "qui's oidc.env does not hold Authelia's client secret"
  if grep -qF -f <(sed -n 's/^AUTHELIA_.*_CLIENT_SECRET=//p' /etc/sbox-pack/authelia-secrets.conf) -r /home/seed/docker/.env /home/seed/docker/docker-compose.yml /home/seed/install_log.txt /var/log/sbox-pack; then fail "a client secret is in ~/docker/.env, docker-compose.yml or a log"; fi
}
wait_apps() {
  for i in $(seq 90); do
    [ "$(code http://127.0.0.1:10767/)" = 200 ] && [ "$(code http://127.0.0.1:8089/sftpgo/static/favicon.png)" = 200 ] && [ "$(code http://127.0.0.1:8384/)" = 200 ] &&
      [ "$(code http://127.0.0.1:8989/sonarr/ping)" = 200 ] && [ "$(code http://127.0.0.1:9696/prowlarr/ping)" = 200 ] &&
      [ "$(code http://127.0.0.1:10334/qui/api/auth/oidc/config)" = 200 ] && return 0
    sleep 2
  done
}
wait_apps
check_access
# A new qui has no local account at all (428: none set up), and nobody can
# make one while the OpenID sign-in is on.
[ "$(qui_login "${pw}")" = 428 ] || fail "a new qui has a local account: $(qui_login "${pw}")"
[ "$(code -X POST -H 'Content-Type: application/json' -d '{"username":"other","password":"other-pass-1"}' http://127.0.0.1:10334/qui/api/auth/setup)" = 403 ] || fail "qui lets anyone set up a local account"
# SFTPGo container + nginx share flow checks.
[ -f /home/seed/docker/sftpgo/sftpgo.db ] && [ ! -e /home/seed/docker/sftpgo/.load.json ] || fail "sftpgo database or leftover .load.json"
[ "$(docker inspect -f '{{.Config.Image}} {{.Config.User}}' sftpgo)" = "drakkan/sftpgo:latest $(id -u seed):$(id -g seed)" ] || fail "sftpgo container: $(docker inspect -f '{{.Config.Image}} {{.Config.User}}' sftpgo)"
nginx -t 2>/tmp/nginx-t || { cat /tmp/nginx-t; fail "nginx -t with the sftpgo locations"; }
if pgrep -x nginx >/dev/null; then nginx -s reload; else nginx; fi
sleep 1
( umask 077; printf 'machine 127.0.0.1 login seed password %s\n' "$(cat /root/pw)" >/root/netrc )
sgurl=https://${sg_ahost}/sftpgo
[ "$(sg_curl -o /dev/null -w '%{http_code}' "${sgurl}/web/client/login")" = 302 ] || fail "sftpgo: login page without the web login"
sg_oidc "${pw}" && [ "$(sg_curl -b /tmp/sgcj -o /dev/null -w '%{http_code}' "${sgurl}/web/client/login")" = 200 ] || fail "sftpgo: login page with the web login"
sg_ui hidden >/tmp/sgui.out || fail "sftpgo: WebClient restrictions: $(cat /tmp/sgui.out)"
install -d -o seed -g seed /home/seed/sgshare
head -c 300000 /dev/urandom >/home/seed/sgshare/clip.mkv; chown seed:seed /home/seed/sgshare/clip.mkv
docker stop sftpgo >/dev/null
printf '{"shares":[{"id":"testclip1","name":"Clips","scope":1,"paths":["/sgshare"],"username":"seed"}]}\n' >/home/seed/docker/sftpgo/.share.json
chown seed:seed /home/seed/docker/sftpgo/.share.json
runuser -u seed -- docker compose -f /home/seed/docker/docker-compose.yml --env-file /home/seed/docker/.env run --rm --no-deps -T sftpgo \
  sftpgo initprovider --loaddata-from /var/lib/sftpgo/.share.json --loaddata-mode 0 --loaddata-clean >/dev/null
docker start sftpgo >/dev/null && wait_apps
[ "$(sg_curl -o /dev/null -w '%{http_code}' "${sgurl}/web/client/pubshares/testclip1/browse")" = 200 ] || fail "sftpgo: public share browse page"
sg_curl "${sgurl}/web/client/pubshares/testclip1/dirs?path=" | grep -q 'clip.mkv' || fail "sftpgo: public share /dirs JSON"
got=$(sg_curl -I -w '%{http_code} %{content_type}' -o /tmp/sghead "${sgurl}/web/client/pubshares/testclip1/browse?path=%2Fclip.mkv")
[ "$got" = "200 video/matroska" ] && grep -qi '^accept-ranges: bytes' /tmp/sghead || fail "sftpgo: direct file link (HEAD): $got $(cat /tmp/sghead)"
[ "$(sg_curl -o /tmp/sgpart -w '%{http_code}' -r 0-99 "${sgurl}/web/client/pubshares/testclip1/browse?path=%2Fclip.mkv")" = 206 ] && cmp -s /tmp/sgpart <(head -c 100 /home/seed/sgshare/clip.mkv) || fail "sftpgo: Range on direct file link"
sg_curl -o /tmp/sgfull "${sgurl}/web/client/pubshares/testclip1/browse?path=%2Fclip.mkv" && cmp -s /tmp/sgfull /home/seed/sgshare/clip.mkv || fail "sftpgo: full direct file download"
for m in DELETE PUT PATCH; do
  [ "$(sg_curl -o /dev/null -w '%{http_code}' -X "$m" --data x "${sgurl}/web/client/pubshares/testclip1/browse?path=%2Fclip.mkv")" = 403 ] || fail "sftpgo: ${m} on a share"
done
[ "$(sg_curl -o /dev/null -w '%{http_code}' "${sgurl}/web/client/pubshares/nope1234/browse")" = 404 ] || fail "sftpgo: unknown share"
# Uploads: SFTPGo refuses them on the Read share (scope 1) and takes them on a
# Read/Write share (scope 3). loaddata adds the second share to the database
# (testclip1 stays); --loaddata-clean only deletes the JSON file afterwards.
head -c 100000 /dev/urandom >/tmp/sgup.bin
got=$(sg_curl -o /dev/null -w '%{http_code}' -X POST -H 'Content-Type: application/octet-stream' --data-binary @/tmp/sgup.bin "${sgurl}/web/client/pubshares/testclip1/up.bin")
[ "$got" = 403 ] && [ ! -e /home/seed/sgshare/up.bin ] || fail "sftpgo: upload to a read-only share: $got"
docker stop sftpgo >/dev/null
printf '{"shares":[{"id":"testdrop1","name":"Drop","scope":3,"paths":["/sgshare"],"username":"seed"}]}\n' >/home/seed/docker/sftpgo/.share.json
chown seed:seed /home/seed/docker/sftpgo/.share.json
runuser -u seed -- docker compose -f /home/seed/docker/docker-compose.yml --env-file /home/seed/docker/.env run --rm --no-deps -T sftpgo \
  sftpgo initprovider --loaddata-from /var/lib/sftpgo/.share.json --loaddata-mode 0 --loaddata-clean >/dev/null || fail "sftpgo: could not make the Read/Write share"
docker start sftpgo >/dev/null && wait_apps
got=$(sg_curl -o /tmp/sgupout -w '%{http_code}' -X POST -H 'Content-Type: application/octet-stream' --data-binary @/tmp/sgup.bin "${sgurl}/web/client/pubshares/testdrop1/up.bin")
[[ "$got" = 20[01] ]] && cmp -s /tmp/sgup.bin /home/seed/sgshare/up.bin || fail "sftpgo: upload to a Read/Write share: $got $(cat /tmp/sgupout)"
rm -f /tmp/sgup.bin /tmp/sgupout /home/seed/sgshare/up.bin
# Migration 0036 on a record from before it: no web_client flags and SFTPGo's
# own TOTP on (SFTPGo refuses mfa-disabled for such a user, so the loaddata
# switches TOTP off in the same run). The share made above must survive.
docker stop sftpgo >/dev/null
printf '%s' '{"users":[{"username":"seed","password":"old-record-password-1","status":1,"home_dir":"/srv/home","permissions":{"/":["*"]},"filters":{"totp_config":{"enabled":true,"config_name":"Default","secret":{"status":"Plain","payload":"JBSWY3DPEHPK3PXP"},"protocols":["HTTP"]}}}]}' >/home/seed/docker/sftpgo/.old.json
chown seed:seed /home/seed/docker/sftpgo/.old.json
runuser -u seed -- docker compose -f /home/seed/docker/docker-compose.yml --env-file /home/seed/docker/.env run --rm --no-deps -T sftpgo \
  sftpgo initprovider --loaddata-from /var/lib/sftpgo/.old.json --loaddata-mode 0 --loaddata-clean >/dev/null || fail "sftpgo: could not make the pre-0036 record"
docker start sftpgo >/dev/null && wait_apps
sg_oidc "${pw}" && sg_ui shown >/tmp/sgui.out || fail "sftpgo: pre-0036 record does not show the WebClient controls: $(cat /tmp/sgui.out)"
for run in 1 2; do
  bash /opt/sbox-pack/scripts/migrations/0036-sftpgo-webclient.sh >/tmp/mig36.out 2>&1 || { tail -n 20 /tmp/mig36.out; fail "migration 0036 (run ${run})"; }
  wait_apps
  sg_oidc "${pw}" && sg_ui hidden >/tmp/sgui.out || fail "sftpgo: after migration 0036 (run ${run}): $(cat /tmp/sgui.out)"
  [ "$(sg_curl -o /dev/null -w '%{http_code}' "${sgurl}/web/client/pubshares/testclip1/browse")" = 200 ] || fail "sftpgo: share lost by migration 0036 (run ${run})"
  [ ! -e /home/seed/docker/sftpgo/.load.json ] || fail "sftpgo: leftover .load.json after migration 0036"
done
! sg_login "old-record-password-1" || fail "sftpgo: the pre-0036 password still opens the password form"
ok "migration 0036: WebClient controls hidden (TOTP record included), share kept, idempotent"
rm -rf /home/seed/sgshare /tmp/sghead /tmp/sgpart /tmp/sgfull
grep -q 'Sonarr: no second login; the web login is enough (single sign-on)' /home/seed/install_log.txt || fail "no single sign-on note"
grep -A10 '^\[WebUI\]' /home/seed/docker/qbittorrent/qBittorrent/qBittorrent.conf | grep -qx 'Username=seed' || fail "qBittorrent.conf has no [WebUI] Username=seed"
grep -qx 'Session\\DefaultSavePath=/home/seed/torrents/qbittorrent' /home/seed/docker/qbittorrent/qBittorrent/qBittorrent.conf || fail "qBittorrent's save path: $(grep -i savepath /home/seed/docker/qbittorrent/qBittorrent/qBittorrent.conf)"
curl -s http://127.0.0.1:10767/api/v2/app/defaultSavePath | grep -qx '/home/seed/torrents/qbittorrent' || fail "qBittorrent reports another default save path: $(curl -s http://127.0.0.1:10767/api/v2/app/defaultSavePath)"
# qBittorrent: linuxserver.io's libtorrent 1.2 build, and a new install gets
# the seeding settings (applogin.py qbittorrent_seeding_profile): queueing off,
# the OS page cache with a small disk cache, connection and upload slot limits, ... sized here for a
# hard disk and a 1 Gbit/s link (set below). A reinstall over the config keeps
# the user's own values.
qconf=/home/seed/docker/qbittorrent/qBittorrent/qBittorrent.conf
qp() { curl -s http://127.0.0.1:10767/api/v2/app/preferences | python3 -c 'import json, sys; p = json.load(sys.stdin); print(" ".join(f"{k}={p[k]}" for k in sys.argv[1:]))' "$@"; }
# disk_io_*_mode 1: EnableOSCache.
want="queueing_enabled=False max_connec=500 max_connec_per_torrent=100 max_uploads=60 max_uploads_per_torrent=15 file_pool_size=5000 async_io_threads=4 disk_queue_size=16777216 disk_cache_ttl=60 disk_io_read_mode=1 disk_io_write_mode=1 enable_coalesce_read_write=True send_buffer_low_watermark=3072 send_buffer_watermark=10240 send_buffer_watermark_factor=150 request_queue_size=2000 connection_speed=50 preallocate_all=True upnp=False"
# shellcheck disable=SC2086 # the preference names, one word each
got=$(qp $(sed 's/=[^ ]*//g' <<<"${want}"))
[ "${got}" = "${want}" ] || fail "qBittorrent's seeding settings after the install: ${got}"
curl -s http://127.0.0.1:10767/api/v2/app/buildInfo | python3 -c 'import json, sys; b = json.load(sys.stdin); sys.exit(0 if b["libtorrent"].startswith("1.2.") else 1)' ||
  fail "qBittorrent does not run libtorrent 1.2: $(curl -s http://127.0.0.1:10767/api/v2/app/buildInfo)"
grep -q 'qBittorrent: seeding settings set, sized for this server (.*HDD, 1000 Mbit/s)' /home/seed/install_log.txt || fail "no note about qBittorrent's seeding settings"
# The cache size depends on the RAM of the machine that runs this test.
cache=$(bash -c 'source /opt/sbox-pack/scripts/lib/common.sh; python3 -I -c "import sys; sys.path.insert(0, \"/opt/sbox-pack/scripts/lib\"); import applogin; print(applogin.qbittorrent_cache_mib(int(sys.argv[1])))" "$(sbox_mem_total_mib)"')
[ "$(qp disk_cache)" = "disk_cache=${cache}" ] || fail "qBittorrent's disk cache: $(qp disk_cache), not ${cache}"
[ ! -e /home/seed/recommendations.txt ] || ! grep -q qBittorrent /home/seed/recommendations.txt || fail "a new qBittorrent gets recommendations: $(cat /home/seed/recommendations.txt)"
curl -s -o /dev/null --data-urlencode 'json={"queueing_enabled":true,"max_connec":300}' http://127.0.0.1:10767/api/v2/app/setPreferences
docker restart qbittorrent >/dev/null
sbox install qbittorrent --reinstall </dev/null >/tmp/qreinst.out 2>&1 || { tail -n 20 /tmp/qreinst.out; fail "sbox install qbittorrent --reinstall"; }
for i in $(seq 30); do got=$(qp queueing_enabled max_connec 2>/dev/null) && [ -n "${got}" ] && break; sleep 1; done
[ "${got}" = "queueing_enabled=True max_connec=300" ] && ! grep -q 'seeding settings set' /tmp/qreinst.out || fail "a reinstall changed the user's qBittorrent settings: ${got}"
curl -s -o /dev/null --data-urlencode 'json={"queueing_enabled":false,"max_connec":500}' http://127.0.0.1:10767/api/v2/app/setPreferences
# Syncthing's first setup: no "no password" warning, new folders under ~/sync.
st=/home/seed/docker/syncthing/config.xml
grep -q '<insecureAdminAccess>true</insecureAdminAccess>' "${st}" || fail "syncthing: no insecureAdminAccess after the first setup"
grep -q '<folder id="" [^>]*path="/home/seed/sync"' "${st}" || { grep -A1 '<defaults>' "${st}"; fail "syncthing: default folder path"; }
ok "single sign-on: Sonarr/Prowlarr External (API needs its key), Syncthing open, qBittorrent open for nginx only; SFTPGo (signs in through Authelia/OpenID Connect only, its password form closed, no client secret in ~/docker/.env or the compose file; public folder shares with direct links and HTTP Range, uploads only with Write scope) and qui (through Authelia/OpenID Connect only, no local account on a new install); qBittorrent (for other apps) takes the master login and refuses a wrong one; qBittorrent on libtorrent 1.2 with the seeding settings after a new install, a reinstall keeps the user's values"

# Docker networks (docs/apps/network.md): Syncthing alone on its own,
# SFTPGo on "browser", Prowlarr on the shared one and on
# "flaresolverr"; nothing gets across, by name or by address, while the
# shared network's links keep working.
nets() { docker inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' "$1"; }
ipof() { docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}' "$1" | awk '{ print $1 }'; }
[ "$(nets syncthing)" = "sbox_syncthing " ] || fail "syncthing's networks: $(nets syncthing)"
[ "$(nets sftpgo)" = "sbox_browser " ] || fail "sftpgo's networks: $(nets sftpgo)"
[ "$(nets prowlarr)" = "sbox_default sbox_flaresolverr " ] || fail "prowlarr's networks: $(nets prowlarr)"
for a in sonarr qbittorrent qui; do [ "$(nets "${a}")" = "sbox_default " ] || fail "${a}'s networks: $(nets "${a}")"; done
reach() { docker exec "$1" curl -s -m 5 -o /dev/null -w '%{http_code}' "$2"; }
st_ip=$(ipof syncthing) sg_ip=$(ipof sftpgo)
for url in http://syncthing:8384/ "http://${st_ip}:8384/" http://sftpgo:8080/sftpgo/static/favicon.png "http://${sg_ip}:8080/sftpgo/static/favicon.png"; do
  for a in prowlarr sonarr qbittorrent; do
    got=$(reach "${a}" "${url}") && fail "${a} reaches isolated container at ${url} (${got})"
  done
done
[ "$(reach sonarr http://prowlarr:9696/prowlarr/ping)" = 200 ] && [ "$(reach prowlarr http://sonarr:8989/sonarr/ping)" = 200 ] &&
  [ "$(reach sonarr http://qbittorrent:10767/api/v2/app/version)" = 403 ] || fail "a link on the shared network is broken"
[ "$(code http://127.0.0.1:8384/)" = 200 ] && [ "$(code http://127.0.0.1:8089/sftpgo/static/favicon.png)" = 200 ] || fail "nginx's way in (127.0.0.1) to syncthing or sftpgo"
# An existing install (every app on the shared network): the update step
# re-creates exactly those containers, a stopped one stays stopped, an
# unused network of the project goes, one a stopped container names stays.
docker network connect sbox_default syncthing
docker stop sftpgo >/dev/null && docker network connect sbox_default sftpgo
docker network create --label com.docker.compose.project=sbox sbox_unused >/dev/null
docker network create --label com.docker.compose.project=sbox sbox_kept >/dev/null
docker create --name keepme --network sbox_kept drakkan/sftpgo:latest >/dev/null
prowlarr_started=$(docker inspect -f '{{.State.StartedAt}}' prowlarr)
bash -c 'source /opt/sbox-pack/scripts/lib/common.sh; sbox_docker_networks_apply' >/tmp/netapply.out 2>&1 || { tail -n 20 /tmp/netapply.out; fail "sbox_docker_networks_apply"; }
[ "$(nets syncthing)" = "sbox_syncthing " ] && [ "$(docker inspect -f '{{.State.Running}}' syncthing)" = true ] || { cat /tmp/netapply.out; fail "syncthing after the network step: $(nets syncthing)"; }
[ "$(nets sftpgo)" = "sbox_browser " ] && [ "$(docker inspect -f '{{.State.Running}}' sftpgo)" = false ] || { cat /tmp/netapply.out; fail "sftpgo after the network step: $(nets sftpgo)"; }
[ "$(docker inspect -f '{{.State.StartedAt}}' prowlarr)" = "${prowlarr_started}" ] || fail "the network step re-created prowlarr, whose networks were right"
! docker network inspect sbox_unused >/dev/null 2>&1 && docker network inspect sbox_kept >/dev/null 2>&1 || fail "network prune: unused one kept or the stopped container's one removed"
docker rm keepme >/dev/null && docker network rm sbox_kept >/dev/null
bash -c 'source /opt/sbox-pack/scripts/lib/common.sh; sbox_docker_networks_apply' >/tmp/netapply.out 2>&1 && ! grep -q 're-creating' /tmp/netapply.out || { cat /tmp/netapply.out; fail "the network step is not idempotent"; }
docker start sftpgo >/dev/null
wait_apps
check_access
ok "Docker networks: Syncthing alone, SFTPGo on browser, Prowlarr also on flaresolverr; no container reaches Syncthing or SFTPGo from outside its networks (by name or address), the shared links and nginx's way in work; the update step moves old containers (stopped stay stopped, others untouched) and removes only unused networks"

# Sonarr's root folder: ~/tv from the install; migration 0012 adds it when
# missing, keeps the user's own, says "already" on a re-run and leaves a
# stopped Sonarr alone with a note.
key=$(sed -n 's|.*<ApiKey>\(.*\)</ApiKey>.*|\1|p' /home/seed/docker/sonarr/config.xml)
rf() { local sub=${1:-}; [ $# -gt 0 ] && shift; curl -s -H "X-Api-Key: ${key}" "http://127.0.0.1:8989/sonarr/api/v3/rootfolder${sub}" "$@"; }
rf_paths() { rf | python3 -c 'import json, sys; print(" ".join(sorted(f["path"] for f in json.load(sys.stdin))))'; }
[ "$(rf_paths)" = /home/seed/tv ] || fail "Sonarr's root folders after the install: $(rf_paths)"
grep -q 'Sonarr: root folder /home/seed/tv is set' /home/seed/install_log.txt || fail "no root folder note"
install -d -o seed -g seed /home/seed/mytv
rf "" -X POST -H 'Content-Type: application/json' -d '{"path":"/home/seed/mytv"}' >/dev/null
id=$(rf | python3 -c 'import json, sys; print(next(f["id"] for f in json.load(sys.stdin) if f["path"] == "/home/seed/tv"))')
rf "/${id}" -X DELETE >/dev/null
[ "$(rf_paths)" = /home/seed/mytv ] || fail "could not prepare the root folders: $(rf_paths)"
bash /opt/sbox-pack/scripts/migrations/0012-sonarr-root-folder.sh </dev/null >/tmp/mig12.out 2>&1 || { tail -n 20 /tmp/mig12.out; fail "migration 0012"; }
[ "$(rf_paths)" = "/home/seed/mytv /home/seed/tv" ] || fail "root folders after migration 0012: $(rf_paths)"
bash /opt/sbox-pack/scripts/migrations/0012-sonarr-root-folder.sh </dev/null >/tmp/mig12.out 2>&1 || { tail -n 20 /tmp/mig12.out; fail "migration 0012 (again)"; }
grep -q 'Sonarr already has the root folder /home/seed/tv' /tmp/mig12.out && [ "$(rf_paths)" = "/home/seed/mytv /home/seed/tv" ] || { cat /tmp/mig12.out; fail "migration 0012 re-run"; }
docker stop sonarr >/dev/null
SECONDS=0
bash /opt/sbox-pack/scripts/migrations/0012-sonarr-root-folder.sh </dev/null >/tmp/mig12.out 2>&1 || { tail -n 20 /tmp/mig12.out; fail "migration 0012 failed on a stopped Sonarr"; }
[ "${SECONDS}" -lt 90 ] && grep -q 'was not added as its root folder' /tmp/mig12.out || { cat /tmp/mig12.out; fail "migration 0012 on a stopped Sonarr (${SECONDS} s)"; }
docker start sonarr >/dev/null && wait_apps
ok "Sonarr: root folder ~/tv set by the install; migration 0012 adds it next to the user's own, says already on a re-run, skips a stopped Sonarr"

# ~/step_by_step_guide.txt's values, tested by the apps themselves: Sonarr's
# own "Test" for SABnzbd and qBittorrent, Prowlarr's for Sonarr, each with
# exactly what the guide says. SABnzbd answers sabnzbd:8080 only with that
# name on its host_whitelist, and Sonarr sees its category tv only once it is
# saved (the sabnzbd install; migration 0015 for older servers, keeping the
# names already there and bringing back a deleted tv).
cat >/tmp/arrtest.py <<'PY'
import json, os, sys, urllib.error, urllib.request
base, key, kind, impl = sys.argv[1:5]
values = dict(a.split("=", 1) for a in sys.argv[5:])
values = {k: (sys.stdin.readline().strip() if v == "@stdin" else v) for k, v in values.items()}
def call(method, path, body=None):
    req = urllib.request.Request(base + path, method=method, data=None if body is None else json.dumps(body).encode(),
                                 headers={"X-Api-Key": key, "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=90) as r:
            return r.status, r.read().decode()
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode()
item = next(s for s in json.loads(call("GET", f"/{kind}/schema")[1]) if s["implementation"] == impl)
extra = {k: values.pop(k) for k in ("syncLevel",) if k in values}
missing = set(values) - {f["name"] for f in item["fields"]}
if missing:
    sys.exit(f"{impl}: no fields {sorted(missing)}")
for f in item["fields"]:
    if f["name"] in values:
        f["value"] = int(values[f["name"]]) if f["name"] == "port" else values[f["name"]]
item.update(name=impl, **extra)
# ARR_SAVE=1: save it (as the user would after the test) instead of testing.
code, body = call("POST", f"/{kind}?forceSave=true", item) if os.environ.get("ARR_SAVE") == "1" else call("POST", f"/{kind}/test", item)
print(code, body[:400])
sys.exit(0 if code in (200, 201, 204) else 1)
PY
sbox install sabnzbd >/tmp/sab.out 2>&1 || { tail -n 30 /tmp/sab.out; fail "sbox install sabnzbd"; }
skey=$(sed -n 's/^api_key = //p' /home/seed/docker/sabnzbd/sabnzbd.ini)
grep -q 'SABnzbd is ready for Sonarr and Prowlarr' /home/seed/install_log.txt || { tail -n 20 /tmp/sab.out; fail "no SABnzbd ready note"; }
# As the guide says: no URL Base (an advanced field; SABnzbd answers with and
# without /sabnzbd), category sonarr.
sab_test() { python3 /tmp/arrtest.py http://127.0.0.1:8989/sonarr/api/v3 "${key}" downloadclient Sabnzbd host=sabnzbd port=8080 apiKey="${skey}" tvCategory=sonarr; }
sab_cats() { curl -s "http://127.0.0.1:65080/sabnzbd/api?mode=get_cats&output=json&apikey=${skey}"; }
sab_debug() {
  cat /tmp/sabtest.out; sab_cats; echo
  docker exec sonarr curl -s "http://sabnzbd:8080/sabnzbd/api?mode=get_config&output=json&apikey=${skey}" | python3 -c 'import json, sys; c = json.load(sys.stdin).get("config", {}); print("misc.complete_dir:", c.get("misc", {}).get("complete_dir"), "| categories:", [x.get("name") for x in c.get("categories", [])])' || true
  docker exec sonarr curl -s "http://sabnzbd:8080/sabnzbd/api?mode=version&output=json" || true; echo
  docker logs sonarr 2>&1 | grep -i -B2 -A6 'sabnzbd' | tail -40 | cut -c1-300
}
sab_test >/tmp/sabtest.out 2>&1 || { sab_debug; fail "Sonarr's test of SABnzbd with the guide's values"; }
# Behind nginx: SABnzbd 5 (verify_xff_header) refuses a page whose
# X-Forwarded-For holds a public address; nginx must not pass one on, not
# even one the browser sent. 8.8.8.8: a public address (SABnzbd counts the
# documentation ranges 192.0.2.0/24 etc. as private). A server entry gets
# SABnzbd past its first-start wizard, which it never refuses.
curl -s "http://127.0.0.1:65080/sabnzbd/api?mode=set_config&section=servers&keyword=dummy&host=news.example.com&port=563&enable=0&output=json&apikey=${skey}" >/dev/null
got=$(curl -s -o /dev/null -w '%{http_code}' -H 'X-Forwarded-For: 8.8.8.8' http://127.0.0.1:65080/sabnzbd/)
[ "${got}" = 403 ] || fail "SABnzbd took a public X-Forwarded-For (${got}): this check no longer tests anything"
if pgrep -x nginx >/dev/null; then nginx -s reload; else nginx; fi
sleep 1
# Through nginx with an Authelia session (the cookie jar sg_oidc leaves).
sg_oidc "${pw}" || fail "Authelia login for the SABnzbd check"
got=$(sg_curl -b /tmp/sgcj -o /tmp/sabpage -w '%{http_code}' -H 'X-Forwarded-For: 8.8.8.8' "https://${sg_ahost}/sabnzbd/")
[ "${got}" = 200 ] && ! grep -q 'access denied' /tmp/sabpage || { head -c 300 /tmp/sabpage; fail "SABnzbd through nginx: ${got}"; }
got=$(sg_curl -o /dev/null -w '%{http_code}' "https://${sg_ahost}/sabnzbd/")
[ "${got}" = 302 ] || fail "SABnzbd through nginx without the web login: ${got}"
# The nginx location follows the version the container runs: 5.2.0 and newer
# (Starlette) get nginx/templates/sabnzbd-5.2.conf, older ones
# nginx/apps/sabnzbd.conf (sbox_sabnzbd_nginx_src).
sab_ver=$(bash -c 'source /opt/sbox-pack/scripts/lib/common.sh; sbox_sabnzbd_version') || fail "the SABnzbd version cannot be told from the container"
if bash -c 'source /opt/sbox-pack/scripts/lib/common.sh; sbox_version_ge "$1" 5.2.0' v "${sab_ver}"; then
  sab52=1 sab_conf=/opt/sbox-pack/nginx/templates/sabnzbd-5.2.conf sab_other=/opt/sbox-pack/nginx/apps/sabnzbd.conf
else
  sab52=0 sab_conf=/opt/sbox-pack/nginx/apps/sabnzbd.conf sab_other=/opt/sbox-pack/nginx/templates/sabnzbd-5.2.conf
fi
cmp -s "${sab_conf}" /etc/nginx/apps/sabnzbd.conf || fail "SABnzbd ${sab_ver}: /etc/nginx/apps/sabnzbd.conf is not ${sab_conf}"
if [ "${sab52}" = 1 ]; then
  # Starlette's trailing-slash redirect, built from X-Forwarded-Proto and
  # Host 127.0.0.1:65080: nginx must hand back the visitor's host.
  got=$(sg_curl -b /tmp/sgcj -o /dev/null -w '%{http_code} %{redirect_url}' "https://${sg_ahost}/sabnzbd")
  case "${got}" in 30[1278]" https://${sg_ahost}/sabnzbd/") ;; *) fail "SABnzbd ${sab_ver} through nginx: /sabnzbd redirects to ${got}" ;; esac
  got=$(curl -s -o /dev/null -w '%{http_code}' -H 'Forwarded: for="8.8.8.8"' http://127.0.0.1:65080/sabnzbd/)
  [ "${got}" = 403 ] || fail "SABnzbd ${sab_ver} took an RFC 7239 Forwarded header (${got}): this check no longer tests anything"
  got=$(sg_curl -b /tmp/sgcj -o /tmp/sabpage -w '%{http_code}' -H 'Forwarded: for="8.8.8.8"' "https://${sg_ahost}/sabnzbd/")
  [ "${got}" = 200 ] || { head -c 300 /tmp/sabpage; fail "SABnzbd ${sab_ver} through nginx with a Forwarded header: ${got}"; }
fi
curl -s "http://127.0.0.1:65080/sabnzbd/api?mode=del_config&section=servers&keyword=dummy&output=json&apikey=${skey}" >/dev/null
wl() { curl -s "http://127.0.0.1:65080/sabnzbd/api?mode=get_config&section=misc&keyword=host_whitelist&output=json&apikey=${skey}" | python3 -c 'import json, sys; print(",".join(json.load(sys.stdin)["config"]["misc"]["host_whitelist"]))'; }
own=$(wl | tr ',' '\n' | grep -vx sabnzbd | paste -sd, -)
[ -n "${own}" ] || fail "SABnzbd's own names left its host_whitelist: $(wl)"
curl -s "http://127.0.0.1:65080/sabnzbd/api?mode=set_config&section=misc&keyword=host_whitelist&value=${own},mine&output=json&apikey=${skey}" >/dev/null
if sab_test >/tmp/sabtest.out 2>&1; then fail "Sonarr reached SABnzbd without sabnzbd on its host_whitelist"; fi
curl -s "http://127.0.0.1:65080/sabnzbd/api?mode=del_config&section=categories&keyword=sonarr&output=json&apikey=${skey}" >/dev/null
sab_cats | grep -q '"sonarr"' && fail "could not delete the category sonarr for the test"
bash /opt/sbox-pack/scripts/migrations/0015-sabnzbd-access.sh </dev/null >/tmp/mig15.out 2>&1 || { tail -n 20 /tmp/mig15.out; fail "migration 0015"; }
[ "$(wl)" = "${own},mine,sabnzbd" ] || fail "host_whitelist after migration 0015: $(wl)"
sab_cats | grep -q '"sonarr"' || fail "migration 0015 did not bring back the category sonarr"
sab_test >/tmp/sabtest.out 2>&1 || { sab_debug; fail "Sonarr's test of SABnzbd after migration 0015"; }
bash /opt/sbox-pack/scripts/migrations/0015-sabnzbd-access.sh </dev/null >/tmp/mig15.out 2>&1 || { tail -n 20 /tmp/mig15.out; fail "migration 0015 (again)"; }
grep -q 'SABnzbd was ready for Sonarr and Prowlarr already' /tmp/mig15.out || { cat /tmp/mig15.out; fail "migration 0015 re-run"; }
cmp -s "${sab_conf}" /etc/nginx/apps/sabnzbd.conf || fail "SABnzbd ${sab_ver}: migration 0015 installed the wrong nginx location"
# Migration 0038 puts the right location in place of the other one, and
# changes nothing on a re-run.
install -m 0644 "${sab_other}" /etc/nginx/apps/sabnzbd.conf
for run in 1 2; do
  bash /opt/sbox-pack/scripts/migrations/0038-sabnzbd-nginx-52.sh </dev/null >/tmp/mig38.out 2>&1 || { tail -n 20 /tmp/mig38.out; fail "migration 0038 (run ${run})"; }
  cmp -s "${sab_conf}" /etc/nginx/apps/sabnzbd.conf || fail "SABnzbd ${sab_ver}: migration 0038 (run ${run}) left the wrong nginx location"
done
[ ! -s /tmp/mig38.out ] || { cat /tmp/mig38.out; fail "migration 0038 re-run was not silent"; }
curl -s "http://127.0.0.1:65080/sabnzbd/api?mode=del_config&section=categories&keyword=prowlarr&output=json&apikey=${skey}" >/dev/null
bash /opt/sbox-pack/scripts/migrations/0017-sabnzbd-categories.sh </dev/null >/tmp/mig17.out 2>&1 || { tail -n 20 /tmp/mig17.out; fail "migration 0017"; }
sab_cats | grep -q '"prowlarr"' && sab_cats | grep -q '"sonarr"' || { sab_cats; fail "migration 0017 did not bring back the category prowlarr"; }
# Saved, not only in memory: SABnzbd writes sabnzbd.ini only when an option
# changed, and a category created with just a name changes none, so it was
# lost on the next restart (a fresh server's reboot). The old way again for
# sonarr, then migration 0021 must save it, and both must survive a restart.
sab_ini_cats() { awk '/^\[[^[]/ { c = ($0 == "[categories]") } c && /^ *\[\[/ { gsub(/[][ ]/, ""); print }' /home/seed/docker/sabnzbd/sabnzbd.ini | paste -sd' ' -; }
for c in sonarr prowlarr; do sab_ini_cats | tr ' ' '\n' | grep -qx "$c" || fail "category $c is not in sabnzbd.ini: $(sab_ini_cats)"; done
curl -s "http://127.0.0.1:65080/sabnzbd/api?mode=del_config&section=categories&keyword=sonarr&output=json&apikey=${skey}" >/dev/null
curl -s "http://127.0.0.1:65080/sabnzbd/api?mode=set_config&section=categories&keyword=sonarr&name=sonarr&output=json&apikey=${skey}" >/dev/null
sab_cats | grep -q '"sonarr"' || fail "SABnzbd did not take the category sonarr by name"
if sab_ini_cats | tr ' ' '\n' | grep -qx sonarr; then fail "SABnzbd saved a category created by name: the migration 0021 check no longer tests anything"; fi
bash /opt/sbox-pack/scripts/migrations/0021-sabnzbd-categories-saved.sh </dev/null >/tmp/mig21.out 2>&1 || { tail -n 20 /tmp/mig21.out; fail "migration 0021"; }
grep -q 'SABnzbd is ready for Sonarr and Prowlarr' /tmp/mig21.out || { cat /tmp/mig21.out; fail "migration 0021 did not save the category sonarr"; }
docker restart sabnzbd >/dev/null
for i in $(seq 60); do [ "$(code "http://127.0.0.1:65080/sabnzbd/api?mode=version")" = 200 ] && break; sleep 2; done
sab_cats | grep -q '"prowlarr"' && sab_cats | grep -q '"sonarr"' || { sab_cats; fail "the categories sonarr and prowlarr did not survive SABnzbd's restart"; }
bash /opt/sbox-pack/scripts/migrations/0021-sabnzbd-categories-saved.sh </dev/null >/tmp/mig21.out 2>&1 || { tail -n 20 /tmp/mig21.out; fail "migration 0021 (again)"; }
grep -q 'SABnzbd was ready for Sonarr and Prowlarr already' /tmp/mig21.out || { cat /tmp/mig21.out; fail "migration 0021 re-run"; }
# Folders under ~/usenet/sabnzbd, which Sonarr sees at the same path (the
# image's defaults are under /config, SABnzbd's alone). A server from
# before gets them from migration 0018 or, from sbox-pack's earlier
# ~/Downloads, 0047; a folder the user changed stays; downloads left in the
# old folder get a note.
sab_misc() { curl -s "http://127.0.0.1:65080/sabnzbd/api?mode=get_config&section=misc&output=json&apikey=${skey}" | python3 -c 'import json, sys; m = json.load(sys.stdin)["config"]["misc"]; print(m["download_dir"], m["complete_dir"], m["dirscan_dir"] or "-")'; }
sab_set() { curl -s "http://127.0.0.1:65080/sabnzbd/api?mode=set_config&section=misc&keyword=$1&value=$2&output=json&apikey=${skey}" >/dev/null; }
sab_new="/home/seed/usenet/sabnzbd/incomplete /home/seed/usenet/sabnzbd/complete /home/seed/usenet/sabnzbd/import"
[ "$(sab_misc)" = "${sab_new}" ] || fail "SABnzbd folders after the install: $(sab_misc)"
[ ! -e /home/seed/Downloads ] || fail "a fresh install made ~/Downloads"
[ "$(stat -c '%U' /home/seed/usenet/sabnzbd/import)" = seed ] && docker exec sonarr test -d /home/seed/usenet/sabnzbd/complete || fail "the watched folder is not seed's, or Sonarr cannot see SABnzbd's complete folder"
sab_set download_dir Downloads/incomplete; sab_set complete_dir /home/seed/mine; sab_set dirscan_dir ""
[ "$(sab_misc)" = "Downloads/incomplete /home/seed/mine -" ] || fail "could not set SABnzbd's old folders for the test: $(sab_misc)"
install -d -o seed -g seed /home/seed/docker/sabnzbd/Downloads/complete/Old.Show.S01E01
bash /opt/sbox-pack/scripts/migrations/0018-sabnzbd-folders.sh </dev/null >/tmp/mig18.out 2>&1 || { tail -n 20 /tmp/mig18.out; fail "migration 0018"; }
[ "$(sab_misc)" = "/home/seed/usenet/sabnzbd/incomplete /home/seed/mine /home/seed/usenet/sabnzbd/import" ] || fail "migration 0018: SABnzbd folders $(sab_misc)"
grep -q 'SABnzbd downloads that finished before are still in /home/seed/docker/sabnzbd/Downloads/complete' /home/seed/install_log.txt || { cat /tmp/mig18.out; fail "migration 0018: no note about the old downloads"; }
sab_set complete_dir /home/seed/usenet/sabnzbd/complete
rm -rf /home/seed/docker/sabnzbd/Downloads/complete/Old.Show.S01E01 /home/seed/mine
bash /opt/sbox-pack/scripts/migrations/0018-sabnzbd-folders.sh </dev/null >/tmp/mig18.out 2>&1 && grep -q 'SABnzbd was ready for Sonarr and Prowlarr already' /tmp/mig18.out || { cat /tmp/mig18.out; fail "migration 0018 re-run"; }
# Migration 0047 from ~/Downloads: the settings move, ~/Downloads stays as
# it is, with notes and the way back; a re-run changes nothing.
mig47() { SBOX_ROLLBACK_EXTRA=/tmp/rb47 bash /opt/sbox-pack/scripts/migrations/0047-sabnzbd-usenet-folders.sh </dev/null >/tmp/mig47.out 2>&1; }
notes=/home/seed/install_log.txt
for d in incomplete complete/Old.Show.S01E02 import; do runuser -u seed -- mkdir -p "/home/seed/Downloads/${d}"; done
runuser -u seed -- touch /home/seed/Downloads/complete/Old.Show.S01E02/e.mkv /home/seed/Downloads/import/x.nzb.keep
for d in download_dir:incomplete complete_dir:complete dirscan_dir:import; do sab_set "${d%%:*}" "/home/seed/Downloads/${d#*:}"; done
[ "$(sab_misc)" = "/home/seed/Downloads/incomplete /home/seed/Downloads/complete /home/seed/Downloads/import" ] || fail "could not set SABnzbd's earlier folders for the test: $(sab_misc)"
# Files with their times; SABnzbd itself may touch the folders it is given.
dl_state() { find /home/seed/Downloads \( -type f -printf '%p %U %m %s %T@\n' \) -o -printf '%p %U %m\n' | sort; }
dl_state >/tmp/dl.before
mig47 || { tail -n 20 /tmp/mig47.out; fail "migration 0047"; }
[ "$(sab_misc)" = "${sab_new}" ] || fail "migration 0047: SABnzbd folders $(sab_misc)"
dl_state | diff /tmp/dl.before - || fail "migration 0047 touched ~/Downloads"
grep -q 'finished before are still in ~/Downloads/complete' "${notes}" && grep -q 'If you sync or drop files into ~/Downloads/import' "${notes}" || { cat /tmp/mig47.out; fail "migration 0047: notes"; }
grep -q '^Undo 0047' /tmp/rb47 && grep -q '/home/seed/Downloads/incomplete' /tmp/rb47 || fail "migration 0047: no rollback steps"
sab_set complete_dir /home/seed/mine
mig47 && grep -q 'SABnzbd was ready for Sonarr and Prowlarr already' /tmp/mig47.out || { cat /tmp/mig47.out; fail "migration 0047 re-run"; }
[ "$(sab_misc | cut -d' ' -f2)" = /home/seed/mine ] || fail "migration 0047 changed the user's folder: $(sab_misc)"
sab_set complete_dir /home/seed/usenet/sabnzbd/complete
rm -rf /home/seed/Downloads /home/seed/mine /tmp/rb47
mig47 && ! grep -q 'Downloads/' /tmp/mig47.out && [ ! -e /home/seed/Downloads ] || { cat /tmp/mig47.out; fail "migration 0047 without ~/Downloads"; }
python3 /tmp/arrtest.py http://127.0.0.1:8989/sonarr/api/v3 "${key}" downloadclient QBittorrent host=qbittorrent port=10767 username=seed password=@stdin tvCategory=tv-sonarr </root/pw >/tmp/qbtest.out 2>&1 ||
  { cat /tmp/qbtest.out; fail "Sonarr's test of qBittorrent with the guide's values"; }
pkey=$(sed -n 's|.*<ApiKey>\(.*\)</ApiKey>.*|\1|p' /home/seed/docker/prowlarr/config.xml)
python3 /tmp/arrtest.py http://127.0.0.1:9696/prowlarr/api/v1 "${pkey}" downloadclient Sabnzbd host=sabnzbd port=8080 apiKey="${skey}" category=prowlarr >/tmp/pwsab.out 2>&1 ||
  { cat /tmp/pwsab.out; fail "Prowlarr's test of SABnzbd with the guide's values"; }
python3 /tmp/arrtest.py http://127.0.0.1:9696/prowlarr/api/v1 "${pkey}" downloadclient QBittorrent host=qbittorrent port=10767 username=seed password=@stdin category=prowlarr </root/pw >/tmp/pwqb.out 2>&1 ||
  { cat /tmp/pwqb.out; fail "Prowlarr's test of qBittorrent with the guide's values"; }
python3 /tmp/arrtest.py http://127.0.0.1:9696/prowlarr/api/v1 "${pkey}" applications Sonarr syncLevel=fullSync prowlarrUrl=http://prowlarr:9696/prowlarr baseUrl=http://sonarr:8989/sonarr apiKey="${key}" >/tmp/pwtest.out 2>&1 ||
  { cat /tmp/pwtest.out; fail "Prowlarr's test of Sonarr with the guide's values"; }
g=/home/seed/step_by_step_guide.txt
[ "$(stat -c '%U %a' "${g}")" = "seed 600" ] || fail "guide: $(stat -c '%U %a' "${g}")"
for want in "Prowlarr Server:  http://prowlarr:9696/prowlarr" "Sonarr Server:    http://sonarr:8989/sonarr" \
  "Category:         sonarr (sbox-pack created" "Default Category: prowlarr" "Port:             10767" "Username:         seed"; do
  grep -qF "${want}" "${g}" || { cat "${g}"; fail "guide misses: ${want}"; }
done
if grep -qF -e "${key}" -e "${skey}" -e "${pkey}" "${g}" || grep -qF -f /root/pw "${g}"; then fail "a key or the password is in the guide"; fi
# qui connects to qBittorrent with qBittorrent's API key, as the guide says:
# make the key (the WebUI's Generate icon calls app/rotateAPIKey), print it
# with the guide's own command as seed, and let qui add and test the instance.
qkey=$(curl -s -X POST http://127.0.0.1:10767/api/v2/app/rotateAPIKey | python3 -c 'import json, sys; print(json.load(sys.stdin)["apiKey"])') &&
  [[ "${qkey}" == qbt_* ]] || fail "qBittorrent made no API key"
qcmd=$(grep -m1 "^  sed -n 's/^APIKey=" "${g}" | sed 's/^  //')
[ -n "${qcmd}" ] || { cat "${g}"; fail "guide: no command that prints qBittorrent's API key"; }
for i in $(seq 30); do
  got=$(runuser -u seed -- bash -c "cd && ${qcmd}" 2>/dev/null) || true
  [ "${got}" = "${qkey}" ] && break
  sleep 1
done
[ "${got}" = "${qkey}" ] || fail "the guide's command prints '${got}', not qBittorrent's API key"
[ "$(docker exec prowlarr curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer ${qkey}" http://qbittorrent:10767/api/v2/app/version)" = 200 ] ||
  fail "qBittorrent refuses its API key from another container"
qui_oidc "${pw}" || fail "qui: sign-in before adding the instance"
qid=$(python3 -c 'import json, sys; print(json.dumps({"name": "qBittorrent", "host": "http://qbittorrent:10767", "apiKey": sys.argv[1]}))' "${qkey}" |
  qui_api instances -X POST -H 'Content-Type: application/json' --data-binary @- |
  python3 -c 'import json, sys; print(json.load(sys.stdin)["id"])') || fail "qui did not add the qBittorrent instance with the API key"
qui_connected() {
  local i
  for i in $(seq 20); do
    qt=$(qui_api "instances/${qid}/test" -X POST) || true
    python3 -c 'import json, sys; sys.exit(0 if json.loads(sys.argv[1]).get("connected") else 1)' "${qt}" 2>/dev/null && return 0
    sleep 2
  done
  return 1
}
qui_connected || fail "qui cannot reach qBittorrent with the guide's values (API key): ${qt}"
grep -qF "Authentication:   API key" "${g}" && ! grep -qF -e "${qkey}" "${g}" || fail "guide: qui step without the API key, or with the key itself"
[ "$(grep -c 'step_by_step_guide.txt (kept up to date' /home/seed/install_log.txt)" = 1 ] || fail "the guide note should be written once"
ok "SABnzbd through nginx despite a public X-Forwarded-For; guide values work: Sonarr tests SABnzbd (sabnzbd:8080, category sonarr; after the install and after migrations 0015/0017, which keep the other names and restore the categories; migration 0021 saves a category SABnzbd held in memory only, and both survive a restart) and qBittorrent, Prowlarr tests SABnzbd and qBittorrent (category prowlarr) and Sonarr; qui reaches qBittorrent with its API key (printed by the guide's command); SABnzbd's folders under ~/usenet/sabnzbd (migrations 0018 and 0047 move only defaults, note old downloads, leave ~/Downloads alone); guide 0600, no keys, noted once"

# qui's own keys, for other programs: an API key (X-API-Key) and a client key
# (the /qui/proxy/<key> address, a qBittorrent for Sonarr) work from another
# container without the OpenID sign-in; a wrong key does not.
( umask 077
  qui_api api-keys -X POST -H 'Content-Type: application/json' -d '{"name":"t","permissions":[{"area":"instances","level":"read"}]}' | python3 -I -c 'import json, sys; print(json.load(sys.stdin)["key"])' >/root/quikey
  qui_api client-api-keys -X POST -H 'Content-Type: application/json' -d "{\"clientName\":\"sonarr\",\"instanceId\":${qid}}" | python3 -I -c 'import json, sys; print(json.load(sys.stdin)["proxyUrl"])' >/root/quiproxy )
[ -s /root/quikey ] && [ -s /root/quiproxy ] || fail "qui made no API key or client key"
qui_keys() {
  local got
  got=$(docker exec sonarr curl -s -H "X-API-Key: $(cat /root/quikey)" http://qui:7476/qui/api/instances | python3 -I -c 'import json, sys; print(" ".join(i["name"] for i in json.load(sys.stdin)))') || true
  [ "${got}" = qBittorrent ] || fail "$1: qui's API key from another container lists: ${got}"
  [ "$(docker exec sonarr curl -s -o /dev/null -w '%{http_code}' -H 'X-API-Key: wrong' http://qui:7476/qui/api/instances)" = 401 ] || fail "$1: qui takes a wrong API key"
  got=$(docker exec sonarr curl -s -o /dev/null -w '%{http_code}' "http://qui:7476$(cat /root/quiproxy)/api/v2/app/version")
  [ "${got}" = 200 ] || fail "$1: qui's client key from another container: ${got}"
}
qui_keys "OpenID sign-in on"
# Migration 0049 on a server from before: qui with a local account of the
# master (password = the master password), no OpenID settings, and the instance
# and keys from above in qui.db. They stay, the sign-in goes through Authelia,
# and the old password opens nothing any more. A stopped qui stays stopped.
qui_compose() { runuser -u seed -- docker compose -f /home/seed/docker/docker-compose.yml --env-file /home/seed/docker/.env "$@"; }
docker stop qui >/dev/null
rm /home/seed/docker/qui/oidc.env /home/seed/docker/qui/ca-bundle.pem
printf '%s\n%s\n' "${pw}" "${pw}" | qui_compose run --rm --no-deps -T qui create-user --config-dir /config --username seed >/tmp/quiold.out 2>&1 || { cat /tmp/quiold.out; fail "could not make qui's old local account"; }
python3 -I - /home/seed/docker/docker-compose.yml <<'PY' || fail "could not take the OpenID lines out of qui's service"
import re, sys
text = open(sys.argv[1]).read()
new = re.sub(r"    env_file:\n      - path: \./qui/oidc\.env\n        required: false\n    extra_hosts:\n.*\n", "", text)
assert new != text
open(sys.argv[1], "w").write(new)
PY
sed -i '/^SBOX_AUTHELIA_HOST=/d' /home/seed/docker/.env
qui_compose up -d --no-deps --force-recreate qui >/dev/null 2>&1
for i in $(seq 60); do [ "$(code http://127.0.0.1:10334/health)" = 200 ] && break; sleep 1; done
[ "$(qui_login "${pw}")" = 200 ] && [ "$(code http://127.0.0.1:10334/qui/api/auth/oidc/config)" = 404 ] || fail "test setup: qui is not as before migration 0049"
qui_keys "before migration 0049"
mig49() { SBOX_ROLLBACK_EXTRA=/tmp/rb49 bash /opt/sbox-pack/scripts/migrations/0049-qui-oidc.sh </dev/null >/tmp/mig49.out 2>&1 || { tail -n 30 /tmp/mig49.out; fail "migration 0049 ($1)"; }; }
mig49 "running"
check_access
[ "$(qui_login "${pw}")" = 401 ] || fail "migration 0049: qui's old local password was not replaced: $(qui_login "${pw}")"
qui_keys "after migration 0049"
qui_oidc "${pw}" && qui_connected || fail "migration 0049: qui lost its qBittorrent instance: ${qt}"
grep -q '^Undo 0049' /tmp/rb49 && grep -q 'sudo sbox install qui --reinstall' /tmp/rb49 || fail "migration 0049: no rollback steps"
docker stop qui >/dev/null
rm /home/seed/docker/qui/ca-bundle.pem
mig49 "stopped"
[ "$(docker inspect -f '{{.State.Running}}' qui)" = false ] && grep -q 'qui is stopped and stays stopped' /tmp/mig49.out && [ -s /home/seed/docker/qui/ca-bundle.pem ] || { cat /tmp/mig49.out; fail "migration 0049 on a stopped qui"; }
docker start qui >/dev/null
wait_apps
check_access
qui_keys "after migration 0049 on a stopped qui"
# sbox update's hook writes the files again and leaves the container alone;
# sbox logins qui needs no master password.
rm /home/seed/docker/qui/ca-bundle.pem
qui_started=$(docker inspect -f '{{.State.StartedAt}}' qui)
bash /opt/sbox-pack/scripts/update/qui.sh </dev/null >/tmp/quihook.out 2>&1 && [ -s /home/seed/docker/qui/ca-bundle.pem ] && [ "$(docker inspect -f '{{.State.StartedAt}}' qui)" = "${qui_started}" ] || { cat /tmp/quihook.out; fail "qui's update hook"; }
env -u SBOX_MASTER_PASSWORD_FILE sbox logins qui </dev/null >/tmp/quilogins.out 2>&1 || { tail -n 20 /tmp/quilogins.out; fail "sbox logins qui without the master password"; }
qui_keys "after sbox logins qui"
rm -f /tmp/rb49 /tmp/mig49.out /tmp/quiold.out
ok "qui: API key and client key work from another container; migration 0049 turns a qui with a local account over to Authelia and keeps its instance and keys (the old password is refused, idempotent, a stopped qui stays stopped); update hook, sbox logins qui without the master password"

# NZBGet next to SABnzbd: installed ready (no login of its own, folders
# under ~/usenet/nzbget, categories, the extensions Completion and
# ExtendedUnpacker downloaded from GitHub and enabled); Sonarr's and Prowlarr's own Test pass
# with the guide's values; nginx asks for the web login; sbox logins changes
# nothing and does not restart it.
sbox install nzbget >/tmp/nzb.out 2>&1 || { tail -n 30 /tmp/nzb.out; fail "sbox install nzbget"; }
nzb() { curl -s "http://127.0.0.1:6789/jsonrpc/$1"; }
for i in $(seq 60); do nzb version | grep -q result && break; sleep 1; done
nzb config | python3 -c '
import json, sys
c = {o["Name"]: o["Value"] for o in json.load(sys.stdin)["result"]}
want = {"DestDir": "complete", "InterDir": "incomplete", "NzbDir": "import"}
bad = {k: c[k] for k, v in want.items() if c[k] != "/home/seed/usenet/nzbget/" + v}
cats = {v for k, v in c.items() if k.startswith("Category") and k.endswith(".Name")}
ext = c["Extensions"] != "Completion, ExtendedUnpacker" or "ExtendedUnpacker:UnrarArgs" not in c or "Completion:AgeLimit" not in c
sys.exit(f"{bad} {cats} {c['Extensions']!r}" if bad or ext or not {"sonarr", "prowlarr", "Movies"} <= cats or c["ControlPassword"] or c["ControlUsername"] else 0)' >/tmp/nzbconf.out 2>&1 ||
  { cat /tmp/nzbconf.out; tail -n 20 /tmp/nzb.out; fail "NZBGet's settings after the install"; }
for e in Completion ExtendedUnpacker; do
  [ "$(stat -c '%U' "/home/seed/docker/nzbget/scripts/${e}/main.py")" = seed ] || fail "NZBGet's extension ${e} is missing or not seed's"
done
nzb status | grep -q '"DownloadPaused" : false' || { nzb status; fail "NZBGet is paused (an error in its settings?)"; }
[ "$(stat -c '%U' /home/seed/usenet/nzbget/import /home/seed/docker/nzbget/nzbget.conf | sort -u)" = seed ] && docker exec sonarr test -d /home/seed/usenet/nzbget/complete || fail "NZBGet's folders or settings are not seed's, or Sonarr cannot see them"
python3 /tmp/arrtest.py http://127.0.0.1:8989/sonarr/api/v3 "${key}" downloadclient Nzbget host=nzbget port=6789 username= password= tvCategory=sonarr >/tmp/nzbtest.out 2>&1 ||
  { cat /tmp/nzbtest.out; fail "Sonarr's test of NZBGet with the guide's values"; }
python3 /tmp/arrtest.py http://127.0.0.1:9696/prowlarr/api/v1 "${pkey}" downloadclient Nzbget host=nzbget port=6789 username= password= category=prowlarr >/tmp/nzbtest.out 2>&1 ||
  { cat /tmp/nzbtest.out; fail "Prowlarr's test of NZBGet with the guide's values"; }
grep -qF "Host:             nzbget" "${g}" || fail "guide: no NZBGet values"
sg_oidc "${pw}" || fail "Authelia login for the NZBGet check"
got=$(sg_curl -b /tmp/sgcj -o /tmp/nzbpage -w '%{http_code}' "https://${sg_ahost}/nzbget/")
[ "${got}" = 200 ] && grep -qi '<title>NZBGet' /tmp/nzbpage || { head -c 300 /tmp/nzbpage; fail "NZBGet through nginx: ${got}"; }
got=$(sg_curl -o /dev/null -w '%{http_code}' "https://${sg_ahost}/nzbget/")
[ "${got}" = 302 ] || fail "NZBGet through nginx without the web login: ${got}"
nzb_started=$(docker inspect -f '{{.State.StartedAt}}' nzbget)
sbox logins nzbget </dev/null >/tmp/nzb.out 2>&1 && [ "$(docker inspect -f '{{.State.StartedAt}}' nzbget)" = "${nzb_started}" ] || { cat /tmp/nzb.out; fail "sbox logins nzbget failed or restarted a set-up NZBGet"; }
sbox remove nzbget </dev/null >/tmp/nzb.out 2>&1 || { tail -n 20 /tmp/nzb.out; fail "sbox remove nzbget"; }
[ -f /home/seed/docker/nzbget/nzbget.conf ] && [ -d /home/seed/usenet/nzbget/complete ] && [ ! -e /etc/nginx/apps/nzbget.conf ] && [ ! -e /etc/nginx/apps/nzbget-redirect.conf ] && ! docker inspect nzbget >/dev/null 2>&1 || fail "sbox remove nzbget: something left or lost"
ok "NZBGet next to SABnzbd: no login of its own, folders under ~/usenet/nzbget, categories; Sonarr and Prowlarr test it with the guide's values; behind the web login at /nzbget/; sbox logins leaves it running; remove keeps config and downloads"

SBOX_MASTER_PASSWORD_FILE=/root/badpw sbox logins >/tmp/bad.out 2>&1 && fail "sbox logins took a wrong master password"
grep -q 'that is not the master password' /tmp/bad.out || { cat /tmp/bad.out; fail "no wrong-password message"; }
# The user changes Syncthing's first-setup settings: sbox logins keeps them.
docker stop syncthing >/dev/null
sed -i -e 's|<insecureAdminAccess>true<|<insecureAdminAccess>false<|' -e 's|path="/home/seed/sync"|path="/home/seed/mine"|' "${st}"
docker start syncthing >/dev/null
sbox logins >/tmp/logins.out 2>&1 || { tail -n 30 /tmp/logins.out; fail "sbox logins"; }
grep -q '<insecureAdminAccess>false</insecureAdminAccess>' "${st}" || fail "sbox logins changed the user's insecureAdminAccess"
grep -q 'path="/home/seed/mine"' "${st}" || fail "sbox logins changed the user's default folder path"
# sbox update's hook keeps them while adjusted.txt exists; without it, it
# sets the initial settings again (the reset) and writes the file back.
grep -q 'delete this file' /home/seed/docker/syncthing/adjusted.txt || fail "no adjusted.txt after the first setup"
[ "$(stat -c %U /home/seed/docker/syncthing/adjusted.txt)" = seed ] || fail "adjusted.txt is not seed's"
sbox update syncthing >/tmp/sthook.out 2>&1 || { tail -n 20 /tmp/sthook.out; fail "sbox update syncthing"; }
grep -q '<insecureAdminAccess>false</insecureAdminAccess>' "${st}" && grep -q 'path="/home/seed/mine"' "${st}" || fail "the update hook changed the user's Syncthing settings"
rm /home/seed/docker/syncthing/adjusted.txt
sbox update syncthing >/tmp/sthook.out 2>&1 || { tail -n 20 /tmp/sthook.out; fail "sbox update syncthing (reset)"; }
grep -q '<insecureAdminAccess>true</insecureAdminAccess>' "${st}" && grep -q 'path="/home/seed/sync"' "${st}" || fail "deleting adjusted.txt did not reset Syncthing's settings"
[ -f /home/seed/docker/syncthing/adjusted.txt ] || fail "adjusted.txt not written again after the reset"
# A stopped Syncthing: the hook neither waits nor starts it.
docker stop syncthing >/dev/null
rm /home/seed/docker/syncthing/adjusted.txt
SECONDS=0
sbox update syncthing >/tmp/sthook.out 2>&1 || { tail -n 20 /tmp/sthook.out; fail "sbox update syncthing (stopped)"; }
[ "${SECONDS}" -lt 60 ] && grep -q 'Syncthing is stopped' /tmp/sthook.out || { tail -n 20 /tmp/sthook.out; fail "the hook waited for a stopped Syncthing (${SECONDS} s)"; }
[ "$(docker inspect -f '{{.State.Running}}' syncthing)" = false ] && [ ! -e /home/seed/docker/syncthing/adjusted.txt ] || fail "the hook started a stopped Syncthing or wrote adjusted.txt"
# ~/docker/syncthing deleted (with the container stopped): set up fresh.
rm -rf /home/seed/docker/syncthing
sbox update syncthing >/tmp/sthook.out 2>&1 || { tail -n 20 /tmp/sthook.out; fail "sbox update syncthing (folder deleted)"; }
[ "$(docker inspect -f '{{.State.Running}}' syncthing)" = true ] && [ "$(stat -c %U /home/seed/docker/syncthing)" = seed ] && [ -f /home/seed/docker/syncthing/adjusted.txt ] ||
  { tail -n 20 /tmp/sthook.out; fail "a deleted ~/docker/syncthing was not set up fresh"; }
grep -q '<insecureAdminAccess>true</insecureAdminAccess>' "${st}" && ! grep -q '<user>\|<password>' "${st}" || fail "the fresh Syncthing lacks the initial settings or single sign-on"
grep -q 'Done: prowlarr qbittorrent qui sftpgo sonarr syncthing\.' /tmp/logins.out || { tail -n 5 /tmp/logins.out; fail "sbox logins summary"; }
wait_apps
check_access
# Migration 0005 on a server from before: back to Forms for Sonarr, then the migration.
sed -i 's|<AuthenticationMethod>External</AuthenticationMethod>|<AuthenticationMethod>Forms</AuthenticationMethod>|' /home/seed/docker/sonarr/config.xml
docker restart sonarr >/dev/null && wait_apps
bash /opt/sbox-pack/scripts/migrations/0005-single-sign-on.sh </dev/null >/tmp/mig.out 2>&1 || { tail -n 20 /tmp/mig.out; fail "migration 0005"; }
wait_apps
check_access
ok "sbox logins: refuses a wrong master password, re-applies on all six; migration 0005 brings a Forms Sonarr to single sign-on"
# IPv6 for the containers: this test container has no public IPv6, so the
# install chose "no". Switched to yes (migration 0014 = what sbox update
# runs), the network is re-created with IPv6 and every container, a stopped
# one stays stopped, the IPv4 gateway (qBittorrent's bypass) is still found
# and every login still works; back to no likewise.
grep -qx 'SBOX_DOCKER_IPV6=no' /etc/sbox-pack/sbox.conf || fail "the install did not decide SBOX_DOCKER_IPV6=no without IPv6: $(grep IPV6 /etc/sbox-pack/sbox.conf)"
[ "$(docker network inspect sbox_default -f '{{.EnableIPv6}}')" = false ] || fail "the network has IPv6 without SBOX_DOCKER_IPV6=yes"
v6switch() {
  SBOX_ROOT=/opt/sbox-pack bash -c "source /opt/sbox-pack/scripts/lib/common.sh; sbox_conf_set SBOX_DOCKER_IPV6 $1" || fail "sbox_conf_set"
  bash /opt/sbox-pack/scripts/migrations/0014-docker-ipv6.sh </dev/null >/tmp/v6.out 2>&1 || { tail -n 20 /tmp/v6.out; fail "migration 0014 (IPv6 $1)"; }
}
docker stop syncthing >/dev/null
v6switch yes
[ "$(docker network inspect sbox_default -f '{{.EnableIPv6}}')" = true ] && grep -q 'enable_ipv6: true' /home/seed/docker/docker-compose.yml || { tail -n 20 /tmp/v6.out; fail "the network did not get IPv6"; }
for n in sbox_default sbox_syncthing sbox_browser sbox_flaresolverr; do
  [ "$(docker network inspect "${n}" -f '{{.EnableIPv6}}')" = true ] || { tail -n 20 /tmp/v6.out; fail "${n} did not get IPv6"; }
done
[ -n "$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.GlobalIPv6Address}}{{end}}' sonarr)" ] || fail "sonarr has no IPv6 address"
[ "$(docker inspect -f '{{.State.Running}}' syncthing)" = false ] || fail "the IPv6 switch started a stopped app"
grep -q 'every container was restarted once' /tmp/v6.out || { cat /tmp/v6.out; fail "no note about the restart"; }
gw=$(SBOX_ROOT=/opt/sbox-pack bash -c 'source /opt/sbox-pack/scripts/lib/common.sh; sbox_docker_gateway') && [ -n "${gw##*:*}" ] || fail "sbox_docker_gateway with IPv6: ${gw:-none}"
grep -qx "AuthSubnetWhitelist=${gw}/32" /home/seed/docker/qbittorrent/qBittorrent/qBittorrent.conf || fail "qBittorrent's bypass is not ${gw}/32: $(grep AuthSubnetWhitelist= /home/seed/docker/qbittorrent/qBittorrent/qBittorrent.conf)"
bash /opt/sbox-pack/scripts/migrations/0014-docker-ipv6.sh </dev/null >/tmp/v6.out 2>&1 && ! grep -q 'The Docker networks change' /tmp/v6.out || { cat /tmp/v6.out; fail "a second run switched again"; }
docker start syncthing >/dev/null
wait_apps
check_access
v6switch no
[ "$(docker network inspect sbox_default -f '{{.EnableIPv6}}')" = false ] && ! grep -q 'enable_ipv6' /home/seed/docker/docker-compose.yml || fail "IPv6 did not switch off"
for n in sbox_default sbox_syncthing sbox_browser sbox_flaresolverr; do
  [ "$(docker network inspect "${n}" -f '{{.EnableIPv6}}')" = false ] || fail "${n} kept IPv6"
done
wait_apps
check_access
ok "IPv6: off without a public address; SBOX_DOCKER_IPV6=yes re-creates the network with IPv6 (stopped apps stay stopped, IPv4 gateway and qBittorrent bypass kept, logins work), a re-run changes nothing, no switches it off"

# Named bridges (migration 0055): a server from before has networks without a
# bridge name (br-<12 hex>). It gets br-<network>; a stopped app stays stopped.
bridge() { docker network inspect "sbox_$1" -f '{{index .Options "com.docker.network.bridge.name"}}'; }
nets4="default syncthing browser flaresolverr"
for n in ${nets4}; do [ "$(bridge "$n")" = "br-$n" ] || fail "sbox_$n is not on br-$n: $(bridge "$n")"; done
sed -i '/^    driver_opts:$/,+1d' /home/seed/docker/docker-compose.yml
(cd /home/seed/docker && su seed -s /bin/sh -c 'docker compose up --no-start --force-recreate && docker compose start') >/tmp/br.out 2>&1 || { tail -n 20 /tmp/br.out; fail "set up networks without bridge names"; }
for n in ${nets4}; do [[ "$(bridge "$n")" != br-* ]] || fail "test setup: sbox_$n still has a bridge name"; done
docker stop syncthing >/dev/null
rm -f /tmp/rb55
SBOX_ROLLBACK_EXTRA=/tmp/rb55 bash /opt/sbox-pack/scripts/migrations/0055-docker-bridge-names.sh </dev/null >/tmp/br.out 2>&1 || { tail -n 20 /tmp/br.out; fail "migration 0055"; }
for n in ${nets4}; do [ "$(bridge "$n")" = "br-$n" ] && [ -e "/sys/class/net/br-$n" ] || { tail -n 20 /tmp/br.out; fail "sbox_$n did not get br-$n"; }; done
[ "$(docker inspect -f '{{.State.Running}}' syncthing)" = false ] || fail "migration 0055 started a stopped app"
grep -q 'migrations/0055-docker-bridge-names.sh' /tmp/rb55 || fail "migration 0055's undo steps: $(cat /tmp/rb55 2>&1)"
bash /opt/sbox-pack/scripts/migrations/0055-docker-bridge-names.sh </dev/null >/tmp/br.out 2>&1 && ! grep -q 'The Docker networks change' /tmp/br.out || { cat /tmp/br.out; fail "migration 0055 is not idempotent"; }
docker start syncthing >/dev/null
wait_apps
check_access
ok "Docker bridges: br-<network>; migration 0055 renames an older server's br-<12 hex> ones, stopped apps stay stopped, logins work, a re-run changes nothing"

# Docker update, one app at a time: only an app with a new image is stopped,
# saved as ~/backup/docker/<app>-before-update.7z and started on the new
# image; the others keep running. Sonarr gets a "new image" by retagging.
started() { docker inspect -f '{{.State.StartedAt}}' "$1"; }
upd() { bash -c 'source /opt/sbox-pack/scripts/lib/common.sh; sbox_docker_update_apps' >/tmp/upd.out 2>&1 || { tail -n 20 /tmp/upd.out; fail "sbox_docker_update_apps"; }; }
for a in sonarr prowlarr qbittorrent; do eval "before_${a}=\$(started ${a})"; done
upd
grep -q 'No Docker app has a new image' /tmp/upd.out || { cat /tmp/upd.out; fail "an update without new images did something"; }
[ "$(started sonarr)" = "${before_sonarr}" ] && [ ! -e /home/seed/backup/docker ] || fail "an app was restarted or saved without a new image"
orig=$(docker image inspect -f '{{.Id}}' lscr.io/linuxserver/sonarr:latest)
docker tag lscr.io/linuxserver/prowlarr:latest lscr.io/linuxserver/sonarr:latest
upd
grep -q 'sonarr: new image' /tmp/upd.out || { cat /tmp/upd.out; fail "the new sonarr image was not seen"; }
[ "$(docker inspect -f '{{.Image}}' sonarr)" = "$(docker image inspect -f '{{.Id}}' lscr.io/linuxserver/sonarr:latest)" ] || fail "sonarr does not run the new image"
[ "$(started prowlarr)" = "${before_prowlarr}" ] && [ "$(started qbittorrent)" = "${before_qbittorrent}" ] || fail "an app without a new image was restarted"
b=/home/seed/backup/docker/sonarr-before-update.7z
[ "$(stat -c '%a %U' "$b" /home/seed/backup/docker | paste -sd,)" = "600 seed,700 seed" ] || fail "backup owner/mode: $(stat -c '%a %U %n' "$b" /home/seed/backup/docker)"
[ "$(ls -A /home/seed/backup/docker)" = "sonarr-before-update.7z" ] || fail "other backups were made: $(ls -A /home/seed/backup/docker)"
7z t "$b" >/dev/null && 7z l "$b" | grep -q 'docker/sonarr/config.xml' || fail "the sonarr backup is broken or incomplete"
if 7z l "$b" | grep -q 'docker/prowlarr/'; then fail "the sonarr backup holds other apps"; fi
docker tag "${orig}" lscr.io/linuxserver/sonarr:latest
upd
[ "$(docker inspect -f '{{.Image}}' sonarr)" = "${orig}" ] || fail "sonarr is not back on its image"
ok "Docker update per app: nothing stopped without a new image; only sonarr stopped, saved (one 7z, seed, 0600, tests clean) and started on its new image, prowlarr and qbittorrent kept running"

# SABnzbd's nginx location after a Docker update without a new image (the
# container may have been updated by hand): the other template is switched
# to the one for its version, a hand-edited file is kept.
install -m 0644 "${sab_other}" /etc/nginx/apps/sabnzbd.conf
upd
cmp -s "${sab_conf}" /etc/nginx/apps/sabnzbd.conf || { cat /tmp/upd.out; fail "SABnzbd ${sab_ver}: the Docker update did not switch an unedited nginx location"; }
{ cat "${sab_other}"; printf '# my own line\n'; } >/tmp/sab-edited.conf
install -m 0644 /tmp/sab-edited.conf /etc/nginx/apps/sabnzbd.conf
upd
cmp -s /tmp/sab-edited.conf /etc/nginx/apps/sabnzbd.conf && grep -q 'changed by hand' /tmp/upd.out || { cat /tmp/upd.out; fail "the Docker update replaced a hand-edited SABnzbd nginx location"; }
install -m 0644 "${sab_conf}" /etc/nginx/apps/sabnzbd.conf && nginx -s reload
ok "SABnzbd ${sab_ver}: nginx location for its version (install, migrations 0015 and 0038, Docker update), hand edit kept"

# The image check before the pull: digests compared with the image servers,
# and only images with a new digest are pulled. Sonarr gets an "old" image
# by retagging; the real one comes back from lscr.io. (Should lscr.io publish
# a new sonarr during the test, that is a new image too: the checks below
# compare with whatever sonarr:latest is afterwards.)
states() { bash -c 'source /opt/sbox-pack/scripts/lib/common.sh; sbox_docker_image_states "$@"' states "$@"; }
states >/tmp/states.out 2>&1
for a in sonarr prowlarr qbittorrent qui sftpgo syncthing; do
  grep -Eq "^${a} [^ ]+ same$" /tmp/states.out || { cat /tmp/states.out; fail "image check: ${a} is not up to date right after its pull"; }
done
for a in sonarr prowlarr qbittorrent; do eval "before_${a}=\$(started ${a})"; done
SECONDS=0
bash /opt/sbox-pack/scripts/update-docker.sh </dev/null >/tmp/nopull.out 2>&1 || { tail -n 20 /tmp/nopull.out; fail "update-docker.sh with nothing new"; }
grep -q 'nothing to download' /tmp/nopull.out && ! grep -q 'docker compose pull' /tmp/nopull.out || { cat /tmp/nopull.out; fail "update-docker.sh pulled although no image has an update"; }
[ "$(started sonarr)" = "${before_sonarr}" ] && [ "$(started prowlarr)" = "${before_prowlarr}" ] || fail "an app was restarted without a new image"
nopull_s=${SECONDS}
# Sonarr on an "old" image: the prowlarr image under sonarr's name, put in
# place by the per-app update.
docker tag lscr.io/linuxserver/prowlarr:latest lscr.io/linuxserver/sonarr:latest
upd
[ "$(states sonarr prowlarr | paste -sd,)" = "prowlarr lscr.io/linuxserver/prowlarr:latest same,sonarr lscr.io/linuxserver/sonarr:latest new" ] || { states sonarr prowlarr; fail "image check: the retagged sonarr is not new, or the names were not filtered"; }
sbox update --check >/tmp/ucheck.out 2>&1 || { cat /tmp/ucheck.out; fail "sbox update --check"; }
grep -Eq '^  sonarr +lscr.io/linuxserver/sonarr:latest +UPDATE available$' /tmp/ucheck.out &&
  grep -Eq '^  prowlarr +[^ ]+ +up to date$' /tmp/ucheck.out && grep -q 'only one: sudo sbox update sonarr' /tmp/ucheck.out ||
  { cat /tmp/ucheck.out; fail "sbox update --check does not list sonarr's new image"; }
[ "$(docker image inspect -f '{{.Id}}' lscr.io/linuxserver/sonarr:latest)" = "$(docker image inspect -f '{{.Id}}' lscr.io/linuxserver/prowlarr:latest)" ] || fail "sbox update --check downloaded an image"
sbox update sonarr >/tmp/usonarr.out 2>&1 || { tail -n 30 /tmp/usonarr.out; fail "sbox update sonarr"; }
grep -q 'docker compose pull sonarr (as seed' /tmp/usonarr.out && grep -q 'sonarr: new image' /tmp/usonarr.out ||
  { cat /tmp/usonarr.out; fail "sbox update sonarr did not pull and switch only sonarr"; }
if grep -q 'up -d --remove-orphans' /tmp/usonarr.out; then fail "sbox update sonarr touched the whole project"; fi
[ "$(docker inspect -f '{{.Image}}' sonarr)" = "$(docker image inspect -f '{{.Id}}' lscr.io/linuxserver/sonarr:latest)" ] &&
  [ "$(docker image inspect -f '{{.Id}}' lscr.io/linuxserver/sonarr:latest)" != "$(docker image inspect -f '{{.Id}}' lscr.io/linuxserver/prowlarr:latest)" ] || fail "sonarr does not run the image pulled back from lscr.io"
[ "$(started prowlarr)" = "${before_prowlarr}" ] && [ "$(started qbittorrent)" = "${before_qbittorrent}" ] || fail "sbox update sonarr restarted another app"
# Only Docker apps (and rclone); a stopped app stays stopped without a new image.
sbox update nginx >/tmp/unginx.out 2>&1 && fail "sbox update nginx was accepted"
grep -q 'no update of its own' /tmp/unginx.out || { cat /tmp/unginx.out; fail "sbox update nginx: no clear refusal"; }
docker stop prowlarr >/dev/null
sbox update prowlarr >/tmp/uprowlarr.out 2>&1 || { tail -n 20 /tmp/uprowlarr.out; fail "sbox update prowlarr (stopped)"; }
[ "$(docker inspect -f '{{.State.Running}}' prowlarr)" = false ] || { cat /tmp/uprowlarr.out; fail "sbox update prowlarr started a stopped prowlarr"; }
upd
[ "$(docker inspect -f '{{.State.Running}}' prowlarr)" = false ] && [ "$(docker inspect -f '{{.State.Running}}' sonarr)" = true ] || { cat /tmp/upd.out; fail "a full Docker update started a stopped prowlarr"; }
docker start prowlarr >/dev/null
wait_apps
ok "image check: nothing pulled when every image is current (update in ${nopull_s} s); sbox update --check lists only sonarr's new image and downloads nothing; sbox update sonarr pulls and switches only sonarr; a stopped app stays stopped, also in a full update; sbox update nginx refused"

# An image server refusing downloads (lscr.io: "error from registry:
# retry-after"): update-docker.sh tries again (SBOX_PULL_WAITS shortens the
# pauses), keeps every app running on the image it has, and ends with an
# error. The registries are made unreachable through /etc/hosts, which the
# dockerd in this container resolves with.
cp /etc/hosts /tmp/hosts.bak
printf '%s\n' '127.0.0.1 lscr.io ghcr.io pkg-containers.githubusercontent.com registry-1.docker.io index.docker.io auth.docker.io production.cloudflare.docker.com' >>/etc/hosts
for a in sonarr prowlarr qbittorrent; do eval "before_${a}=\$(started ${a})"; done
SBOX_PULL_WAITS="1 1" bash /opt/sbox-pack/scripts/update-docker.sh </dev/null >/tmp/pullfail.out 2>&1 && { tail -n 20 /tmp/pullfail.out; cp /tmp/hosts.bak /etc/hosts; fail "a refused pull ended without an error"; }
cp /tmp/hosts.bak /etc/hosts
[ "$(grep -c 'trying again in 1 s' /tmp/pullfail.out)" = 2 ] && grep -q 'pull --ignore-pull-failures' /tmp/pullfail.out &&
  grep -q 'not every Docker image could be downloaded' /tmp/pullfail.out || { tail -n 30 /tmp/pullfail.out; fail "refused pull: no retries or no clear error"; }
for a in sonarr prowlarr qbittorrent; do
  eval "b=\${before_${a}}"
  [ "$(started "${a}")" = "${b}" ] && [ "$(docker inspect -f '{{.State.Running}}' "${a}")" = true ] || fail "${a} was restarted or stopped by a refused pull"
done
ok "refused image downloads: two more tries, every app keeps running on its image, the run ends with a clear error"

# The dashboard's container buttons: what sbox-container@<action>-<app>.service
# runs (no systemd here, so the helper is called the way the unit calls it).
sc=/opt/sbox-pack/scripts/sbox-container
st() { docker inspect -f '{{.State.Status}}' "$1"; }
qid=$(docker inspect -f '{{.Id}}' qbittorrent)
bash "${sc}" --instance stop-sonarr >/tmp/sc.out 2>&1 || { cat /tmp/sc.out; fail "sbox-container stop-sonarr"; }
[ "$(st sonarr)" = exited ] && [ "$(st qbittorrent)" = running ] || fail "stop: sonarr $(st sonarr), qbittorrent $(st qbittorrent)"
grep -q 'docker compose stop sonarr (as seed' /tmp/sc.out || { cat /tmp/sc.out; fail "stop did not run docker compose as seed"; }
# The dashboard's status file follows right away, not with the next timer run.
python3 -c 'import json; c = {x["name"]: x["state"] for x in json.load(open("/run/sbox-pack/docker-status.json"))["containers"]}; assert c.get("sonarr") == "exited", c' \
  || fail "docker-status.json does not show sonarr stopped right after the button"
bash "${sc}" --instance start-sonarr >/tmp/sc.out 2>&1 && [ "$(st sonarr)" = running ] || { cat /tmp/sc.out; fail "start-sonarr"; }
bash "${sc}" --instance restart-qbittorrent >/tmp/sc.out 2>&1 && [ "$(st qbittorrent)" = running ] || { cat /tmp/sc.out; fail "restart-qbittorrent"; }
[ "$(docker inspect -f '{{.Id}}' qbittorrent)" = "${qid}" ] || fail "restart recreated the qbittorrent container"
for bad in "--instance kill-sonarr" "--instance stop-docker" "--instance stop-jellyfin" "--instance stop-nginx" \
  "--instance stop-../x" "--instance stop" "stop sonarr extra"; do
  # shellcheck disable=SC2086 # the cases are word lists on purpose
  if bash "${sc}" ${bad} >/tmp/sc.out 2>&1; then fail "sbox-container accepted: ${bad}"; fi
done
[ "$(st sonarr)" = running ] && ! docker inspect jellyfin >/dev/null 2>&1 || fail "a refused request changed something"
exec 8>/run/sbox-pack/update.lock && flock 8
if bash "${sc}" --instance stop-sonarr >/tmp/sc.out 2>&1; then fail "sbox-container ran during an sbox update"; fi
grep -q 'an sbox update is running' /tmp/sc.out || { cat /tmp/sc.out; fail "no update-lock message"; }
exec 8>&-
# The sudo rule for them, as the dashboard app writes it (exact lines, valid).
mkdir -p /var/lib/sbox-pack/installed && touch /var/lib/sbox-pack/installed/dashboard
SBOX_ROOT=/opt/sbox-pack bash -c 'source /opt/sbox-pack/scripts/lib/common.sh; sbox_dash_render_sudoers /tmp/sd; sbox_dash_render_config /tmp/dc.toml'
rm -f /var/lib/sbox-pack/installed/dashboard
for a in start stop restart; do
  for app in sonarr prowlarr qbittorrent qui syncthing sftpgo; do
    grep -q "/usr/bin/systemctl start sbox-container@${a}-${app}.service" /tmp/sd || fail "sudoers lacks ${a}-${app}"
  done
done
if grep -q 'sbox-container@[a-z]*-docker\|\*' /tmp/sd; then fail "sudoers names the docker app or a wildcard"; fi
if command -v visudo >/dev/null; then visudo -cf /tmp/sd >/dev/null || fail "the sudoers rule does not validate"; fi
grep -q '^name = "sonarr"' /tmp/dc.toml || fail "dashboard config lacks the sonarr container"
ok "container buttons: sbox-container starts, stops and restarts (without recreating) one installed app as seed, the status file follows at once; refuses other actions, apps and names, and runs not during an update; exact sudo lines"
# sudo sbox passwd <master> with the apps running: qBittorrent, SFTPGo
# and qui (through Authelia) take the new password, and the qBittorrent clients saved in
# Sonarr and Prowlarr (as the guide says) get it through their API, so their
# own test of the saved client passes. Afterwards /root/pw holds the new
# password for the rest of the test.
ARR_SAVE=1 python3 /tmp/arrtest.py http://127.0.0.1:8989/sonarr/api/v3 "${key}" downloadclient QBittorrent host=qbittorrent port=10767 username=seed password=@stdin tvCategory=tv-sonarr </root/pw >/tmp/save.out 2>&1 || { cat /tmp/save.out; fail "saving Sonarr's qBittorrent client"; }
ARR_SAVE=1 python3 /tmp/arrtest.py http://127.0.0.1:9696/prowlarr/api/v1 "${pkey}" downloadclient QBittorrent host=qbittorrent port=10767 username=seed password=@stdin category=prowlarr </root/pw >/tmp/save.out 2>&1 || { cat /tmp/save.out; fail "saving Prowlarr's qBittorrent client"; }
cat >/tmp/arrsaved.py <<'PY'
import json, sys, urllib.error, urllib.request
base, key = sys.argv[1:3]
def call(method, path, body=None):
    req = urllib.request.Request(base + path, method=method, data=None if body is None else json.dumps(body).encode(),
                                 headers={"X-Api-Key": key, "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=90) as r:
            return r.status, r.read().decode()
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode()
bad = 0
for client in json.loads(call("GET", "/downloadclient")[1]):
    code, body = call("POST", "/downloadclient/test", client)
    print(client["name"], code, body[:300])
    bad |= code not in (200, 204)
sys.exit(bad)
PY
( umask 077; printf 'n3w-%s\n' "$(head -c 18 /dev/urandom | base64 | tr -d '/+=')" >/root/newpw )
sbox passwd seed --password-stdin </root/newpw >/tmp/mp.out 2>&1 || { tail -n 30 /tmp/mp.out; fail "sbox passwd seed (apps running)"; }
for a in Sonarr Prowlarr; do
  grep -q "${a}: new password in its download clients: QBittorrent" /tmp/mp.out || { cat /tmp/mp.out; fail "${a}'s qBittorrent client did not get the new password"; }
done
if grep -rqsF -f /root/newpw /tmp/mp.out /var/log/sbox-pack /home/seed/install_log.txt /home/seed/docker/qbittorrent /home/seed/docker/sonarr/config.xml; then fail "the new master password was written in clear"; fi
cp /root/newpw /root/pw && rm -f /root/newpw
oldpw=${pw}
pw=$(cat /root/pw)
wait_apps
check_access
python3 /tmp/arrsaved.py http://127.0.0.1:8989/sonarr/api/v3 "${key}" >/tmp/saved.out 2>&1 && python3 /tmp/arrsaved.py http://127.0.0.1:9696/prowlarr/api/v1 "${pkey}" >>/tmp/saved.out 2>&1 ||
  { cat /tmp/saved.out; fail "a saved download client in Sonarr or Prowlarr fails with the new password"; }
! sg_oidc "${oldpw}" || fail "sftpgo: Authelia still takes the old password"
got=$(qui_login "${oldpw}")
[ "${got}" != 200 ] || fail "qui still takes the old password"
grep -q 'Change by hand: qui: its qBittorrent instance, only if it logs in with user and password' /home/seed/install_log.txt || fail "no qui note after sbox passwd"
ok "sbox passwd <master> with the apps running: qBittorrent takes the new password, SFTPGo's and qui's Authelia sign-in follows it (old one refused), Sonarr's and Prowlarr's saved qBittorrent clients pass their own test with it, nothing in clear"

# BBR (base app, migration 0016). This privileged test container has its
# own network namespace, so switching the value here leaves the host alone.
sysctl -q -w net.ipv4.tcp_congestion_control=cubic
bash /opt/sbox-pack/scripts/migrations/0016-tcp-bbr.sh </dev/null >/tmp/mig16.out 2>&1 || { tail -n 20 /tmp/mig16.out; fail "migration 0016"; }
[ "$(sysctl -n net.ipv4.tcp_congestion_control)" = bbr ] || { cat /tmp/mig16.out; fail "migration 0016 did not switch to bbr"; }
grep -qx 'net.ipv4.tcp_congestion_control = bbr' /etc/sysctl.d/60-sbox-tcp-bbr.conf || fail "no BBR sysctl file"
grep -q 'TCP congestion control is now BBR (was cubic)' /home/seed/install_log.txt || fail "no BBR note"
bash /opt/sbox-pack/scripts/migrations/0016-tcp-bbr.sh </dev/null >/tmp/mig16.out 2>&1 || { tail -n 20 /tmp/mig16.out; fail "migration 0016 (again)"; }
grep -q 'TCP congestion control is bbr already' /tmp/mig16.out || { cat /tmp/mig16.out; fail "migration 0016 re-run"; }
ok "BBR: migration 0016 installs the sysctl file and switches cubic to bbr with a note; a re-run says already"

# fq on a card with several send queues (sbox_qdisc_fq): the kernel's mq has
# handle 0:, whose queues tc cannot name (v0.1.32 failed so on a 10G card).
# An ifb device with 4 queues gets the same mq. net.core.default_qdisc is
# global, so it stays as it is and the function is told it is fq.
if command -v tc >/dev/null && ip link add sboxq0 numtxqueues 4 type ifb 2>/dev/null; then
  ip link set sboxq0 up
  tc qdisc show dev sboxq0 root | grep -q '^qdisc mq 0: root' || fail "test setup: sboxq0 has no kernel mq: $(tc qdisc show dev sboxq0)"
  cat >/tmp/qfq.sh <<'QFQ'
set -Eeuo pipefail
qdev=$1
source /opt/sbox-pack/scripts/lib/common.sh
sbox_default_iface() { echo "${qdev}"; }
sysctl() { if [ "$*" = "-n net.core.default_qdisc" ]; then echo fq; else command sysctl "$@"; fi; }
sbox_qdisc_fq
QFQ
  bash /tmp/qfq.sh sboxq0 >/tmp/qfq.out 2>&1 || { cat /tmp/qfq.out; fail "fq on a card with 4 send queues"; }
  [ "$(tc qdisc show dev sboxq0 | grep -c '^qdisc fq [0-9a-f]*: parent ')" = 4 ] && ! tc qdisc show dev sboxq0 | grep -q fq_codel || { tc qdisc show dev sboxq0; fail "not every send queue has fq"; }
  bash /tmp/qfq.sh sboxq0 >/tmp/qfq.out 2>&1 && grep -q 'fq on every queue already' /tmp/qfq.out || { cat /tmp/qfq.out; fail "fq re-run"; }
  ip link add sboxq1 numtxqueues 1 type ifb && ip link set sboxq1 up
  bash /tmp/qfq.sh sboxq1 >/tmp/qfq.out 2>&1 && tc qdisc show dev sboxq1 root | grep -q '^qdisc fq ' || { cat /tmp/qfq.out; tc qdisc show dev sboxq1; fail "fq on a card with one send queue"; }
  ip link del sboxq0; ip link del sboxq1
  ok "fq: a card with 4 send queues (kernel mq 0:) gets fq on each, one with a single queue fq as root; a re-run says already"
else
  printf 'note: no ifb devices here; the multi-queue fq test is skipped\n'
fi

printf 'all steps done\n'
INNER
# IPv6 on inside (Docker turns it off in containers without an IPv6
# network), so the inner Docker can build an IPv6 network for the test.
out=$(docker run --rm --privileged --sysctl net.ipv6.conf.all.disable_ipv6=0 -v /var/lib/docker -v /var/lib/containerd -v "${src}:/src:ro" "${IMAGE}" bash /src/.test-inner.sh </dev/null 2>&1) || status=$?
grep -E '^(ok|FAIL):' <<<"${out}" || true
if [[ "${status:-0}" -ne 0 || "$(tail -n 1 <<<"${out}")" != "all steps done" ]]; then
  tail -n 40 <<<"${out}"
  printf 'FAIL: app login test (status %s)\n' "${status:-0}"
  exit 1
fi
printf 'app login tests passed\n'
