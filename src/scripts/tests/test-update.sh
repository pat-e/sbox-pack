#!/usr/bin/env bash
# test-update.sh — install and `sbox update` end to end, with git only and
# without GitHub. Run by check.sh with SBOX_CHECK_FULL=1.
#
# Releases (src/scripts/release.sh in scratch clones of the public files;
# the tags have src/ at the top, as every release):
#   A = v0.9.0  without the migrations (an update to B has to run them)
#   B = v0.9.1  with them and a test migration
#   C = v0.9.2  B plus one change
#   v1.0.0 of a fork: a clone whose SBOX_REPO_URL points at its own server
#     (release.sh --repo-url), with one file changed, pushed with its tag
#   v0.1.33, the real release before this change (its install.sh still
#     downloads single files; a small web server stands in for GitHub there)
#
# A git server container serves the repositories over HTTPS (self-signed
# test CA) like Forgejo/Gitea/GitLab do (git-http-backend: "smart" HTTP),
# and as static files ("dumb" HTTP, a bare repository on a web server):
#   github.git  v0.1.33 and B; stands in for the default GitHub URL
#               (git's url.<x>.insteadOf in the test containers)
#   mirror.git  B and C: another git server to switch to
#   ab.git      A and B
#   no-a.git, tampered-file.git, tampered-sums.git: broken copies of ab.git
#   fork.git    the fork's main and v1.0.0
#
# Four Debian 13 containers, run at the same time:
#   legacy      v0.1.33 installed, then one `sbox update` through the default
#               URL to B: SBOX_GIT_URL is written; switching that line to
#               mirror.git, the next update takes C from there
#   switched    v0.1.33 installed, SBOX_GIT_URL set to mirror.git first: one
#               `sbox update` takes C from there
#   fresh       no git, no curl: a missing tag, an unreachable URL, a changed
#               file and a changed SHA256SUMS each stop install.sh with
#               nothing written but the git package; then A installs from
#               ab.git (smart HTTPS) and the update tests run: --check, a
#               tampered B refused whole (no fallback), the update to B
#               with its migrations, a second update, a migration retry,
#               rollback, B's install.sh updating in place, an update over
#               dumb HTTP
#   fork        the fork's main install.sh (no pin, nothing set in the
#               environment) installs the fork's newest release from the
#               URL in the file
# Needs git and Docker (the containers download Debian packages).
# Exit codes: 0 ok, 1 failed, 77 skipped (no Docker).

set -Eeuo pipefail

script_path=$(readlink -f "${BASH_SOURCE[0]}")
# The repository's top (this file is src/scripts/tests/test-update.sh).
ROOT=$(cd "$(dirname "${script_path}")/../../.." && pwd)
IMAGE="${SBOX_TEST_IMAGE:-debian:13}"
LEGACY=v0.1.33

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

if ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then
  printf 'skipped: Docker is not usable\n'
  exit 77
fi
command -v git >/dev/null 2>&1 || fail "git is needed"
git -C "${ROOT}" rev-parse -q --verify "refs/tags/${LEGACY}^{commit}" >/dev/null || fail "the tag ${LEGACY} is not in this checkout (git fetch --tags)"

work=$(mktemp -d)
id="sbox-upd-$$"
cleanup() {
  docker rm -f "${id}-git" "${id}-legacy" "${id}-switched" "${id}-fresh" "${id}-fork" >/dev/null 2>&1 || true
  docker volume rm "${id}" >/dev/null 2>&1 || true
  docker network rm "${id}" >/dev/null 2>&1 || true
  rm -rf "${work}"
}
trap cleanup EXIT

repo="${work}/repo"
mkdir -p "${repo}"
# Only what git would publish: never the private brief or private/.
(
  cd "${ROOT}"
  git ls-files -z --cached --others --exclude-standard |
    while IFS= read -r -d '' f; do
      [[ -f "${f}" ]] && printf '%s\0' "${f}"
    done |
    tar --null -T - -cf -
) | tar -xf - -C "${repo}"
[[ ! -e "${repo}/readme_bot.md" && ! -e "${repo}/private" ]] || fail "private files reached the scratch clone"

