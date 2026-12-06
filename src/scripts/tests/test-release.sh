#!/usr/bin/env bash
# test-release.sh — run src/scripts/release.sh in a scratch clone of the
# public files and check that the tag it makes is installable:
#   - src/ is moved to the top of the release (the layout every server reads)
#   - install.sh in the tag carries the tag and the hash of the tag's SHA256SUMS
#   - every CORE_FILES entry verifies with install.sh's own verify_core_file
#   - install.sh is not listed in SHA256SUMS (it cannot be)
#   - the branch keeps its placeholders and its commit; no worktree is left
#   - a second release of the same tag, a dirty tree and a branch name are refused
#   - REPOSITORY carries install.sh's SBOX_REPO_URL; --repo-url changes it
#     on the branch and in the release
#   - the git fetch and checks of install.sh (stage 1) and of common.sh
#     (sbox_release_tree, updates) take the tag from a file:// mirror, and
#     fail closed for a missing tag, an unreachable URL, a changed file, a
#     changed SHA256SUMS, an unlisted extra file and a symbolic link
# Needs git; no network, no root. Exit codes: 0 ok, 1 a test failed.

set -Eeuo pipefail

script_path=$(readlink -f "${BASH_SOURCE[0]}")
# The repository's top (this file is src/scripts/tests/test-release.sh).
ROOT=$(cd "$(dirname "${script_path}")/../../.." && pwd)

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

ok() {
  printf 'ok: %s\n' "$*"
}

if ! command -v git >/dev/null 2>&1; then
  printf 'skipped: git is not installed\n'
  exit 0
fi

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
g config user.name "release test"
g config user.email "release-test@example.invalid"
g config commit.gpgsign false
g config tag.gpgSign false
g add -A
g commit -q -m "scratch base"
base=$(g rev-parse HEAD)
tag=v0.0.1-test

bash "${repo}/src/scripts/release.sh" --dry-run --skip-check "${tag}" >"${work}/dry.out" 2>&1 || {
  cat "${work}/dry.out" >&2
  fail "release.sh --dry-run failed"
}
if g rev-parse -q --verify "refs/tags/${tag}" >/dev/null; then
  fail "--dry-run created the tag"
fi
ok "dry run"

bash "${repo}/src/scripts/release.sh" --skip-check "${tag}" >"${work}/rel.out" 2>&1 || {
  cat "${work}/rel.out" >&2
  fail "release.sh failed"
}
[[ "$(g cat-file -t "${tag}")" == tag ]] || fail "${tag} is not an annotated tag"
[[ "$(g rev-parse HEAD)" == "${base}" ]] || fail "release.sh moved the branch"
[[ "$(g rev-parse "${tag}^{commit}^")" == "${base}" ]] || fail "the release commit is not a child of the base commit"
main_install=$(g show "main:install.sh")
grep -qx 'SBOX_REF_PINNED="__SBOX_REF__"' <<<"${main_install}" || fail "main lost its ref placeholder"
if g show main:SHA256SUMS >/dev/null 2>&1; then
  fail "main carries a SHA256SUMS"
fi
[[ "$(g worktree list | wc -l)" -eq 1 ]] || fail "release.sh left a worktree behind"
ok "tag and branch"

tree="${work}/tree"
mkdir -p "${tree}"
g archive "${tag}" | tar -xf - -C "${tree}"
[[ ! -e "${tree}/src" && -f "${tree}/scripts/lib/common.sh" && -f "${tree}/install.sh" && -f "${tree}/docs/README.md" ]] ||
  fail "the release tree does not have src/ moved to the top: $(find "${tree}" -mindepth 1 -maxdepth 1 -printf '%f ')"
[[ "$(g show main:src/scripts/sbox | sha256sum)" == "$(sha256sum <"${tree}/scripts/sbox")" ]] || fail "scripts/sbox in the release differs from main's src/scripts/sbox"
(
  cd "${tree}"
  sha256sum --quiet -c SHA256SUMS || exit 11
  [[ "$(cat VERSION)" == "${tag}" ]] || exit 12
  grep -q '  REPOSITORY$' SHA256SUMS || exit 14
  if grep -q '  install\.sh$' SHA256SUMS; then
    exit 13
  fi
  bash -c '
    set -Eeuo pipefail
    source ./install.sh
    [[ "${SBOX_REF_PINNED}" == "$1" ]] || exit 21
    [[ "$(sha256sum SHA256SUMS | cut -d " " -f 1)" == "${SBOX_SUMS_PINNED}" ]] || exit 22
    pin_is_placeholder && exit 23
    [[ "$(cat REPOSITORY)" == "${SBOX_REPO_URL}" ]] || exit 24
    for rel in "${CORE_FILES[@]}"; do
      verify_core_file "${rel}" "${rel}" SHA256SUMS
    done
  ' _ "${tag}" || exit $?
) || fail "the release tree does not verify (step $?)"
ok "release tree verifies with install.sh's own checks"

