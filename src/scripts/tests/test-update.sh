#!/usr/bin/env bash
# test-update.sh — `sbox update` end to end, without GitHub:
#   - two scratch releases of the public files: A, and B with a migration
#     (src/scripts/release.sh, like test-release.sh; the tags have src/ at
#     the top, as every release)
#   - served inside a debian:13 container: as a git repository (file://,
#     SBOX_GIT_URL) and by a small web server for single files and the tag
#     list fallback (SBOX_RAW_URL / SBOX_GITHUB_API)
#   - install A with its own install.sh, then:
#       sbox update --check names B
#       a tampered file in B stops the update; A stays, nothing is left over
#       sbox update installs B, keeps A as /opt/sbox-pack.prev, runs B's
#       migration once and notes it in ~/install_log.txt
#       a second update runs no migration again; a failed one runs again
#       sbox rollback brings A back
#       B's install.sh on that server asks before updating, then updates
#       in place (SBOX_UPDATE=yes), and refuses the same version
# Run by check.sh with SBOX_CHECK_FULL=1. Needs git and Docker (the
# container downloads Debian packages). Exit codes: 0 ok, 1 failed,
# 77 skipped (no Docker).

set -Eeuo pipefail

script_path=$(readlink -f "${BASH_SOURCE[0]}")
# The repository's top (this file is src/scripts/tests/test-update.sh).
ROOT=$(cd "$(dirname "${script_path}")/../../.." && pwd)
IMAGE="${SBOX_TEST_IMAGE:-debian:13}"

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

if ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then
  printf 'skipped: Docker is not usable\n'
  exit 77
fi
command -v git >/dev/null 2>&1 || fail "git is needed"