g() {
  git -C "${repo}" "$@"
}
gconf() {
  git -C "$1" config user.name "update test"
  git -C "$1" config user.email "update-test@example.invalid"
  git -C "$1" config commit.gpgsign false
  git -C "$1" config tag.gpgSign false
}
g init -q -b main
gconf "${repo}"
# A predates the real migrations, so the update to B has to run them.
mkdir -p "${work}/held"
mv "${repo}"/src/scripts/migrations/[0-9][0-9][0-9][0-9]-*.sh "${work}/held/"
g add -A
g commit -q -m "scratch A"
A=v0.9.0
B=v0.9.1
C=v0.9.2
release() {
  bash "$1/src/scripts/release.sh" --skip-check "${@:2}" >"${work}/release.out" 2>&1 || {
    cat "${work}/release.out" >&2
    fail "release ${*:2}"
  }
}
release "${repo}" "${A}"
cat >"${repo}/src/scripts/migrations/0001-update-test.sh" <<'MIG'
#!/usr/bin/env bash
# Test migration: proves that sbox update runs it, once, from the new tree.
set -Eeuo pipefail
printf '%s\n' "$(cat /opt/sbox-pack/VERSION)" >>/var/lib/sbox-pack/update-test-migration.log
MIG
mv "${work}"/held/*.sh "${repo}/src/scripts/migrations/"
g add -A
g commit -q -m "scratch B: the migrations"
release "${repo}" "${B}"
printf '# release C\n' >>"${repo}/src/scripts/apps.conf"
g commit -q -am "scratch C: one change"
release "${repo}" "${C}"

# The fork: its own server in install.sh (release.sh --repo-url commits
# it), one changed file, released and pushed with its tag.
fork_url="https://git.test/smart/fork.git"
fork="${work}/fork"
git clone -q "${repo}" "${fork}"
gconf "${fork}"
printf '# fork marker: this sbox came from the fork\n' >>"${fork}/src/scripts/sbox"
git -C "${fork}" commit -q -am "fork: one change"
release "${fork}" --repo-url "${fork_url}" v1.0.0
grep -q "^SBOX_REPO_URL=\"${fork_url}\"" "${fork}/install.sh" || fail "--repo-url did not change the fork's install.sh"

seed="${work}/seed"
mkdir -p "${seed}/git" "${seed}/raw/pat-e/sbox-pack/${LEGACY}"
bare() {
  git init -q --bare "${seed}/git/$1.git"
}
bare ab && g push -q "${seed}/git/ab.git" "refs/tags/${A}" "refs/tags/${B}"
bare mirror && g push -q "${seed}/git/mirror.git" "refs/tags/${B}" "refs/tags/${C}"
bare github && g push -q "${seed}/git/github.git" "refs/tags/${B}"
git -C "${ROOT}" push -q "${seed}/git/github.git" "refs/tags/${LEGACY}"
bare fork && git -C "${fork}" push -q "${seed}/git/fork.git" main v1.0.0
bare no-a && g push -q "${seed}/git/no-a.git" "refs/tags/${B}"
# Broken copies of A, as a hostile or damaged mirror could serve them.
tampered() {
  local wt="${work}/tamper-$1"
  git clone -q "${seed}/git/ab.git" "${wt}" 2>/dev/null
  gconf "${wt}"
  git -C "${wt}" -c advice.detachedHead=false checkout -q "${A}"
  printf '# tampered\n' >>"${wt}/scripts/lib/common.sh"
  if [[ "$1" == sums ]]; then
    (cd "${wt}" && awk '{ print $2 }' SHA256SUMS | xargs sha256sum >SHA256SUMS.new && mv SHA256SUMS.new SHA256SUMS)
  fi
  git -C "${wt}" commit -q -am "tampered ($1)"
  git -C "${wt}" tag -f "${A}" >/dev/null
  bare "tampered-$1"
  git -C "${wt}" push -q "${seed}/git/tampered-$1.git" "refs/tags/${A}"
}
tampered file
tampered sums
# The pinned install.sh files a user downloads, and v0.1.33's single files.
g show "${A}:install.sh" >"${seed}/install-a.sh"
g show "${B}:install.sh" >"${seed}/install-b.sh"
git -C "${fork}" show main:install.sh >"${seed}/fork-main-install.sh"
git -C "${ROOT}" archive "${LEGACY}" | tar -xf - -C "${seed}/raw/pat-e/sbox-pack/${LEGACY}"
chmod -R a+rX "${seed}"

docker network create "${id}" >/dev/null
docker volume create "${id}" >/dev/null

# --- the git server ---
docker run -d --name "${id}-git" --network "${id}" --network-alias git.test \
  -v "${seed}:/seed:ro" -v "${id}:/srv" "${IMAGE}" bash -c '
set -Eeuo pipefail
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq >/dev/null
apt-get install -y -qq --no-install-recommends nginx fcgiwrap git openssl ca-certificates >/dev/null
mkdir -p /srv/share
cp -a /seed/git /srv/git
chown -R root:root /srv/git
git config --system safe.directory "*"
for r in /srv/git/*.git; do git --git-dir="$r" update-server-info; done
cd /srv/share
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=sbox-test-ca -keyout /root/ca.key -out ca.crt 2>/dev/null
openssl req -newkey rsa:2048 -nodes -subj /CN=git.test -keyout /root/srv.key -out /root/srv.csr 2>/dev/null
printf "subjectAltName=DNS:git.test\n" >/root/ext
openssl x509 -req -in /root/srv.csr -CA ca.crt -CAkey /root/ca.key -CAcreateserial -days 2 -extfile /root/ext -out /root/srv.crt 2>/dev/null
rm -f /etc/nginx/sites-enabled/default
cat >/etc/nginx/conf.d/git.conf <<"NGX"
server {
  listen 443 ssl;
  server_name git.test;
  ssl_certificate /root/srv.crt;
  ssl_certificate_key /root/srv.key;
  # smart HTTP, as Forgejo, Gitea or GitLab serve it
  location ~ ^/smart(/.*)$ {
    include fastcgi_params;
    fastcgi_param SCRIPT_FILENAME /usr/lib/git-core/git-http-backend;
    fastcgi_param GIT_PROJECT_ROOT /srv/git;
    fastcgi_param GIT_HTTP_EXPORT_ALL 1;
    fastcgi_param PATH_INFO $1;
    fastcgi_param GIT_PROTOCOL $http_git_protocol;
    fastcgi_pass unix:/run/fcgiwrap.sock;
  }
  # dumb HTTP: the bare repositories as plain files
  location /dumb/ {
    alias /srv/git/;
  }
}
NGX
sed -i "s/^user .*/user root;/" /etc/nginx/nginx.conf
nginx -s stop 2>/dev/null || true
fcgiwrap -s unix:/run/fcgiwrap.sock &
for i in $(seq 50); do [ -S /run/fcgiwrap.sock ] && break; sleep 0.1; done
nginx -t 2>/dev/null
touch /srv/share/ready
exec nginx -g "daemon off;"
' >/dev/null