# main's install.sh: which release a plain .../main/install.sh link installs.
bash -c '
  set -Eeuo pipefail
  source "$1"
  pick() { printf "%s\n" "$@" | newest_tag; }
  [[ "$(pick v0.1.0-rc.5 v0.1.0-rc.10 v0.1.0-rc.9)" == v0.1.0-rc.10 ]] || exit 31
  [[ "$(pick v0.1.0-rc.5 v0.1.0 v0.2.0-rc.1)" == v0.1.0 ]] || exit 32
  [[ "$(pick v0.9.0 v0.10.0 main v1.0)" == v0.10.0 ]] || exit 33
  if pick main refs/heads/main >/dev/null; then exit 34; fi
  refs=$(printf "%s\trefs/tags/%s\n" 1111 v0.1.0-rc.4 2222 v0.1.0-rc.5 3333 notes)
  [[ "$(tag_names <<<"${refs}" | newest_tag)" == v0.1.0-rc.5 ]] || exit 35
' _ "${repo}/install.sh" || fail "newest_tag/tag_names (step $?)"
ok "main's install.sh picks the newest final release, else the newest pre-release"

set +e
bash "${repo}/src/scripts/release.sh" --skip-check "${tag}" >/dev/null 2>&1
again=$?
printf 'dirty\n' >>"${repo}/README.md"
bash "${repo}/src/scripts/release.sh" --skip-check v0.0.2-test >/dev/null 2>&1
dirty=$?
g checkout -q -- README.md
bash "${repo}/src/scripts/release.sh" --skip-check main >/dev/null 2>&1
branch=$?
set -e
[[ "${again}" -eq 1 ]] || fail "re-releasing ${tag}: status ${again}"
[[ "${dirty}" -eq 1 ]] || fail "releasing a dirty tree: status ${dirty}"
[[ "${branch}" -eq 2 ]] || fail "releasing a branch name: status ${branch}"
ok "refusals"

# --- fetch and check with git, as stage 1 and sbox update do ---
# A mirror of the scratch repository; tamper() replaces the tag there with
# a changed copy, as a hostile or broken mirror could.
mirror="${work}/mirror.git"
git clone -q --mirror "${repo}" "${mirror}"
pin=$(g show "${tag}:install.sh" | sed -n 's/^SBOX_SUMS_PINNED="\(.*\)"$/\1/p')
[[ "${pin}" =~ ^[0-9a-f]{64}$ ]] || fail "no SHA256SUMS pin in the tag's install.sh"

tamper() {
  local wt="${work}/tamper"
  rm -rf "${wt}" "${mirror}"
  git clone -q --mirror "${repo}" "${mirror}"
  git clone -q "${mirror}" "${wt}" 2>/dev/null
  git -C "${wt}" -c advice.detachedHead=false checkout -q "${tag}"
  case "$1" in
    file) printf '# changed\n' >>"${wt}/scripts/sbox" ;;
    sums)
      printf '# changed\n' >>"${wt}/scripts/sbox"
      (cd "${wt}" && awk '{ print $2 }' SHA256SUMS | xargs sha256sum >SHA256SUMS.new && mv SHA256SUMS.new SHA256SUMS)
      ;;
    extra) printf 'echo extra\n' >"${wt}/scripts/extra.sh" ;;
    link) ln -s ../VERSION "${wt}/scripts/link" ;;
  esac
  git -C "${wt}" add -A
  git -C "${wt}" -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false commit -q -m tampered
  git -C "${wt}" -c tag.gpgSign=false tag -f "${tag}" >/dev/null
  git -C "${wt}" push -q -f origin "refs/tags/${tag}"
}