work=$(mktemp -d)
trap 'rm -rf "${work}"' EXIT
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
g init -q -b main
g config user.name "update test"
g config user.email "update-test@example.invalid"
g config commit.gpgsign false
g config tag.gpgSign false
# A predates the real migrations, so the update has to run them.
mkdir -p "${work}/held"
mv "${repo}"/src/scripts/migrations/[0-9][0-9][0-9][0-9]-*.sh "${work}/held/"
g add -A
g commit -q -m "scratch A"
A=v0.9.0-rc.1
B=v0.9.0-rc.2
bash "${repo}/src/scripts/release.sh" --skip-check "${A}" >/dev/null 2>&1 || fail "release ${A}"
cat >"${repo}/src/scripts/migrations/0001-update-test.sh" <<'MIG'
#!/usr/bin/env bash
# Test migration: proves that sbox update runs it, once, from the new tree.
set -Eeuo pipefail
printf '%s\n' "$(cat /opt/sbox-pack/VERSION)" >>/var/lib/sbox-pack/update-test-migration.log
MIG
mv "${work}"/held/*.sh "${repo}/src/scripts/migrations/"
g add -A
g commit -q -m "scratch B: a migration"
bash "${repo}/src/scripts/release.sh" --skip-check "${B}" >/dev/null 2>&1 || fail "release ${B}"

srv="${work}/srv"
for t in "${A}" "${B}"; do
  mkdir -p "${srv}/raw/pat-e/sbox-pack/${t}"
  g archive "${t}" | tar -xf - -C "${srv}/raw/pat-e/sbox-pack/${t}"
done
# The repository itself, which sbox-pack fetches releases from with git.
git clone -q --bare "${repo}" "${srv}/repo.git"
mkdir -p "${srv}/api/repos/pat-e/sbox-pack"
printf '[{"name": "%s"}, {"name": "%s"}, {"name": "v0.8.0-rc.1"}]\n' "${B}" "${A}" >"${srv}/api/repos/pat-e/sbox-pack/tags"
chmod -R a+rX "${srv}"

printf 'update test in %s (downloads packages)\n' "${IMAGE}"
docker run --rm -i --network bridge -v "${srv}:/releases:ro" -e A="${A}" -e B="${B}" "${IMAGE}" bash -s <<'INNER'
set -u
fail() { printf 'FAIL: %s\n' "$*"; exit 1; }
ok() { printf 'ok: %s\n' "$*"; }
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq >/dev/null && apt-get install -y -qq python3 curl ca-certificates git >/dev/null 2>&1 || fail "apt"
cp -a /releases /tmp/srv
# git refuses a repository owned by someone else (the host's uid).
chown -R root:root /tmp/srv
python3 -m http.server 8099 --bind 127.0.0.1 --directory /tmp/srv >/dev/null 2>&1 &
for i in $(seq 50); do curl -fs -o /dev/null http://127.0.0.1:8099/api/repos/pat-e/sbox-pack/tags && break; sleep 0.2; done
export SBOX_RAW_URL=http://127.0.0.1:8099/raw SBOX_GITHUB_API=http://127.0.0.1:8099/api SBOX_GIT_URL=file:///tmp/srv/repo.git
rel=/tmp/srv/raw/pat-e/sbox-pack
gitrepo=/tmp/srv/repo.git

pw=$(head -c 24 /dev/urandom | base64 | tr -d '/+=' | head -c 20)
umask 077; printf '%s\n' "${pw}" >/root/pw; umask 022
printf '%s\n' 'SBOX_MASTER=seed' 'SBOX_APPS=' 'SBOX_SSH_PORT=2222' 'SBOX_TZ=Etc/UTC' >/root/answers
curl -fsSL -o /root/install.sh "${SBOX_RAW_URL}/pat-e/sbox-pack/${A}/install.sh"
bash /root/install.sh --answers /root/answers --password-stdin </root/pw >/tmp/install.out 2>&1 || { tail -n 30 /tmp/install.out; fail "install ${A}"; }
[ "$(cat /opt/sbox-pack/VERSION)" = "${A}" ] || fail "installed VERSION: $(cat /opt/sbox-pack/VERSION)"
ok "installed ${A} from the local release server"

sbox update --check >/tmp/check.out 2>&1 || { cat /tmp/check.out; fail "sbox update --check"; }
grep -q "^installed: ${A}$" /tmp/check.out && grep -q "^newest: *${B}$" /tmp/check.out || { cat /tmp/check.out; fail "--check does not name ${B}"; }
ok "sbox update --check: ${A} -> ${B}"

# A tampered release on the git server (and the same file tampered for the
# one-by-one fallback): the git copy is refused as a whole, the file by its
# checksum.
orig=$(git --git-dir="${gitrepo}" rev-parse "refs/tags/${B}")
git clone -q "${gitrepo}" /tmp/w && (
  cd /tmp/w && git checkout -q "${B}" && printf 'tampered\n' >>scripts/sbox &&
    git -c user.name=t -c user.email=t@example.invalid commit -qam tampered && git tag -f "${B}" >/dev/null && git push -qf origin "refs/tags/${B}"
) || fail "could not prepare the tampered tag"
printf 'tampered\n' >>"${rel}/${B}/scripts/sbox"
sbox update >/tmp/bad.out 2>&1 && fail "a tampered release was installed"
grep -q "could not take ${B} from git" /tmp/bad.out || { tail -n 8 /tmp/bad.out; fail "the tampered git copy was not refused"; }
grep -q 'checksum mismatch for scripts/sbox' /tmp/bad.out || { tail -n 5 /tmp/bad.out; fail "no checksum error"; }
[ "$(cat /opt/sbox-pack/VERSION)" = "${A}" ] || fail "the tampered update changed the tree"
if ls -d /opt/sbox-pack.staging.* >/dev/null 2>&1; then fail "a staging directory was left behind"; fi
[ ! -e "/var/cache/sbox-pack/releases/${B}" ] || fail "the tampered release stayed in the cache"
[ ! -e /var/lib/sbox-pack/update-test-migration.log ] || fail "the migration ran from a refused release"
git --git-dir="${gitrepo}" update-ref "refs/tags/${B}" "${orig}"
cp -a "/releases/raw/pat-e/sbox-pack/${B}/scripts/sbox" "${rel}/${B}/scripts/sbox"
rm -f "/var/cache/sbox-pack/releases/.${B}.failed"
ok "a tampered release (git and file by file) stops the update: ${A} stays, nothing cached or left over"

# A server hit by the /tmp bug (rc.18 to rc.26): migration 0007 repairs it.
chmod 0755 /tmp
sbox update >/tmp/up.out 2>&1 || { tail -n 30 /tmp/up.out; fail "sbox update"; }
[ "$(stat -c %a /tmp)" = 1777 ] && [ -f /var/lib/sbox-pack/migrations/0007-tmp-mode.sh ] || fail "migration 0007 did not set /tmp back to 1777: $(stat -c %a /tmp)"
! grep -q 'package lists were NOT refreshed' /tmp/up.out || fail "apt could not refresh its lists during the update"
grep -q "Fetching ${B} with git (file:///tmp/srv/repo.git)" /tmp/up.out && ! grep -q '^Fetching scripts/' /tmp/up.out || { grep -E 'git|^Fetching' /tmp/up.out | head; fail "the update did not take the release from git"; }
[ -f "/var/cache/sbox-pack/releases/${B}/scripts/install/sonarr.sh" ] || fail "the cache does not hold the whole release"
[ "$(stat -c %a /var/cache/sbox-pack/releases /var/cache/sbox-pack/git | sort -u)" = 700 ] || fail "cache modes"
ok "the release came from the local git copy (whole, checked; one fetch)"
grep -q "^Checked [0-9]* files of ${B} against its SHA256SUMS" /tmp/up.out || fail "no checked-files summary"
[ "$(cat /opt/sbox-pack/VERSION)" = "${B}" ] && [ "$(cat /opt/sbox-pack.prev/VERSION)" = "${A}" ] || fail "trees after update: $(cat /opt/sbox-pack/VERSION) / $(cat /opt/sbox-pack.prev/VERSION 2>&1)"
[ "$(readlink /usr/local/sbin/sbox)" = /opt/sbox-pack/scripts/sbox ] || fail "sbox link"
[ "$(cat /var/lib/sbox-pack/update-test-migration.log)" = "${B}" ] || fail "migration log: $(cat /var/lib/sbox-pack/update-test-migration.log 2>&1)"
[ -f /var/lib/sbox-pack/migrations/0001-update-test.sh ] || fail "no migration marker"
[ -f /var/lib/sbox-pack/migrations/0001-docker-wait-dns.sh ] || fail "the real migration 0001-docker-wait-dns.sh did not run (it is a no-op without docker)"
(cd /opt/sbox-pack && sha256sum --quiet -c <(grep -E "  ($(find . -type f ! -name SHA256SUMS -printf '%P\n' | sed 's/[.]/[.]/g' | paste -sd'|'))$" SHA256SUMS)) || fail "the new tree does not match its SHA256SUMS"
[ -f /opt/sbox-pack/scripts/install/base.sh ] && [ -f /opt/sbox-pack/scripts/lib/common.sh ] || fail "the new tree lacks core or base files"
[ ! -e /opt/sbox-pack/scripts/install/sonarr.sh ] || fail "the update fetched an app that is not installed"
[ "$(stat -c '%a %U' /opt/sbox-pack /opt/sbox-pack/scripts/sbox | paste -sd,)" = "755 root,755 root" ] || fail "tree modes"
grep -q "sbox update ${A} -> ${B} (${B})" /home/seed/install_log.txt && grep -q "updated from ${A} to ${B}" /home/seed/install_log.txt || fail "no update notes"
grep -q 'apt-get full-upgrade' /tmp/up.out || fail "packages were not upgraded"
ok "sbox update: ${B} checked and installed, ${A} kept as .prev, migration ran, notes written, packages upgraded"

sbox update >/tmp/up2.out 2>&1 || { tail -n 20 /tmp/up2.out; fail "second sbox update"; }
grep -q "${B} is the newest release" /tmp/up2.out || fail "second update did not see itself as newest"
[ "$(wc -l </var/lib/sbox-pack/update-test-migration.log)" -eq 1 ] || fail "the migration ran twice"
ok "second update: up to date, migration not repeated"
# A failed migration runs again on the next update, also on a same-version
# run whose SHA256SUMS lists it (v0.1.3's 0014 was skipped that way): the
# <name>.failed marker. Tested on the runner directly, with a migration that
# fails while /tmp/mig-fail exists.
mig=/opt/sbox-pack/scripts/migrations/0098-retry-test.sh
printf '%s\n' '#!/usr/bin/env bash' '[ ! -e /tmp/mig-fail ] || exit 1' 'echo ran >>/tmp/mig-ran' >"${mig}"
migrun() { bash -c 'source /opt/sbox-pack/scripts/lib/common.sh; sbox_run_migrations /tmp/prev-sums' >/tmp/mig.out 2>&1; }
# First run = the update to a new release: the previous release did not
# list 0098 yet, so it runs (and fails).
cp /opt/sbox-pack/SHA256SUMS /tmp/prev-sums
touch /tmp/mig-fail
if migrun; then fail "a failing migration passed"; fi
# Later runs = same-version updates: 0098 is in the "previous" list now
# (that is what skipped the retry before), only its .failed marker runs it.
printf '%s  %s\n' 0000 scripts/migrations/0098-retry-test.sh >>/tmp/prev-sums
[ -f /var/lib/sbox-pack/migrations/0098-retry-test.sh.failed ] && [ ! -e /var/lib/sbox-pack/migrations/0098-retry-test.sh ] || fail "no .failed marker after a failed migration"
grep -q 'it runs again then' /tmp/mig.out || { cat /tmp/mig.out; fail "no retry message"; }
rm /tmp/mig-fail
migrun || { cat /tmp/mig.out; fail "the failed migration was not retried"; }
[ "$(cat /tmp/mig-ran)" = ran ] && [ -f /var/lib/sbox-pack/migrations/0098-retry-test.sh ] && [ ! -e /var/lib/sbox-pack/migrations/0098-retry-test.sh.failed ] || fail "markers after the retry"
migrun || fail "third run"
[ "$(wc -l </tmp/mig-ran)" -eq 1 ] || fail "the retried migration ran twice"
rm -f "${mig}" /var/lib/sbox-pack/migrations/0098-retry-test.sh /tmp/mig-ran /tmp/prev-sums
ok "a failed migration leaves a .failed marker and runs again on the next update, once"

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

# A newer release's install.sh on a server with an older sbox-pack (the
# first VM test ran exactly this): it offers the update instead of refusing.
# With the git server out of reach this goes file by file (the fallback).
rm -rf "/var/cache/sbox-pack/releases/${B}"
curl -fsSL -o /root/install-b.sh "${SBOX_RAW_URL}/pat-e/sbox-pack/${B}/install.sh"
bash /root/install-b.sh </dev/null >/tmp/ib.out 2>&1 && fail "install.sh updated without a confirmation"
grep -q "sbox-pack ${A} is installed. To update it to ${B}" /tmp/ib.out || { cat /tmp/ib.out; fail "no update offer"; }
[ "$(cat /opt/sbox-pack/VERSION)" = "${A}" ] || fail "the unconfirmed run changed the tree"
SBOX_GIT_URL=file:///nonexistent/repo.git SBOX_UPDATE=yes bash /root/install-b.sh </dev/null >/tmp/ib2.out 2>&1 || { tail -n 30 /tmp/ib2.out; fail "install.sh update"; }
[ "$(cat /opt/sbox-pack/VERSION)" = "${B}" ] && [ "$(cat /opt/sbox-pack.prev/VERSION)" = "${A}" ] || fail "install.sh update: $(cat /opt/sbox-pack/VERSION)"
[ "$(wc -l </var/lib/sbox-pack/update-test-migration.log)" -eq 1 ] || fail "the migration ran again"
if ls -d /opt/sbox-pack.staging.* >/dev/null 2>&1; then fail "install.sh left a staging directory"; fi
grep -q 'sbox update done' /tmp/ib2.out || fail "the new tree did not finish the update"
grep -q "could not take ${B} from git" /tmp/ib2.out && grep -q '^Fetching scripts/sbox\.' /tmp/ib2.out || { grep -E 'git|^Fetching' /tmp/ib2.out | head; fail "no file-by-file fallback without the git server"; }
bash /root/install-b.sh </dev/null >/tmp/ib3.out 2>&1 && fail "same version reinstalled"
grep -q "sbox-pack ${B} is already installed" /tmp/ib3.out || { cat /tmp/ib3.out; fail "same version message"; }
ok "a newer install.sh on an installed server: asks, then updates in place (${A} kept), refuses the same version"
INNER
printf 'update tests passed\n'
