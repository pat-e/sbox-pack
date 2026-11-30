#!/usr/bin/env bash
# lib/rtorrent.sh — build and install rTorrent and ruTorrent from their
# creators' GitHub releases. Sourced (after common.sh) by
# scripts/install/rtorrent.sh and scripts/update/rtorrent.sh.
#
# Versions: the newest release of rakshasa/rtorrent (whose release also
# carries the matching libtorrent tarball) and of Novik/ruTorrent, unless a
# tag is given (SBOX_RTORRENT_TAG / SBOX_RUTORRENT_TAG, or the update
# script's --rtorrent / --rutorrent). This follows upstream instead of a
# version pinned in sbox-pack (maintainer's decision, 2026-11-30), so these
# two downloads are the one part of an install that is not covered by
# sbox-pack's SHA256SUMS. What is checked instead:
#   - rTorrent and libtorrent: the SHA-256 digest GitHub publishes for each
#     release asset (API field "digest"), compared before anything is unpacked
#   - ruTorrent publishes no assets, only the tag's source archive, so that
#     download relies on HTTPS to github.com alone
#   - tags must look like vX.Y.Z; nothing else is fetched
#
# Layout on the server:
#   /usr/local/bin/rtorrent        one binary (libtorrent linked statically);
#                                  the one before it is rtorrent.prev
#   /srv/rutorrent                 the release tree, root-owned; the one before
#                                  it is /srv/rutorrent.prev
#   /srv/rutorrent/conf/config.local.php   sbox-pack's settings (rendered)
#   /var/lib/rutorrent             profiles (settings, stored torrents,
#                                  loginmgr credentials), outside the web root
#   /var/lib/sbox-pack/rtorrent.versions   the installed tags

SBOX_RT_BIN="${SBOX_RT_BIN:-/usr/local/bin/rtorrent}"
SBOX_RU_DIR="${SBOX_RU_DIR:-/srv/rutorrent}"
SBOX_RU_PROFILES="${SBOX_RU_PROFILES:-/var/lib/rutorrent}"
SBOX_RT_VERSIONS="${SBOX_RT_VERSIONS:-/var/lib/sbox-pack/rtorrent.versions}"
# shellcheck disable=SC2034 # used by install/rtorrent.sh, which sources this file
SBOX_RT_BUILD_DEPS=(build-essential pkg-config libssl-dev zlib1g-dev libcurl4-openssl-dev libncurses-dev libsystemd-dev)
SBOX_GITHUB_API="${SBOX_GITHUB_API:-https://api.github.com}"

