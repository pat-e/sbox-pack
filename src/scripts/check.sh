#!/usr/bin/env bash
# check.sh — the gate before every pull request.
#
# Runs, in order:
#   1. bash -n and shellcheck -x on every shell script in the public tree
#   2. src/scripts/tests/test-registry.sh: library and registry (no root, no network);
#      lint-compose.sh on docker/compose.d and test-compose.sh (sbox-compose,
#      Docker app helpers); test-ssh-apply.sh, test-firewall.sh,
#      test-hostname.sh and test-backup.sh (stubs; the last one with a real 7z)
#   3. src/scripts/tests/test-release.sh: release.sh in a scratch clone (needs git)
#   4. src/scripts/tests/test-container.sh: install.sh dry runs in a throwaway
#      debian:13 container. Skipped when Docker is not usable or with
#      SBOX_CHECK_NO_DOCKER=1. SBOX_CHECK_FULL=1 adds one real install (slow,
#      downloads packages inside the container), test-update.sh (sbox update
#      from one scratch release to the next, served locally) and
#      test-applogin.sh (the apps' own logins, real images, Docker inside).
#   5. a private-data scan of every public file. The patterns are in
#      private/scan-patterns.txt, which is gitignored: a public list of
#      private names would publish exactly what it guards. Without that file
#      the scan is skipped with a warning; SBOX_CHECK_REQUIRE_PRIVATE=1 makes
#      that an error.
#   6. a secret scan of every public file for key material, password hashes
#      and API keys. It matches their shape, so docs may still name formats.
#
# "Public file" means what git would publish: tracked files plus untracked
# files that .gitignore does not exclude.
#
# Exit codes: 0 ok, 1 a check failed.

set -Eeuo pipefail

script_path=$(readlink -f "${BASH_SOURCE[0]}")
# The repository's top (this file is src/scripts/check.sh).
ROOT=$(cd "$(dirname "${script_path}")/../.." && pwd)
cd "${ROOT}"

SHELLCHECK_VERSION=v0.11.0
# sha256 of shellcheck-v0.11.0.linux.x86_64.tar.xz from the GitHub release.
SHELLCHECK_SHA256=8c3be12b05d5c177a04c29e3c78ce89ac86f1595681cab149b65b97c4e227198
PRIVATE_PATTERNS="${ROOT}/private/scan-patterns.txt"

die() {
  printf 'check: %s\n' "$*" >&2
  exit 1
}

# What git would publish, NUL-separated. Deleted-but-tracked files are dropped.
public_files() {
  command -v git >/dev/null 2>&1 || die "git is required: it decides which files are public."
  git rev-parse --is-inside-work-tree >/dev/null 2>&1 || die "${ROOT} is not a git checkout."
  local f
  while IFS= read -r -d '' f; do
    [[ -f "${f}" ]] && printf '%s\0' "${f}"
  done < <(git ls-files -z --cached --others --exclude-standard)
}

# A pinned shellcheck, cached per user (not in /tmp, where another user could
# plant a binary first). A shellcheck on PATH wins.
shellcheck_bin() {
  if command -v shellcheck >/dev/null 2>&1; then
    command -v shellcheck
    return 0
  fi
  local cache="${XDG_CACHE_HOME:-${HOME}/.cache}/sbox-pack/shellcheck-${SHELLCHECK_VERSION}"
  if [[ -x "${cache}/shellcheck" ]]; then
    printf '%s\n' "${cache}/shellcheck"
    return 0
  fi
  [[ "$(uname -m)" == x86_64 ]] || die "shellcheck is not installed, and there is no pinned download for $(uname -m)."
  local tmp url
  tmp=$(mktemp -d)
  url="https://github.com/koalaman/shellcheck/releases/download/${SHELLCHECK_VERSION}/shellcheck-${SHELLCHECK_VERSION}.linux.x86_64.tar.xz"
  if ! curl -fsSL -o "${tmp}/sc.tar.xz" "${url}"; then
    rm -rf "${tmp}"
    die "could not download shellcheck. Install it (e.g. apt install shellcheck)."
  fi
  if [[ "$(sha256sum "${tmp}/sc.tar.xz" | awk '{ print $1 }')" != "${SHELLCHECK_SHA256}" ]]; then
    rm -rf "${tmp}"
    die "the shellcheck download does not match its pinned sha256. Nothing was cached."
  fi
  tar -xJf "${tmp}/sc.tar.xz" -C "${tmp}" --strip-components=1
  install -d -m 0700 "${cache}"
  install -m 0755 "${tmp}/shellcheck" "${cache}/shellcheck"
  rm -rf "${tmp}"
  printf '%s\n' "${cache}/shellcheck"
}