# --- the test containers: shared beginning ---
prelude=$(
  cat <<'PRE'
set -u
fail() { printf 'FAIL [%s]: %s\n' "${NAME}" "$*"; exit 1; }
ok() { printf 'ok [%s]: %s\n' "${NAME}" "$*"; }
export DEBIAN_FRONTEND=noninteractive
for i in $(seq 300); do [ -f /srv/share/ready ] && break; sleep 1; done
[ -f /srv/share/ready ] || fail "the git server did not start"
# The test CA, picked up by update-ca-certificates whenever the
# ca-certificates package is installed (by install.sh in "fresh" and "fork").
mkdir -p /usr/local/share/ca-certificates
cp /srv/share/ca.crt /usr/local/share/ca-certificates/sbox-test.crt
pw=$(head -c 24 /dev/urandom | base64 | tr -d '/+=' | head -c 20)
umask 077; printf '%s\n' "${pw}" >/root/pw; umask 022
printf '%s\n' 'SBOX_MASTER=seed' 'SBOX_APPS=' 'SBOX_SSH_PORT=2222' 'SBOX_TZ=Etc/UTC' >/root/answers
conf_url() { sed -n 's/^SBOX_GIT_URL=//p' /etc/sbox-pack/sbox.conf; }
PRE
)

# v0.1.33's install.sh takes its core files from "GitHub" (a local web
# server here) and the rest with git from the default URL (github.git).
legacy_setup=$(
  cat <<'PRE'
apt-get update -qq >/dev/null && apt-get install -y -qq python3 curl ca-certificates git >/dev/null 2>&1 || fail "apt"
update-ca-certificates >/dev/null 2>&1
git config --global url."https://git.test/smart/github.git".insteadOf https://github.com/pat-e/sbox-pack.git
mkdir -p /tmp/www && cp -a /seed/raw /tmp/www/
python3 -m http.server 8099 --bind 127.0.0.1 --directory /tmp/www >/dev/null 2>&1 &
for i in $(seq 50); do curl -fs -o /dev/null "http://127.0.0.1:8099/raw/pat-e/sbox-pack/${LEGACY}/VERSION" && break; sleep 0.2; done
SBOX_RAW_URL=http://127.0.0.1:8099/raw bash "/seed/raw/pat-e/sbox-pack/${LEGACY}/install.sh" --answers /root/answers --password-stdin </root/pw >/tmp/install.out 2>&1 || { tail -n 30 /tmp/install.out; fail "install ${LEGACY}"; }
[ "$(cat /opt/sbox-pack/VERSION)" = "${LEGACY}" ] || fail "installed VERSION: $(cat /opt/sbox-pack/VERSION)"
grep -q '^SBOX_GIT_URL=' /etc/sbox-pack/sbox.conf && fail "${LEGACY} already wrote SBOX_GIT_URL"
ok "${LEGACY} installed (no SBOX_GIT_URL in sbox.conf)"
PRE
)

