#!/usr/bin/env bash
# release.sh — build the release commit and annotated tag vX.Y.Z.
#
# How a release is trusted: install.sh carries exactly two baked-in values,
# the tag and the SHA256 of that tag's SHA256SUMS. SHA256SUMS lists every
# other file of the release with its SHA256; install.sh checks each file it
# downloads against it. install.sh itself cannot be listed (it contains
# SHA256SUMS's hash, so neither could be computed first). Whoever fetches
# install.sh from the tag gets the pins of that tag.
#
# Where the release commit lives: it is built in a temporary worktree on a
# detached HEAD taken from the current commit, and only the tag points at it.
# main therefore keeps the __SBOX_REF__ placeholders and never carries a
# SHA256SUMS that goes stale with the next change.
#
# Where the files go: main keeps the program in src/ (install.sh, README.md
# and docs/ stay at the top). The release commit moves src/* to the top, the
# layout every release has had: install.sh, sbox update (also the copy on
# servers installed earlier) and /opt/sbox-pack all read scripts/...,
# nginx/... there. So the layout on main can change without breaking a
# single installed server.
#
# Where servers fetch it from: SBOX_REPO_URL at the top of install.sh (any
# git server). The release carries that URL in the file REPOSITORY (listed in
# SHA256SUMS), the fallback of sbox_git_url on servers whose sbox.conf has no
# SBOX_GIT_URL line yet. A fork sets its own URL once with --repo-url (or by
# editing that line and committing it); nothing else names the server.
#
# Usage: src/scripts/release.sh [--dry-run] [--skip-check] [--repo-url URL] vX.Y.Z
#   --dry-run       build and verify the release tree, print the pins, then
#                   throw it away: no commit, no tag
#   --skip-check    do not run src/scripts/check.sh first (the release test uses it)
#   --repo-url URL  first set SBOX_REPO_URL in install.sh to URL and commit
#                   that on the current branch (a fork does this once)
#
# Afterwards: git push origin <branch> vX.Y.Z  (tags are never moved or re-used)
#
# Exit codes: 0 ok, 1 error, 2 usage.

set -Eeuo pipefail

script_path=$(readlink -f "${BASH_SOURCE[0]}")
# The repository's top (this file is src/scripts/release.sh).
ROOT=$(git -C "$(dirname "${script_path}")" rev-parse --show-toplevel 2>/dev/null) || {
  printf 'release: %s is not inside a git checkout\n' "${script_path}" >&2
  exit 1
}

usage() {
  cat <<'EOF'
Usage: src/scripts/release.sh [--dry-run] [--skip-check] [--repo-url URL] vX.Y.Z

Build the release commit for vX.Y.Z on a detached HEAD (main keeps the
placeholders): write VERSION, REPOSITORY and SHA256SUMS, pin install.sh to
the tag and to SHA256SUMS's hash, verify, commit, and create the annotated
tag. Servers fetch releases from SBOX_REPO_URL at the top of install.sh.

  --dry-run       build and verify, print the pins, commit and tag nothing
  --skip-check    do not run src/scripts/check.sh first
  --repo-url URL  set SBOX_REPO_URL in install.sh to URL and commit that on
                  the current branch first (for a fork or a move to another
                  git server)

Afterwards: git push origin <branch> vX.Y.Z
EOF
}

die() {
  printf 'release: %s\n' "$*" >&2
  exit 1
}

usage_error() {
  printf 'release: %s\n' "$*" >&2
  exit 2
}

log() {
  printf '%s\n' "$*"
}

RELEASE_DRY=0
SKIP_CHECK=0
REPO_URL=""
TAG=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -h | --help)
      usage
      exit 0
      ;;
    --dry-run)
      RELEASE_DRY=1
      shift
      ;;
    --skip-check)
      SKIP_CHECK=1
      shift
      ;;
    --repo-url)
      [[ $# -ge 2 ]] || usage_error "--repo-url needs a URL"
      REPO_URL=$2
      shift 2
      ;;
    --repo-url=*)
      REPO_URL=${1#--repo-url=}
      shift
      ;;
    -*)
      usage_error "unknown option: $1"
      ;;
    *)
      [[ -z "${TAG}" ]] || usage_error "give exactly one tag"
      TAG=$1
      shift
      ;;
  esac