# $1 = install.sh | common.sh, $2 = URL, $3 = tag, $4 = SHA256SUMS pin.
# Prints the release directory; any failure exits non-zero with git's or
# the check's message on stderr.
fetch_with() {
  local cache
  cache=$(mktemp -d "${work}/cache.XXXXXX")
  if [[ "$1" == install.sh ]]; then
    SBOX_REPO_URL=$2 SBOX_GIT_CACHE="${cache}/git" SBOX_RELEASE_CACHE="${cache}/releases" bash -c '
      set -Eeuo pipefail
      source "$1"
      git_fetch_tag "$2" >&2
      export_checked_tree "$2" "$3"
    ' _ "${repo}/install.sh" "$3" "$4"
  else
    SBOX_GIT_URL=$2 SBOX_CONF="${cache}/none.conf" SBOX_GIT_CACHE="${cache}/git" SBOX_RELEASE_CACHE="${cache}/releases" bash -c '
      set -Eeuo pipefail
      source "$1"
      sbox_release_tree "$2"
    ' _ "${repo}/src/scripts/lib/common.sh" "$3"
  fi
}

for impl in install.sh common.sh; do
  dir=$(fetch_with "${impl}" "file://${mirror}" "${tag}" "${pin}" 2>"${work}/err") || {
    cat "${work}/err" >&2
    fail "${impl}: fetching ${tag} from a file:// mirror"
  }
  [[ -f "${dir}/.complete" && -f "${dir}/scripts/lib/common.sh" && "$(cat "${dir}/VERSION")" == "${tag}" ]] || fail "${impl}: the export of ${tag} is incomplete"
  (cd "${dir}" && sha256sum --quiet -c SHA256SUMS) || fail "${impl}: the export does not verify"
done
ok "install.sh and common.sh fetch and check a tag with git (file://)"

expect_fail() {
  local impl=$1 url=$2 t=$3 p=$4 want=$5 what=$6
  if fetch_with "${impl}" "${url}" "${t}" "${p}" >/dev/null 2>"${work}/err"; then
    fail "${impl}: ${what} was accepted"
  fi
  grep -q -- "${want}" "${work}/err" || {
    cat "${work}/err" >&2
    fail "${impl}: ${what}: expected '${want}'"
  }
  grep -q "${url}" "${work}/err" || fail "${impl}: ${what}: the error does not name the URL"
}
for impl in install.sh common.sh; do
  expect_fail "${impl}" "file://${mirror}" v9.9.9 "${pin}" "could not fetch the release tag v9.9.9" "a missing tag"
  expect_fail "${impl}" "file://${work}/nowhere.git" "${tag}" "${pin}" "could not fetch the release tag" "an unreachable URL"
done
# Only install.sh takes the pin from outside (its own line); common.sh trusts
# the pin inside the tag's install.sh.
expect_fail install.sh "file://${mirror}" "${tag}" "$(printf '0%.0s' {1..64})" "does not match the pin" "another SHA256SUMS pin"
for what in file sums extra link; do
  tamper "${what}"
  case "${what}" in
    file) want="do not match its SHA256SUMS" ;;
    sums) want="does not match the pin" ;;
    extra) want="does not list" ;;
    link) want="symbolic link or a submodule" ;;
  esac
  for impl in install.sh common.sh; do
    expect_fail "${impl}" "file://${mirror}" "${tag}" "${pin}" "${want}" "a mirror with a changed tag (${what})"
  done
done
ok "a missing tag, an unreachable URL and a changed file, SHA256SUMS, extra file or link fail closed"

# --repo-url: a fork sets its own URL once; the branch and the release carry it.
fork_url="https://git.example.com/someone/sbox-pack.git"
bash "${repo}/src/scripts/release.sh" --skip-check --repo-url "${fork_url}" v0.0.3-test >"${work}/fork.out" 2>&1 || {
  cat "${work}/fork.out" >&2
  fail "release.sh --repo-url failed"
}
grep -qx "SBOX_REPO_URL=\"${fork_url}\"   # any git server works" <(g show main:install.sh) || fail "--repo-url did not commit the URL on main"
[[ "$(g show v0.0.3-test:REPOSITORY)" == "${fork_url}" ]] || fail "REPOSITORY of v0.0.3-test is not the fork's URL"
grep -qx "SBOX_REPO_URL=\"${fork_url}\"   # any git server works" <(g show v0.0.3-test:install.sh) || fail "the release's install.sh lacks the fork's URL"
grep -qx 'SBOX_REF_PINNED="v0.0.3-test"' <(g show v0.0.3-test:install.sh) || fail "v0.0.3-test is not pinned"
[[ -z "$(g status --porcelain)" ]] || fail "--repo-url left the tree dirty"
if bash "${repo}/src/scripts/release.sh" --skip-check --repo-url 'https://x.example/a"b' v0.0.4-test >/dev/null 2>&1; then
  fail "--repo-url accepted a quote"
fi
ok "--repo-url sets the URL on the branch, in install.sh and REPOSITORY"

printf 'release tests passed\n'