legacy_script=$(
  cat <<'IN'
# One update, through the default URL (GitHub; github.git here).
sbox update >/tmp/up.out 2>&1 || { tail -n 30 /tmp/up.out; fail "sbox update ${LEGACY} -> ${B}"; }
[ "$(cat /opt/sbox-pack/VERSION)" = "${B}" ] || fail "after one update: $(cat /opt/sbox-pack/VERSION)"
grep -q "Fetching ${B} with git (https://github.com/pat-e/sbox-pack.git)" /tmp/up.out || { grep -iE 'git|fetch' /tmp/up.out | head; fail "the update did not take ${B} with git"; }
grep -q 'fetching its files one by one' /tmp/up.out && fail "the update fell back to single files"
[ "$(conf_url)" = "https://github.com/pat-e/sbox-pack.git" ] || fail "SBOX_GIT_URL after the update: '$(conf_url)'"
[ -f /var/lib/sbox-pack/migrations/0027-git-url.sh ] || fail "migration 0027 did not run"
# LEGACY predates needrestart: migration 0039 has to install it.
[ -f /var/lib/sbox-pack/migrations/0039-needrestart.sh ] || fail "migration 0039 did not run"
dpkg -s needrestart >/dev/null 2>&1 && [ -f /etc/needrestart/conf.d/50-autorestart.conf ] && cmp -s /opt/sbox-pack/bootstrap/50-autorestart.conf /etc/needrestart/conf.d/50-autorestart.conf || fail "migration 0039 did not install needrestart and 50-autorestart.conf"
[ "$(cat /opt/sbox-pack/REPOSITORY)" = "https://github.com/pat-e/sbox-pack.git" ] || fail "REPOSITORY"
grep -q 'sbox update done' /tmp/up.out || fail "the new tree did not finish the update"
ok "one sbox update ${LEGACY} -> ${B} through the default URL; SBOX_GIT_URL written"

# Moving to another git server: that one line.
sed -i 's#^SBOX_GIT_URL=.*#SBOX_GIT_URL=https://git.test/smart/mirror.git#' /etc/sbox-pack/sbox.conf
sbox update --check >/tmp/check.out 2>&1 || { cat /tmp/check.out; fail "sbox update --check"; }
grep -q "^newest: *${C}$" /tmp/check.out || { cat /tmp/check.out; fail "--check does not name ${C} from mirror.git"; }
sbox update >/tmp/up2.out 2>&1 || { tail -n 30 /tmp/up2.out; fail "sbox update ${B} -> ${C}"; }
[ "$(cat /opt/sbox-pack/VERSION)" = "${C}" ] || fail "after switching: $(cat /opt/sbox-pack/VERSION)"
grep -q "Fetching ${C} with git (https://git.test/smart/mirror.git)" /tmp/up2.out || { grep -iE 'git|fetch' /tmp/up2.out | head; fail "${C} did not come from mirror.git"; }
[ "$(conf_url)" = "https://git.test/smart/mirror.git" ] || fail "the switched line changed: $(conf_url)"
ok "SBOX_GIT_URL switched to another server: the next update takes ${C} from there"
IN
)

switched_script=$(
  cat <<'IN'
# The line set before the first update: v0.1.33's own sbox update reads it.
printf '%s\n' 'SBOX_GIT_URL=https://git.test/smart/mirror.git' >>/etc/sbox-pack/sbox.conf
sbox update >/tmp/up.out 2>&1 || { tail -n 30 /tmp/up.out; fail "sbox update ${LEGACY} -> ${C}"; }
[ "$(cat /opt/sbox-pack/VERSION)" = "${C}" ] || fail "after one update: $(cat /opt/sbox-pack/VERSION)"
grep -q "Fetching ${C} with git (https://git.test/smart/mirror.git)" /tmp/up.out || { grep -iE 'git|fetch' /tmp/up.out | head; fail "${C} did not come from mirror.git"; }
grep -q 'fetching its files one by one' /tmp/up.out && fail "the update fell back to single files"
[ "$(grep -c '^SBOX_GIT_URL=' /etc/sbox-pack/sbox.conf)" = 1 ] && [ "$(conf_url)" = "https://git.test/smart/mirror.git" ] || fail "SBOX_GIT_URL after the update: $(grep '^SBOX_GIT_URL=' /etc/sbox-pack/sbox.conf)"
[ -f /var/lib/sbox-pack/migrations/0027-git-url.sh ] || fail "migration 0027 did not run"
ok "one sbox update ${LEGACY} -> ${C} from the server set in SBOX_GIT_URL; the line stays"
IN
)

