#!/usr/bin/env bash
# test-release.sh — run src/scripts/release.sh in a scratch clone of the
# public files and check that the tag it makes is installable:
#   - src/ is moved to the top of the release (the layout every server reads)
#   - install.sh in the tag carries the tag and the hash of the tag's SHA256SUMS
#   - every CORE_FILES entry verifies with install.sh's own verify_core_file
#   - install.sh is not listed in SHA256SUMS (it cannot be)
#   - the branch keeps its placeholders and its commit; no worktree is left
#   - a second release of the same tag, a dirty tree and a branch name are refused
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
  if grep -q '  install\.sh$' SHA256SUMS; then
    exit 13
  fi
  bash -c '
    set -Eeuo pipefail
    source ./install.sh
    [[ "${SBOX_REF_PINNED}" == "$1" ]] || exit 21
    [[ "$(sha256sum SHA256SUMS | cut -d " " -f 1)" == "${SBOX_SUMS_PINNED}" ]] || exit 22
    pin_is_placeholder && exit 23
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
  json="[{\"name\": \"v0.1.0-rc.4\",\"commit\":{\"sha\":\"a\"}},{\"name\":\"v0.1.0-rc.5\"}]"
  [[ "$(tag_names <<<"${json}" | newest_tag)" == v0.1.0-rc.5 ]] || exit 35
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

printf 'release tests passed\n'