done
[[ -n "${TAG}" ]] || usage_error "give the tag to create, e.g. v1.0.0"
# Same rule as install.sh and common.sh: a release tag, never a branch name.
[[ "${TAG}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+([.+-][A-Za-z0-9.]+)?$ ]] || usage_error "not a release tag: ${TAG} (expected vX.Y.Z, optionally -rc.1 or +test)"

cd "${ROOT}"
command -v git >/dev/null 2>&1 || die "git is required"
command -v sha256sum >/dev/null 2>&1 || die "sha256sum is required"
git rev-parse --is-inside-work-tree >/dev/null 2>&1 || die "${ROOT} is not a git checkout"
if [[ -n "$(git status --porcelain)" ]]; then
  die "the work tree has uncommitted or untracked files. A release is built from a commit; commit or stash first."
fi
if git rev-parse -q --verify "refs/tags/${TAG}" >/dev/null; then
  die "tag ${TAG} already exists. Tags are never moved; pick the next version."
fi
# The repository line at the top of install.sh. Only its value is replaced
# (the comment behind it stays), and only a plain URL is accepted: it ends up
# in a double-quoted shell string and in sbox.conf.
repo_url_line() {
  grep -E '^SBOX_REPO_URL="[^"]*"' "$1" || true
}
repo_url_of() {
  repo_url_line "$1" | sed -E 's/^SBOX_REPO_URL="([^"]*)".*$/\1/'
}
url_ok() {
  [[ "$1" =~ ^(https?|ssh|git|file)://[A-Za-z0-9._~:@/%+-]+$ || "$1" =~ ^[A-Za-z0-9._-]+@[A-Za-z0-9.-]+:[A-Za-z0-9._~/%+-]+$ ]]
}
[[ "$(repo_url_line install.sh | wc -l)" == 1 ]] || die "install.sh needs exactly one line SBOX_REPO_URL=\"...\" at its top."
if [[ -n "${REPO_URL}" ]]; then
  url_ok "${REPO_URL}" || usage_error "not a git URL this script accepts: ${REPO_URL}"
  if [[ "$(repo_url_of install.sh)" != "${REPO_URL}" ]]; then
    if [[ "${RELEASE_DRY}" == 1 ]]; then
      log "Dry run: would commit SBOX_REPO_URL=${REPO_URL} in install.sh on $(git rev-parse --abbrev-ref HEAD)."
    else
      rest=$(repo_url_line install.sh | sed -E 's/^SBOX_REPO_URL="[^"]*"//')
      while IFS= read -r line || [[ -n "${line}" ]]; do
        if [[ "${line}" =~ ^SBOX_REPO_URL=\"[^\"]*\" ]]; then
          printf 'SBOX_REPO_URL="%s"%s\n' "${REPO_URL}" "${rest}"
        else
          printf '%s\n' "${line}"
        fi
      done <install.sh >install.sh.new
      chmod --reference=install.sh install.sh.new
      mv -f install.sh.new install.sh
      git add install.sh
      git commit --quiet -m "install.sh: releases come from ${REPO_URL}" \
        -m "SBOX_REPO_URL, set by src/scripts/release.sh --repo-url before ${TAG}."
      log "Committed SBOX_REPO_URL=${REPO_URL} in install.sh on $(git rev-parse --abbrev-ref HEAD)."
    fi
  fi
fi
RELEASE_URL=${REPO_URL:-$(repo_url_of install.sh)}
url_ok "${RELEASE_URL}" || die "SBOX_REPO_URL in install.sh is not a git URL this script accepts: ${RELEASE_URL}"
# Only a hint: a release made for one server but pushed to another still
# installs, from the server its install.sh names.
origin=$(git remote get-url origin 2>/dev/null || true)
if [[ -n "${origin}" && "${origin%.git}" != "${RELEASE_URL%.git}" ]]; then
  log "Note: install.sh fetches releases from ${RELEASE_URL}, but origin is ${origin}. Servers installed from this release use ${RELEASE_URL} (change it with --repo-url)."
fi
grep -qx 'SBOX_REF_PINNED="__SBOX_REF__"' install.sh || die "install.sh on this commit is not unpinned (no __SBOX_REF__ line)."
grep -qx 'SBOX_SUMS_PINNED="__SBOX_SHA256SUMS__"' install.sh || die "install.sh on this commit is not unpinned (no __SBOX_SHA256SUMS__ line)."

if [[ "${SKIP_CHECK}" == 0 ]]; then
  log "Running src/scripts/check.sh."
  bash src/scripts/check.sh || die "src/scripts/check.sh failed. Nothing was released."
fi

BASE=$(git rev-parse HEAD)
WT=$(mktemp -d)
cleanup() {
  git -C "${ROOT}" worktree remove --force "${WT}" >/dev/null 2>&1 || rm -rf "${WT}"
  git -C "${ROOT}" worktree prune >/dev/null 2>&1 || true
}
trap cleanup EXIT
git worktree add --quiet --detach "${WT}" "${BASE}"
cd "${WT}"

# src/* to the top, where every release has the program (see the top).
if [[ -d src ]]; then
  shopt -s nullglob dotglob
  for p in src/*; do
    [[ ! -e "${p#src/}" ]] || die "src/${p#src/} would overwrite ${p#src/} at the top"
    git mv -- "${p}" "${p#src/}"
  done
  shopt -u nullglob dotglob
  rmdir src 2>/dev/null || die "src/ is not empty after moving its files to the top"
fi
[[ -f scripts/lib/common.sh ]] || die "no scripts/lib/common.sh at the top of the release tree"

printf '%s\n' "${TAG}" >VERSION
printf '%s\n' "${RELEASE_URL}" >REPOSITORY

# Every tracked file plus VERSION and REPOSITORY, except install.sh and
# SHA256SUMS (install.sh carries SHA256SUMS's hash, so it cannot be listed
# in it; that is why it carries the pins instead). Paths
# must be plain (install.sh reads SHA256SUMS with awk, split on spaces); the
# character set is the one sbox_assert_relpath in common.sh accepts.
mapfile -t FILES < <({ git ls-files; printf '%s\n' VERSION REPOSITORY; } | LC_ALL=C sort -u | grep -vx -e install.sh -e SHA256SUMS)
for f in "${FILES[@]}"; do
  [[ "${f}" =~ ^[A-Za-z0-9._@/-]+$ ]] || die "file name not allowed in a release: ${f}"
  [[ ! -L "${f}" ]] || die "symlinks are not allowed in a release: ${f}"
  [[ -f "${f}" ]] || die "listed but missing: ${f}"
done
sha256sum -- "${FILES[@]}" >SHA256SUMS
SUMS_SHA=$(sha256sum SHA256SUMS | awk '{ print $1 }')

# Write the two pins. Whole lines are replaced, so a placeholder that does not
# appear exactly once is an error rather than a silent miss.
pin_line() {
  local old=$1 new=$2 line count=0
  local -a out=()
  while IFS= read -r line || [[ -n "${line}" ]]; do
    if [[ "${line}" == "${old}" ]]; then
      out+=("${new}")
      count=$((count + 1))
    else
      out+=("${line}")
    fi
  done <install.sh
  ((count == 1)) || die "expected one line '${old}' in install.sh, found ${count}"
  printf '%s\n' "${out[@]}" >install.sh.new
  chmod --reference=install.sh install.sh.new
  mv -f install.sh.new install.sh
}
pin_line 'SBOX_REF_PINNED="__SBOX_REF__"' "SBOX_REF_PINNED=\"${TAG}\""
pin_line 'SBOX_SUMS_PINNED="__SBOX_SHA256SUMS__"' "SBOX_SUMS_PINNED=\"${SUMS_SHA}\""

# Verify the result with install.sh's own code: its CORE_FILES list and its
# verify_core_file function, sourced in a subshell (main does not run).
sha256sum --quiet -c SHA256SUMS || die "SHA256SUMS does not verify"
(
  unset SBOX_REPO_URL
  # shellcheck source=install.sh
  source ./install.sh
  [[ "${SBOX_REF_PINNED}" == "${TAG}" ]] || die "ref pin not written"
  [[ "$(cat REPOSITORY)" == "${SBOX_REPO_URL}" ]] || die "REPOSITORY does not match SBOX_REPO_URL"
  [[ "$(sha256sum SHA256SUMS | awk '{ print $1 }')" == "${SBOX_SUMS_PINNED}" ]] || die "SHA256SUMS pin does not match"
  for rel in "${CORE_FILES[@]}"; do
    verify_core_file "${rel}" "${rel}" SHA256SUMS
  done
) || die "the release tree does not verify. Nothing was committed."
if grep -q '  install\.sh$' SHA256SUMS; then
  die "install.sh must not be listed in SHA256SUMS"
fi

log "Release ${TAG} from ${BASE}:"
log "  SBOX_REF_PINNED=${TAG}"
log "  SBOX_SUMS_PINNED=${SUMS_SHA}"
log "  SBOX_REPO_URL=${RELEASE_URL}"
log "  ${#FILES[@]} files in SHA256SUMS"

if [[ "${RELEASE_DRY}" == 1 ]]; then
  log "--dry-run: nothing was committed or tagged."
  exit 0
fi

git add VERSION REPOSITORY SHA256SUMS install.sh
git commit --quiet -m "Release ${TAG}" -m "Pins install.sh to ${TAG} and SHA256SUMS ${SUMS_SHA}, with src/ moved to the top. Built by src/scripts/release.sh from ${BASE}."
git tag -a "${TAG}" -m "sbox-pack ${TAG}"
log "Tagged ${TAG} at $(git rev-parse --short HEAD) (not on any branch; the tag keeps it)."
log "Push it with: git push origin ${TAG}  (servers fetch it from ${RELEASE_URL})"