fresh_script=$(
  cat <<'IN'
ab=https://git.test/smart/ab.git
command -v git >/dev/null 2>&1 && fail "the image already has git"
nothing_written() {
  for p in /opt/sbox-pack /opt/sbox-pack.prev /etc/sbox-pack /var/cache/sbox-pack /var/lib/sbox-pack /var/log/sbox-pack /usr/local/sbin/sbox /home/seed; do
    [ ! -e "$p" ] || fail "$1 left $p behind"
  done
  if ls -d /opt/sbox-pack.staging.* >/dev/null 2>&1; then fail "$1 left a staging directory"; fi
  getent passwd seed >/dev/null && fail "$1 created the master user"
  return 0
}
refused() {
  local what=$1 url=$2 want=$3
  SBOX_REPO_URL=${url} bash /seed/install-a.sh --answers /root/answers --password-stdin </root/pw >/tmp/neg.out 2>&1 && fail "${what} was installed"
  grep -q -- "${want}" /tmp/neg.out && grep -q "repository: ${url}" /tmp/neg.out && grep -q "tag: *${A}" /tmp/neg.out || { cat /tmp/neg.out; fail "${what}: expected '${want}' with the URL and the tag"; }
  nothing_written "${what}"
}
refused "a tag the server lacks" https://git.test/smart/no-a.git "could not fetch the release tag ${A}"
dpkg -s git ca-certificates >/dev/null 2>&1 || fail "install.sh did not install git and ca-certificates"
refused "an unreachable server" https://unreachable.invalid/sbox-pack.git "could not fetch the release tag ${A}"
refused "a changed file" https://git.test/smart/tampered-file.git "do not match its SHA256SUMS"
refused "a changed SHA256SUMS" https://git.test/smart/tampered-sums.git "does not match the pin"
ok "missing tag, unreachable URL, changed file, changed SHA256SUMS: install.sh stops, names URL and tag, writes nothing (only git was installed)"

SBOX_REPO_URL=${ab} bash /seed/install-a.sh --answers /root/answers --password-stdin </root/pw >/tmp/install.out 2>&1 || { tail -n 30 /tmp/install.out; fail "install ${A}"; }
[ "$(cat /opt/sbox-pack/VERSION)" = "${A}" ] || fail "installed VERSION: $(cat /opt/sbox-pack/VERSION)"
[ "$(conf_url)" = "${ab}" ] || fail "SBOX_GIT_URL after the install: '$(conf_url)'"
grep -q "Fetching ${A} with git from ${ab}" /tmp/install.out || fail "the install did not fetch with git"
[ -f "/var/cache/sbox-pack/releases/${A}/.complete" ] || fail "the install left no checked release for stage 2"
grep -q 'Fetching scripts/' /tmp/install.out && fail "the install fetched single files"
ok "fresh install of ${A} over HTTPS from another git server; SBOX_GIT_URL saved"

sbox update --check >/tmp/check.out 2>&1 || { cat /tmp/check.out; fail "sbox update --check"; }
grep -q "^installed: ${A}$" /tmp/check.out && grep -q "^newest: *${B}$" /tmp/check.out || { cat /tmp/check.out; fail "--check does not name ${B}"; }
ok "sbox update --check: ${A} -> ${B}"

# A tampered B on the git server: refused as a whole, no fallback.
gitrepo=/srv/git/ab.git
orig=$(git --git-dir="${gitrepo}" rev-parse "refs/tags/${B}")
rm -rf /tmp/w && git clone -q "${gitrepo}" /tmp/w 2>/dev/null && (
  cd /tmp/w && git -c advice.detachedHead=false checkout -q "${B}" && printf 'tampered\n' >>scripts/sbox &&
    git -c user.name=t -c user.email=t@example.invalid commit -qam tampered && git tag -f "${B}" >/dev/null && git push -qf origin "refs/tags/${B}"
) || fail "could not prepare the tampered tag"
sbox update >/tmp/bad.out 2>&1 && fail "a tampered release was installed"
grep -q "do not match its SHA256SUMS" /tmp/bad.out && grep -q "not a whole, unchanged sbox-pack release" /tmp/bad.out || { tail -n 12 /tmp/bad.out; fail "the tampered release was not refused"; }
grep -qE 'one by one|^Fetching scripts/' /tmp/bad.out && fail "the tampered update fell back to another download"
[ "$(cat /opt/sbox-pack/VERSION)" = "${A}" ] || fail "the tampered update changed the tree"
if ls -d /opt/sbox-pack.staging.* >/dev/null 2>&1; then fail "a staging directory was left behind"; fi
[ ! -e "/var/cache/sbox-pack/releases/${B}" ] || fail "the tampered release stayed in the cache"
[ ! -e /var/lib/sbox-pack/update-test-migration.log ] || fail "the migration ran from a refused release"
git --git-dir="${gitrepo}" update-ref "refs/tags/${B}" "${orig}"
ok "a tampered release stops the update: ${A} stays, nothing cached or left over, no fallback"

# A server hit by the /tmp bug (rc.18 to rc.26): migration 0007 repairs it.
chmod 0755 /tmp
sbox update >/tmp/up.out 2>&1 || { tail -n 30 /tmp/up.out; fail "sbox update"; }
[ "$(stat -c %a /tmp)" = 1777 ] && [ -f /var/lib/sbox-pack/migrations/0007-tmp-mode.sh ] || fail "migration 0007 did not set /tmp back to 1777: $(stat -c %a /tmp)"
! grep -q 'package lists were NOT refreshed' /tmp/up.out || fail "apt could not refresh its lists during the update"
grep -q "Fetching ${B} with git (${ab})" /tmp/up.out || { grep -E 'git|^Fetching' /tmp/up.out | head; fail "the update did not take the release from git"; }
[ -f "/var/cache/sbox-pack/releases/${B}/scripts/install/sonarr.sh" ] || fail "the cache does not hold the whole release"
[ "$(stat -c %a /var/cache/sbox-pack/releases /var/cache/sbox-pack/git | sort -u)" = 700 ] || fail "cache modes"
ok "the release came from the local git copy (whole, checked; one fetch)"
grep -q "^Checked [0-9]* files of ${B} against its SHA256SUMS" /tmp/up.out || fail "no checked-files summary"
[ "$(cat /opt/sbox-pack/VERSION)" = "${B}" ] && [ "$(cat /opt/sbox-pack.prev/VERSION)" = "${A}" ] || fail "trees after update: $(cat /opt/sbox-pack/VERSION) / $(cat /opt/sbox-pack.prev/VERSION 2>&1)"
[ "$(readlink /usr/local/sbin/sbox)" = /opt/sbox-pack/scripts/sbox ] || fail "sbox link"
[ "$(cat /var/lib/sbox-pack/update-test-migration.log)" = "${B}" ] || fail "migration log: $(cat /var/lib/sbox-pack/update-test-migration.log 2>&1)"
[ -f /var/lib/sbox-pack/migrations/0001-update-test.sh ] || fail "no migration marker"
[ -f /var/lib/sbox-pack/migrations/0001-docker-wait-dns.sh ] || fail "the real migration 0001-docker-wait-dns.sh did not run (it is a no-op without docker)"
[ "$(conf_url)" = "${ab}" ] || fail "migration 0027 changed SBOX_GIT_URL: $(conf_url)"
[ -f /var/lib/sbox-pack/migrations/0039-needrestart.sh ] && dpkg -s needrestart >/dev/null 2>&1 && [ -f /etc/needrestart/conf.d/50-autorestart.conf ] || fail "migration 0039: needrestart or 50-autorestart.conf missing"
(cd /opt/sbox-pack && sha256sum --quiet -c <(grep -E "  ($(find . -type f ! -name SHA256SUMS -printf '%P\n' | sed 's/[.]/[.]/g' | paste -sd'|'))$" SHA256SUMS)) || fail "the new tree does not match its SHA256SUMS"
[ -f /opt/sbox-pack/scripts/install/base.sh ] && [ -f /opt/sbox-pack/scripts/lib/common.sh ] || fail "the new tree lacks core or base files"
[ ! -e /opt/sbox-pack/scripts/install/sonarr.sh ] || fail "the update fetched an app that is not installed"
[ "$(stat -c '%a %U' /opt/sbox-pack /opt/sbox-pack/scripts/sbox | paste -sd,)" = "755 root,755 root" ] || fail "tree modes"
grep -q "sbox update ${A} -> ${B} (${B})" /home/seed/install_log.txt && grep -q "updated from ${A} to ${B}" /home/seed/install_log.txt || fail "no update notes"
rb=/home/seed/rollback_steps.txt
[ "$(stat -c '%a %U' "$rb")" = "600 seed" ] && grep -q "rollback steps (${B} -> ${A})" "$rb" && grep -q 'sudo sbox rollback' "$rb" && grep -q '0001-update-test.sh' "$rb" || { cat "$rb" 2>&1; fail "rollback_steps.txt missing or wrong after ${A} -> ${B}"; }
grep -q 'apt-get full-upgrade' /tmp/up.out || fail "packages were not upgraded"
ok "sbox update: ${B} checked and installed, ${A} kept as .prev, migrations ran, rollback_steps.txt written, notes written, packages upgraded"

rb_before=$(sha256sum <"$rb")
sbox update >/tmp/up2.out 2>&1 || { tail -n 20 /tmp/up2.out; fail "second sbox update"; }
grep -q "${B} is the newest release" /tmp/up2.out || fail "second update did not see itself as newest"
[ "$(wc -l </var/lib/sbox-pack/update-test-migration.log)" -eq 1 ] || fail "the migration ran twice"
[ "$(sha256sum <"$rb")" = "$rb_before" ] || fail "same-version update overwrote rollback_steps.txt"
ok "second update: up to date, migration not repeated, rollback_steps.txt preserved"
# A failed migration runs again on the next update, AND every migration queued
# after it runs too, also on a same-version run whose SHA256SUMS lists them all
# (v0.1.3's 0014 and v0.1.47's 0031..0034 were skipped before .pending existed).
# Tested on the runner directly, with 0098 failing while /tmp/mig-fail exists
# and 0099 queued right behind it.
mig=/opt/sbox-pack/scripts/migrations/0098-retry-test.sh
mig2=/opt/sbox-pack/scripts/migrations/0099-after-retry.sh
printf '%s\n' '#!/usr/bin/env bash' '[ ! -e /tmp/mig-fail ] || exit 1' 'echo ran >>/tmp/mig-ran' >"${mig}"
printf '%s\n' '#!/usr/bin/env bash' 'echo after >>/tmp/mig-after' >"${mig2}"
migrun() { bash -c 'source /opt/sbox-pack/scripts/lib/common.sh; sbox_run_migrations /tmp/prev-sums' >/tmp/mig.out 2>&1; }
cp /opt/sbox-pack/SHA256SUMS /tmp/prev-sums
touch /tmp/mig-fail
if migrun; then fail "a failing migration passed"; fi
printf '%s  %s\n' 0000 scripts/migrations/0098-retry-test.sh 0000 scripts/migrations/0099-after-retry.sh >>/tmp/prev-sums
[ -f /var/lib/sbox-pack/migrations/0098-retry-test.sh.failed ] && [ ! -e /var/lib/sbox-pack/migrations/0098-retry-test.sh ] && [ ! -e /var/lib/sbox-pack/migrations/0098-retry-test.sh.pending ] || fail "bad markers after a failed migration"
[ -f /var/lib/sbox-pack/migrations/0099-after-retry.sh.pending ] && [ ! -e /var/lib/sbox-pack/migrations/0099-after-retry.sh ] || fail "no .pending marker on migration queued after failed one"
grep -q 'it runs again then' /tmp/mig.out || { cat /tmp/mig.out; fail "no retry message"; }
rm /tmp/mig-fail
migrun || { cat /tmp/mig.out; fail "the failed migration was not retried"; }
[ "$(cat /tmp/mig-ran)" = ran ] && [ -f /var/lib/sbox-pack/migrations/0098-retry-test.sh ] && [ ! -e /var/lib/sbox-pack/migrations/0098-retry-test.sh.failed ] || fail "markers after the retry"
[ "$(cat /tmp/mig-after)" = after ] && [ -f /var/lib/sbox-pack/migrations/0099-after-retry.sh ] && [ ! -e /var/lib/sbox-pack/migrations/0099-after-retry.sh.pending ] || fail "queued migration after failed one did not run on retry"
migrun || fail "third run"
[ "$(wc -l </tmp/mig-ran)" -eq 1 ] && [ "$(wc -l </tmp/mig-after)" -eq 1 ] || fail "a retried migration ran twice"
rm -f "${mig}" "${mig2}" /var/lib/sbox-pack/migrations/0098-retry-test.sh /var/lib/sbox-pack/migrations/0099-after-retry.sh /tmp/mig-ran /tmp/mig-after /tmp/prev-sums
ok "a failed migration leaves .failed, queued ones keep .pending, and all run on the next update, once"

sbox rollback >/tmp/rb.out 2>&1 || { cat /tmp/rb.out; fail "sbox rollback"; }
[ "$(cat /opt/sbox-pack/VERSION)" = "${A}" ] && [ "$(cat /opt/sbox-pack.prev/VERSION)" = "${B}" ] || fail "rollback did not swap"
ok "sbox rollback: back to ${A}"

# Fetching an app's files (sbox install <app>) leaves /tmp as it is.
SBOX_ROOT=/opt/sbox-pack bash -c 'source /opt/sbox-pack/scripts/lib/common.sh; sbox_fetch scripts/install/flaresolverr.sh' >/tmp/fetch.out 2>&1 || { cat /tmp/fetch.out; fail "sbox_fetch"; }
[ -f /opt/sbox-pack/scripts/install/flaresolverr.sh ] || fail "sbox_fetch did not install the file"
[ "$(stat -c %a /tmp)" = 1777 ] || fail "sbox_fetch changed /tmp to $(stat -c %a /tmp)"
# A package list apt cannot check: sbox update says so instead of "up to date".
chmod 0755 /tmp
bash -c 'source /opt/sbox-pack/scripts/lib/common.sh; SBOX_APT_STALE=0; sbox_pkg_update --error-on=any || SBOX_APT_STALE=1; sbox_update_done "packages are"' >/tmp/stale.out 2>&1
chmod 1777 /tmp
grep -q 'package lists were NOT refreshed' /tmp/stale.out && ! grep -q 'up to date\.$' /tmp/stale.out || { tail -n 5 /tmp/stale.out; fail "a failed apt-get update was reported as up to date"; }
ok "sbox_fetch keeps /tmp at 1777; an apt-get update that cannot check its lists is reported, not called up to date"

# A newer release's install.sh on a server with an older sbox-pack: it
# offers the update instead of refusing; an unreachable server stops it
# cleanly (no other way of downloading).
bash /seed/install-b.sh </dev/null >/tmp/ib.out 2>&1 && fail "install.sh updated without a confirmation"
grep -q "sbox-pack ${A} is installed. To update it to ${B}" /tmp/ib.out || { cat /tmp/ib.out; fail "no update offer"; }
[ "$(cat /opt/sbox-pack/VERSION)" = "${A}" ] || fail "the unconfirmed run changed the tree"
SBOX_REPO_URL=https://unreachable.invalid/sbox-pack.git SBOX_UPDATE=yes bash /seed/install-b.sh </dev/null >/tmp/ib1.out 2>&1 && fail "install.sh updated from an unreachable server"
grep -q "could not fetch the release tag ${B}" /tmp/ib1.out || { cat /tmp/ib1.out; fail "unreachable server: no clear error"; }
[ "$(cat /opt/sbox-pack/VERSION)" = "${A}" ] && [ "$(cat /opt/sbox-pack.prev/VERSION)" = "${B}" ] || fail "the failed install.sh update changed the trees"
if ls -d /opt/sbox-pack.staging.* >/dev/null 2>&1; then fail "install.sh left a staging directory"; fi
[ -d /var/cache/sbox-pack/git ] || fail "a failed update removed the existing cache"
SBOX_REPO_URL=${ab} SBOX_UPDATE=yes bash /seed/install-b.sh </dev/null >/tmp/ib2.out 2>&1 || { tail -n 30 /tmp/ib2.out; fail "install.sh update"; }
[ "$(cat /opt/sbox-pack/VERSION)" = "${B}" ] && [ "$(cat /opt/sbox-pack.prev/VERSION)" = "${A}" ] || fail "install.sh update: $(cat /opt/sbox-pack/VERSION)"
[ "$(wc -l </var/lib/sbox-pack/update-test-migration.log)" -eq 1 ] || fail "the migration ran again"
if ls -d /opt/sbox-pack.staging.* >/dev/null 2>&1; then fail "install.sh left a staging directory"; fi
grep -q 'sbox update done' /tmp/ib2.out || fail "the new tree did not finish the update"
bash /seed/install-b.sh </dev/null >/tmp/ib3.out 2>&1 && fail "same version reinstalled"
grep -q "sbox-pack ${B} is already installed" /tmp/ib3.out || { cat /tmp/ib3.out; fail "same version message"; }
ok "a newer install.sh on an installed server: asks, stops cleanly without its server, then updates in place (${A} kept), refuses the same version"

# Dumb HTTP (a bare repository on a plain web server): no shallow fetch
# there, so the full fetch of the tag takes over. Empty cache, from ${A}.
sbox rollback >/tmp/rb2.out 2>&1 || { cat /tmp/rb2.out; fail "second rollback"; }
git --git-dir="${gitrepo}" update-server-info
rm -rf /var/cache/sbox-pack/git "/var/cache/sbox-pack/releases/${B}"
sed -i 's#^SBOX_GIT_URL=.*#SBOX_GIT_URL=https://git.test/dumb/ab.git#' /etc/sbox-pack/sbox.conf
sbox update >/tmp/dumb.out 2>&1 || { tail -n 30 /tmp/dumb.out; fail "sbox update over dumb HTTP"; }
[ "$(cat /opt/sbox-pack/VERSION)" = "${B}" ] || fail "dumb HTTP update: $(cat /opt/sbox-pack/VERSION)"
grep -q "Fetching ${B} with git (https://git.test/dumb/ab.git)" /tmp/dumb.out || fail "the dumb update did not fetch from the dumb URL"
ok "sbox update over dumb HTTP (full fetch of the tag)"
IN
)