sbox_rt_tag_ok() {
  [[ "$1" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]
}

# GET a GitHub API path, JSON on stdout.
_sbox_rt_api() {
  curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 15 --max-time 60 \
    -H 'Accept: application/vnd.github+json' -H 'X-GitHub-Api-Version: 2022-11-28' \
    "${SBOX_GITHUB_API}/$1"
}

# The newest release tag of owner/repo (GitHub's "latest": no drafts, no
# pre-releases).
sbox_rt_latest_tag() {
  local repo=$1 json tag
  json=$(_sbox_rt_api "repos/${repo}/releases/latest") || die "could not ask GitHub for the latest release of ${repo}."
  tag=$(python3 -c 'import json, sys; print(json.load(sys.stdin)["tag_name"])' <<<"${json}") || die "GitHub's answer for ${repo} has no tag_name."
  sbox_rt_tag_ok "${tag}" || die "the latest release of ${repo} is '${tag}', which does not look like vX.Y.Z. Nothing was downloaded."
  printf '%s\n' "${tag}"
}

# The installed tag of rtorrent or rutorrent ("" when none).
sbox_rt_installed_tag() {
  local key=$1
  if [[ -f "${SBOX_RT_VERSIONS}" ]]; then
    sbox_conf_get "${key}" "${SBOX_RT_VERSIONS}" 2>/dev/null || true
  fi
}

sbox_rt_record_tag() {
  local key=$1 tag=$2
  if sbox_dry_run; then
    log "Would record ${key}=${tag} in ${SBOX_RT_VERSIONS}."
    return 0
  fi
  [[ -f "${SBOX_RT_VERSIONS}" ]] || install -D -m 0644 /dev/null "${SBOX_RT_VERSIONS}"
  sbox_conf_set "${key}" "${tag}" "${SBOX_RT_VERSIONS}"
}

# Download one asset of an rTorrent release into $3 and check it against
# the digest GitHub lists for it.
_sbox_rt_fetch_asset() {
  local tag=$1 name=$2 dest=$3 json want got url
  json=$(_sbox_rt_api "repos/rakshasa/rtorrent/releases/tags/${tag}") || die "could not read the release ${tag} of rakshasa/rtorrent."
  read -r want url < <(NAME="${name}" python3 -c '
import json, os, sys
for a in json.load(sys.stdin).get("assets", []):
    if a.get("name") == os.environ["NAME"]:
        print(a.get("digest") or "-", a.get("browser_download_url") or "-")
        break
' <<<"${json}") || true
  [[ -n "${want:-}" && "${want}" == sha256:* ]] || die "release ${tag} has no ${name} with a sha256 digest. Nothing was built."
  [[ "${url}" == https://github.com/rakshasa/rtorrent/releases/download/"${tag}"/"${name}" ]] || die "unexpected download URL for ${name}: ${url}"
  log "Downloading ${name} (${tag})."
  curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 15 --max-time 600 -o "${dest}" "${url}" || die "download failed: ${url}"
  got="sha256:$(sha256sum "${dest}" | awk '{ print $1 }')"
  [[ "${got}" == "${want}" ]] || die "${name} does not match GitHub's digest (${want}, got ${got}). Nothing was built."
  log "${name}: ${got} matches GitHub's digest."
}

# Build libtorrent (static, in the work dir) and rTorrent for a tag; prints
# the path of the new rtorrent binary. Takes a minute or two.
sbox_rt_build() {
  local tag=$1 work=$2 version=${1#v} jobs
  jobs=$(nproc 2>/dev/null || echo 2)
  _sbox_rt_fetch_asset "${tag}" "libtorrent-${version}.tar.gz" "${work}/libtorrent.tar.gz"
  _sbox_rt_fetch_asset "${tag}" "rtorrent-${version}.tar.gz" "${work}/rtorrent.tar.gz"
  tar -xzf "${work}/libtorrent.tar.gz" -C "${work}"
  tar -xzf "${work}/rtorrent.tar.gz" -C "${work}"
  log "Building libtorrent ${version} (static, log: ${work}/build.log)."
  (
    cd "${work}/libtorrent-${version}"
    ./configure --prefix="${work}/prefix" --disable-shared --enable-static --disable-debug
    make -j"${jobs}"
    make install
  ) >>"${work}/build.log" 2>&1 || {
    tail -n 30 "${work}/build.log" >&2
    die "building libtorrent ${version} failed; the installed rTorrent is unchanged."
  }
  log "Building rTorrent ${version} (XMLRPC via tinyxml2, systemd socket activation)."
  (
    cd "${work}/rtorrent-${version}"
    PKG_CONFIG_PATH="${work}/prefix/lib/pkgconfig" ./configure --prefix=/usr/local \
      --with-xmlrpc-tinyxml2 --with-systemd --disable-debug
    make -j"${jobs}"
  ) >>"${work}/build.log" 2>&1 || {
    tail -n 30 "${work}/build.log" >&2
    die "building rTorrent ${version} failed; the installed rTorrent is unchanged."
  }
  local bin="${work}/rtorrent-${version}/src/rtorrent"
  "${bin}" -h 2>/dev/null | grep -q "version ${version}" || die "the new rtorrent binary does not report version ${version}."
  printf '%s\n' "${bin}"
}

# Put a built binary in place; the old one stays as rtorrent.prev.
sbox_rt_install_binary() {
  local bin=$1
  if [[ -f "${SBOX_RT_BIN}" ]]; then
    cp -a -- "${SBOX_RT_BIN}" "${SBOX_RT_BIN}.prev"
  fi
  install -s -m 0755 -o root -g root "${bin}" "${SBOX_RT_BIN}.new"
  mv -f -- "${SBOX_RT_BIN}.new" "${SBOX_RT_BIN}"
  local old
  old=$(sbox_rt_installed_tag RTORRENT)
  [[ -z "${old}" ]] || sbox_rt_record_tag RTORRENT_PREV "${old}"
  log "Installed ${SBOX_RT_BIN} ($("${SBOX_RT_BIN}" -h 2>/dev/null | head -n 1))."
}

# Build and install rTorrent for a tag (dry run: only say so).
sbox_rt_install() {
  local tag=$1 work bin
  sbox_rt_tag_ok "${tag}" || die "not a release tag: ${tag}"
  if sbox_dry_run; then
    log "Would build and install rTorrent ${tag} from github.com/rakshasa/rtorrent."
    return 0
  fi
  work=$(mktemp -d /var/tmp/sbox-rtorrent.XXXXXX)
  bin=$(sbox_rt_build "${tag}" "${work}")
  sbox_rt_install_binary "${bin}"
  rm -rf -- "${work}"
  sbox_rt_record_tag RTORRENT "${tag}"
}

# Unpack a ruTorrent release next to the live tree, add the rendered
# config.local.php ($2), and swap it in; the old tree stays as .prev.
sbox_ru_install() {
  local tag=$1 local_conf=$2 work top
  sbox_rt_tag_ok "${tag}" || die "not a release tag: ${tag}"
  if sbox_dry_run; then
    log "Would install ruTorrent ${tag} from github.com/Novik/ruTorrent into ${SBOX_RU_DIR}."
    return 0
  fi
  work=$(mktemp -d /var/tmp/sbox-rutorrent.XXXXXX)
  log "Downloading ruTorrent ${tag}."
  curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 15 --max-time 300 -o "${work}/ru.tar.gz" \
    "https://github.com/Novik/ruTorrent/archive/refs/tags/${tag}.tar.gz" || die "download of ruTorrent ${tag} failed."
  tar -xzf "${work}/ru.tar.gz" -C "${work}" --no-same-owner
  top="${work}/ruTorrent-${tag#v}"
  [[ -f "${top}/php/rtorrent.php" && -f "${top}/conf/config.php" ]] || die "the ruTorrent ${tag} archive does not look like ruTorrent."
  rm -rf -- "${top}/tests" "${top}/share"
  install -m 0640 -o root -g www-data "${local_conf}" "${top}/conf/config.local.php"
  chown -R root:root "${top}"
  chgrp www-data "${top}/conf/config.local.php"
  chmod -R u=rwX,go=rX "${top}"
  chmod 0640 "${top}/conf/config.local.php"
  rm -rf -- "${SBOX_RU_DIR}.new"
  mv -- "${top}" "${SBOX_RU_DIR}.new"
  if [[ -d "${SBOX_RU_DIR}" ]]; then
    rm -rf -- "${SBOX_RU_DIR}.prev"
    mv -- "${SBOX_RU_DIR}" "${SBOX_RU_DIR}.prev"
    local old
    old=$(sbox_rt_installed_tag RUTORRENT)
    [[ -z "${old}" ]] || sbox_rt_record_tag RUTORRENT_PREV "${old}"
  fi
  mv -- "${SBOX_RU_DIR}.new" "${SBOX_RU_DIR}"
  rm -rf -- "${work}"
  sbox_rt_record_tag RUTORRENT "${tag}"
  log "Installed ruTorrent ${tag} in ${SBOX_RU_DIR}."
}

# sbox-pack's conf/config.local.php for the master user, into file $1.
sbox_ru_render_local_conf() {
  local dest=$1 content user home
  user=$(master_user)
  home=$(sbox_master_home)
  content=$(<"$(sbox_root)/rtorrent/config.local.php")
  content=${content//@MASTER@/${user}}
  content=${content//@HOME@/${home}}
  if [[ "${content}" =~ @[A-Z][A-Z0-9_]*@ ]]; then
    die "rtorrent/config.local.php: placeholder ${BASH_REMATCH[0]} has no value"
  fi
  printf '%s\n' "${content}" >"${dest}"
}

# PHP's major.minor version; Debian's php-fpm socket is /run/php/phpX.Y-fpm.sock.
sbox_php_fpm_version() {
  php -r 'echo PHP_MAJOR_VERSION.".".PHP_MINOR_VERSION;'
}