# grep the given files; a match fails the check and is printed.
scan() {
  local label=$1
  shift
  local status
  set +e
  grep -n -I -E -i "$@"
  status=$?
  set -e
  if ((status == 0)); then
    die "${label}"
  fi
  if ((status > 1)); then
    die "the ${label} scan could not run (grep status ${status})."
  fi
}

mapfile -d '' -t PUBLIC < <(public_files)
((${#PUBLIC[@]} > 0)) || die "no public files found"

SCRIPTS=()
for f in "${PUBLIC[@]}"; do
  if [[ "${f}" == *.sh ]] || head -n 1 -- "${f}" | grep -Eq '^#!(/usr/bin/env bash|/bin/bash)'; then
    SCRIPTS+=("${f}")
  fi
done
((${#SCRIPTS[@]} > 0)) || die "no scripts found"

printf 'bash -n (%s files)\n' "${#SCRIPTS[@]}"
for f in "${SCRIPTS[@]}"; do
  bash -n "${f}" || die "bash -n failed: ${f}"
done

SC=$(shellcheck_bin)
printf 'shellcheck -x (%s)\n' "${SC}"
jobs=$(nproc 2>/dev/null || printf 4)
printf '%s\0' "${SCRIPTS[@]}" | xargs -0 -P "${jobs}" -n 4 "${SC}" -x || die "shellcheck failed"

# A function whose last line is `[[ test ]] && cmd` returns 1 when the test
# is false, whatever cmd is (even die), and under set -e that stops the
# caller without a message. shellcheck does not flag it; it made install.sh
# and sbox_assert_relpath exit silently. Use `if` there instead.
printf 'set -e function endings\n'
bad_endings=$(awk '
  /^[A-Za-z_][A-Za-z0-9_]*\(\) *\{/ { in_fn = 1; last = "" ; next }
  in_fn && /^}/ {
    if (last ~ /\]\][[:space:]]*&&/)
      printf "%s:%d: %s\n", FILENAME, FNR - 1, last
    in_fn = 0
    next
  }
  in_fn && !/^[[:space:]]*(#.*)?$/ { last = $0 }
' "${SCRIPTS[@]}")
[[ -z "${bad_endings}" ]] || die "functions ending in a bare && test (they fail under set -e):"$'\n'"${bad_endings}"

# Python (sbox-alert, sbox-health, dashboard, applogin): byte-compile, ruff
# when it is installed, and the unit tests. Bytecode goes to a scratch dir.
PYTHON=()
for f in "${PUBLIC[@]}"; do
  if [[ "${f}" == *.py ]] || head -n 1 -- "${f}" | grep -Eq '^#!(/usr/bin/python3|/usr/bin/env python3)'; then
    PYTHON+=("${f}")
  fi
done
if ((${#PYTHON[@]} > 0)); then
  printf 'python (%s files)\n' "${#PYTHON[@]}"
  pycache=$(mktemp -d)
  for f in "${PYTHON[@]}"; do
    PYTHONPYCACHEPREFIX="${pycache}" python3 -m py_compile "${f}" || die "python does not compile: ${f}"
  done
  if command -v ruff >/dev/null 2>&1; then
    ruff check --quiet --line-length 120 "${PYTHON[@]}" || die "ruff failed"
  else
    printf '  ruff is not installed; skipped (apt install ruff, or pipx install ruff)\n'
  fi
  for tests in src/scripts/tests src/dashboard/tests; do
    if ! out=$(PYTHONPYCACHEPREFIX="${pycache}" python3 -m unittest discover -s "${tests}" -p 'test_*.py' 2>&1); then
      printf '%s\n' "${out}" >&2
      die "python unit tests failed (${tests})"
    fi
    printf '  %s: %s\n' "${tests}" "$(grep -E '^Ran ' <<<"${out}")"
  done
  rm -rf "${pycache}"
fi

# The dashboard page's script: a syntax error there leaves the whole page
# empty, and no Python test would notice. node only parses it (--check).
printf 'dashboard page script\n'
if command -v node >/dev/null 2>&1; then
  js=$(mktemp --suffix=.js)
  python3 -c 'import re, sys; print(re.search(r"<script>(.*?)</script>", open(sys.argv[1]).read(), re.S).group(1))' \
    src/dashboard/static/index.html >"${js}"
  node --check "${js}" || { rm -f "${js}"; die "src/dashboard/static/index.html: the script does not parse"; }
  rm -f "${js}"
else
  printf '  node is not installed; skipped\n'
fi

# nginx app locations (nginx/apps/*.conf, and nginx/templates/*.conf, the
# version-specific variants installed in their place, e.g. SABnzbd 5.2's):
# each states whether it is authenticated, and one behind auth.conf must not
# use `return`, which runs before auth_request and would bypass the login
# (docs/apps/nginx.md). The one exception: `return 403;` only refuses
# (rtorrent.conf's CSRF check).
printf 'nginx location rules\n'
for f in "${PUBLIC[@]}"; do
  [[ "${f}" == src/nginx/apps/*.conf || "${f}" == src/nginx/templates/*.conf ]] || continue
  grep -Eqi '^[[:space:]]*#.*authenticated:' "${f}" || die "${f}: say in a comment whether it is authenticated (\"# Authenticated: yes|no, because ...\")."
  if grep -q 'snippets/auth.conf' "${f}" && grep -E '^[[:space:]]*return[[:space:]]' "${f}" | grep -Evq '^[[:space:]]*return[[:space:]]+403;[[:space:]]*$'; then
    die "${f}: 'return' in a location behind auth.conf bypasses the login. Proxy or serve files instead."
  fi
  # snippets/proxy.conf already sets proxy_read_timeout 300s and
  # proxy_http_version 1.1; nginx rejects a second copy in the same block.
  if awk '
    /^[[:space:]]*(#|$)/ { next }
    /\{/ { depth++; has_inc[depth] = 0; has_dup[depth] = 0 }
    /include[[:space:]]+snippets\/proxy\.conf;/ { has_inc[depth] = 1 }
    /^[[:space:]]*(proxy_read_timeout|proxy_http_version)[[:space:]]/ { has_dup[depth] = 1 }
    /\}/ {
      if (has_inc[depth] && has_dup[depth]) exit 1
      depth--
    }
  ' "${f}"; then :; else
    die "${f}: duplicates proxy_read_timeout or proxy_http_version already set in snippets/proxy.conf (write the proxy headers directly instead of including proxy.conf)."
  fi
done

# Compose fragments: 127.0.0.1-only ports, no host network, no privileged
# containers, no Docker socket (docker/README.md).
printf 'compose fragment rules\n'
FRAGMENTS=()
for f in "${PUBLIC[@]}"; do
  [[ "${f}" == src/docker/compose.d/*.yml ]] && FRAGMENTS+=("${f}")
done
if ((${#FRAGMENTS[@]} > 0)); then
  bash "${ROOT}/src/scripts/tests/lint-compose.sh" "${FRAGMENTS[@]}" || die "compose fragments break a rule"
fi

printf 'compose tests\n'
bash "${ROOT}/src/scripts/tests/test-compose.sh" || die "compose tests failed"

printf 'registry tests\n'
bash "${ROOT}/src/scripts/tests/test-registry.sh" || die "registry tests failed"

printf 'ssh apply tests\n'
bash "${ROOT}/src/scripts/tests/test-ssh-apply.sh" || die "ssh apply tests failed"

printf 'firewall tests\n'
bash "${ROOT}/src/scripts/tests/test-firewall.sh" || die "firewall tests failed"

printf 'hostname tests\n'
bash "${ROOT}/src/scripts/tests/test-hostname.sh" || die "hostname tests failed"

printf 'backup tests\n'
set +e
bash "${ROOT}/src/scripts/tests/test-backup.sh"
status=$?
set -e
case "${status}" in
  0) ;;
  77) printf '  skipped (no 7z here)\n' ;;
  *) die "backup tests failed" ;;
esac

printf 'release tests\n'
bash "${ROOT}/src/scripts/tests/test-release.sh" || die "release tests failed"

printf 'container tests\n'
if [[ "${SBOX_CHECK_NO_DOCKER:-0}" == 1 ]]; then
  printf '  skipped (SBOX_CHECK_NO_DOCKER=1)\n'
else
  container_args=()
  if [[ "${SBOX_CHECK_FULL:-0}" == 1 ]]; then
    container_args+=(--full)
  fi
  set +e
  bash "${ROOT}/src/scripts/tests/test-container.sh" "${container_args[@]+"${container_args[@]}"}"
  status=$?
  set -e
  case "${status}" in
    0) ;;
    77) printf '  skipped (Docker is not usable here)\n' ;;
    *) die "container tests failed" ;;
  esac
  if [[ "${SBOX_CHECK_FULL:-0}" == 1 ]]; then
    for t in test-update test-applogin; do
      set +e
      bash "${ROOT}/src/scripts/tests/${t}.sh"
      status=$?
      set -e
      case "${status}" in
        0 | 77) ;;
        *) die "${t} failed" ;;
      esac
    done
  fi
fi

printf 'private-data scan\n'
if [[ -f "${PRIVATE_PATTERNS}" ]]; then
  patterns=$(mktemp)
  trap 'rm -f "${patterns}"' EXIT
  grep -v -E '^[[:space:]]*(#|$)' "${PRIVATE_PATTERNS}" >"${patterns}" || true
  if [[ -s "${patterns}" ]]; then
    scan "public files contain private or server-specific text" -f "${patterns}" -- "${PUBLIC[@]}"
  else
    printf '  warning: %s has no patterns\n' "${PRIVATE_PATTERNS}"
  fi
elif [[ "${SBOX_CHECK_REQUIRE_PRIVATE:-0}" == 1 ]]; then
  die "${PRIVATE_PATTERNS} is missing (SBOX_CHECK_REQUIRE_PRIVATE=1)."
else
  printf '  warning: skipped, %s is missing\n' "${PRIVATE_PATTERNS}"
fi

printf 'secret scan\n'
SECRET_FILES=()
for f in "${PUBLIC[@]}"; do
  # This file holds the patterns themselves.
  [[ "${f}" == src/scripts/check.sh ]] && continue
  SECRET_FILES+=("${f}")
done
# The $ signs below are literal parts of the hash formats, not expansions.
# shellcheck disable=SC2016
scan "public files contain key material, a password hash or an API key" \
  -e '-----BEGIN ([A-Z0-9]+ )*PRIVATE KEY( BLOCK)?-----' \
  -e '\$apr1\$[./0-9A-Za-z]{1,8}\$[./0-9A-Za-z]{22}' \
  -e '\$2[aby]\$[0-9]{2}\$[./0-9A-Za-z]{53}' \
  -e '\$[56]\$[^$[:space:]]{1,16}\$[./0-9A-Za-z]{43}' \
  -e '\$y\$[./0-9A-Za-z]+\$[./0-9A-Za-z]+\$[./0-9A-Za-z]{43}' \
  -e '\$argon2(id|i|d)\$v=[0-9]+\$m=[0-9]+,t=[0-9]+,p=[0-9]+\$[./0-9A-Za-z+]+\$[./0-9A-Za-z+]+' \
  -e '(PrivateKey|PresharedKey)[[:space:]]*=[[:space:]]*[A-Za-z0-9+/]{43}=' \
  -e "(api[_-]?key)[\"'>[:space:]]*[:=]?[\"'[:space:]]*[0-9a-f]{32}" \
  -e 'gh[pousr]_[A-Za-z0-9]{36}' \
  -- "${SECRET_FILES[@]}"

printf 'check: ok\n'