fork_script=$(
  cat <<'IN'
command -v git >/dev/null 2>&1 && fail "the image already has git"
# Nothing in the environment: the URL comes from the fork's install.sh.
bash /seed/fork-main-install.sh --answers /root/answers --password-stdin </root/pw >/tmp/install.out 2>&1 || { tail -n 30 /tmp/install.out; fail "install from the fork"; }
grep -q 'Looking up the newest sbox-pack release (https://git.test/smart/fork.git)' /tmp/install.out || fail "main's install.sh did not ask the fork for its tags"
[ "$(cat /opt/sbox-pack/VERSION)" = v1.0.0 ] || fail "installed VERSION: $(cat /opt/sbox-pack/VERSION)"
grep -q 'fork marker' /opt/sbox-pack/scripts/sbox || fail "the fork's change is not installed"
[ "$(conf_url)" = https://git.test/smart/fork.git ] || fail "SBOX_GIT_URL: '$(conf_url)'"
[ "$(cat /opt/sbox-pack/REPOSITORY)" = https://git.test/smart/fork.git ] || fail "REPOSITORY of the fork's release"
sbox update --check >/tmp/check.out 2>&1 || { cat /tmp/check.out; fail "sbox update --check"; }
grep -q '^newest: *v1.0.0$' /tmp/check.out || { cat /tmp/check.out; fail "--check does not ask the fork"; }
ok "a fork (its URL in install.sh, one change, release.sh, pushed with its tag) installs from its own server through main's install.sh"
IN
)

run_one() {
  local name=$1 body=$2 extra=${3:-}
  docker run --rm --name "${id}-${name}" --network "${id}" \
    -v "${seed}:/seed:ro" -v "${id}:/srv" \
    -e NAME="${name}" -e A="${A}" -e B="${B}" -e C="${C}" -e LEGACY="${LEGACY}" \
    "${IMAGE}" bash -c "${prelude}"$'\n'"${extra}"$'\n'"${body}"$'\n'"printf 'done [%s]\n' \"\${NAME}\"" \
    >"${work}/${name}.log" 2>&1
}

printf 'update tests in %s: legacy, switched, fresh, fork (in parallel; downloads packages)\n' "${IMAGE}"
pids=()
run_one legacy "${legacy_script}" "${legacy_setup}" &
pids+=($!)
run_one switched "${switched_script}" "${legacy_setup}" &
pids+=($!)
run_one fresh "${fresh_script}" &
pids+=($!)
run_one fork "${fork_script}" &
pids+=($!)
status=0
for pid in "${pids[@]}"; do
  wait "${pid}" || status=1
done
for name in legacy switched fresh fork; do
  cat "${work}/${name}.log"
  grep -qx "done \[${name}\]" "${work}/${name}.log" || status=1
done
if [[ "${status}" != 0 ]]; then
  docker logs "${id}-git" 2>&1 | tail -n 20 >&2 || true
  fail "update tests (see the output above)"
fi
printf 'update tests passed\n'
