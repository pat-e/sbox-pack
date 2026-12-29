# shellcheck shell=bash
# lib/web.sh — Web side: Authelia and its OIDC clients (SFTPGo, qui), nginx (site rendering,
# self-signed certificates, reload), vsftpd's config and the rTorrent htpasswd
# sync and add-only door.
#
# Loaded by scripts/lib/common.sh (at its end), never sourced on its own: it
# defines functions and defaults only and uses the core helpers (log, die,
# sbox_run, sbox_install_file, ...) from common.sh.

# ---------------------------------------------------------------------------
# rtorrent app (a container with its own nginx). ruTorrent's browser UI on
# 127.0.0.1:8080 trusts host nginx + Authelia, so rutorrent.htpasswd is kept
# empty (0 bytes, which tells the container to drop its own Basic Auth prompt).
# XMLRPC (rtorrent:8000/RPC2) and WebDAV keep copies of the master's htpasswd
# file so Sonarr and Prowlarr still authenticate on the Compose network.
# ---------------------------------------------------------------------------

sbox_rtorrent_passwd_refresh() {
  sbox_marker_installed rtorrent || [[ "${SBOX_RT_INSTALLING:-0}" == 1 ]] || return 0
  local user group src dir f
  user=$(master_user)
  src="/etc/htpasswd.d/htpasswd.${user}"
  dir="$(sbox_docker_dir)/rtorrent/passwd"
  if sbox_dry_run; then
    log "Would keep ${dir}/rutorrent.htpasswd empty (Authelia guards /rutorrent/) and copy ${src} to ${dir}/{rpc,webdav}.htpasswd."
    return 0
  fi
  [[ -f "${src}" ]] || die "${src} is missing (the nginx app creates it)."
  group=$(id -gn "${user}")
  [[ -d "${dir}" ]] || sbox_master_dir "${dir}"
  [[ ! -L "${dir}/rutorrent.htpasswd" ]] || die "refusing to write ${dir}/rutorrent.htpasswd: it is a symlink"
  if [[ ! -f "${dir}/rutorrent.htpasswd" || -s "${dir}/rutorrent.htpasswd" ]]; then
    install -m 0600 -o "${user}" -g "${group}" /dev/null "${dir}/rutorrent.htpasswd"
  fi
  for f in rpc webdav; do
    if ! cmp -s "${src}" "${dir}/${f}.htpasswd"; then
      [[ ! -L "${dir}/${f}.htpasswd" ]] || die "refusing to write ${dir}/${f}.htpasswd: it is a symlink"
      install -m 0600 -o "${user}" -g "${group}" "${src}" "${dir}/${f}.htpasswd"
    fi
  done
}

# ---------------------------------------------------------------------------
# ruTorrent add-only door (/rtorrent-add/php/addtorrent.php) for browser
# add-ons like Torrent to Web. Uses a dedicated random bcrypt token in
# /etc/htpasswd.d/rtorrent-add (never the master password) and writes the
# connection details to ~/rtorrent-door.txt (0600, owned by the master user).
# Managed via `sudo sbox rtorrent add-door on|off|rotate|status`.
# ---------------------------------------------------------------------------

SBOX_RT_DOOR_CONF="${SBOX_RT_DOOR_CONF:-/etc/nginx/apps/rtorrent-add.conf}"
SBOX_RT_DOOR_HT="${SBOX_RT_DOOR_HT:-/etc/htpasswd.d/rtorrent-add}"
SBOX_RT_DOOR_FILE="rtorrent-door.txt"

sbox_rtorrent_add_door_write_txt() {
  local user=$1 home=$2 host=$3 token=$4 f
  f="${home}/${SBOX_RT_DOOR_FILE}"
  # shellcheck disable=SC2016
  cat <<EOF | runuser -u "${user}" -- sh -c 'umask 077; cat >"$1.tmp" && mv -f "$1.tmp" "$1"' sh "${f}"
sbox-pack: ruTorrent add-only door (for Torrent to Web)
=======================================================
This file holds a dedicated app token (mode 0600, readable only by ${user}).
It is NOT your master password and works ONLY on /rtorrent-add/php/addtorrent.php
to add torrents or magnet links (no torrent list, no delete, no settings).

Browser add-on settings (DASPRiD/Torrent-to-Web):
  Client:    ruTorrent
  URL:       https://${host}/rtorrent-add
  Username:  ${user}
  Password:  ${token}

Manage this door:
  Status:    sudo sbox rtorrent add-door status
  New token: sudo sbox rtorrent add-door rotate
  Disable:   sudo sbox rtorrent add-door off
EOF
}

sbox_rtorrent_add_door_on() {
  local mode=${1:-on} user home host token="" tmp root
  user=$(master_user)
  home=$(sbox_master_home)
  host=$(sbox_web_host)
  root=$(sbox_root)
  if sbox_dry_run; then
    log "Would enable ${SBOX_RT_DOOR_CONF} with a dedicated app token in ${SBOX_RT_DOOR_HT} and ~/${SBOX_RT_DOOR_FILE}."
    return 0
  fi
  install -d -m 0750 -o root -g www-data /etc/htpasswd.d
  # Ensure conf.d/sbox-rutorrent.conf (with the rate-limit zone) is up to date.
  sbox_install_file "${root}/nginx/conf.d/sbox-rutorrent.conf" /etc/nginx/conf.d/sbox-rutorrent.conf 0644
  if [[ "${mode}" == rotate || ! -f "${SBOX_RT_DOOR_HT}" || ! -f "${home}/${SBOX_RT_DOOR_FILE}" ]]; then
    token=$(openssl rand -base64 24 | tr -d '/+=')
    tmp=$(mktemp)
    printf '%s\n' "${token}" | htpasswd -i -B -c "${tmp}" "${user}" >/dev/null 2>&1 || {
      rm -f -- "${tmp}"
      token=""
      die "htpasswd could not write ${SBOX_RT_DOOR_HT}."
    }
    install -m 0640 -o root -g www-data "${tmp}" "${SBOX_RT_DOOR_HT}"
    rm -f -- "${tmp}"
    sbox_rtorrent_add_door_write_txt "${user}" "${home}" "${host}" "${token}"
    # Print to stdout (never via `log`) so the token stays out of install.log.
    if [[ "${mode}" == rotate || "${SBOX_RT_DOOR_SHOW:-0}" == 1 ]]; then
      printf '\nruTorrent add-only door (saved in ~/%s, mode 0600):\n' "${SBOX_RT_DOOR_FILE}"
      printf '  URL:       https://%s/rtorrent-add\n' "${host}"
      printf '  Username:  %s\n' "${user}"
      printf '  Password:  %s\n\n' "${token}"
    fi
    token=""
  fi
  sbox_install_file "${root}/nginx/apps/rtorrent-add.conf" "${SBOX_RT_DOOR_CONF}" 0644
  sbox_nginx_reload
  sbox_note "ruTorrent add-only door (for Torrent to Web): https://${host}/rtorrent-add (token in ~/${SBOX_RT_DOOR_FILE}, 0600). Rotate or disable: sudo sbox rtorrent add-door rotate|off"
}

sbox_rtorrent_add_door_off() {
  local user home f
  user=$(master_user)
  home=$(sbox_master_home)
  f="${home}/${SBOX_RT_DOOR_FILE}"
  if sbox_dry_run; then
    log "Would remove ${SBOX_RT_DOOR_CONF}, ${SBOX_RT_DOOR_HT} and ${f}."
    return 0
  fi
  local reload=0
  if [[ -f "${SBOX_RT_DOOR_CONF}" ]]; then
    rm -f -- "${SBOX_RT_DOOR_CONF}"
    reload=1
  fi
  rm -f -- "${SBOX_RT_DOOR_HT}"
  if [[ -e "${f}" || -L "${f}" ]]; then
    runuser -u "${user}" -- rm -f -- "${f}" 2>/dev/null || true
  fi
  if ((reload)); then
    sbox_nginx_reload
  fi
  log "ruTorrent add-only door disabled (/rtorrent-add/ removed, token deleted)."
}

sbox_rtorrent_add_door_status() {
  local user home host state="disabled" txt_state="absent"
  user=$(master_user)
  home=$(sbox_master_home)
  host=$(sbox_web_host)
  if [[ -f "${SBOX_RT_DOOR_CONF}" && -f "${SBOX_RT_DOOR_HT}" ]]; then
    state="enabled"
  fi
  if [[ -f "${home}/${SBOX_RT_DOOR_FILE}" ]]; then
    txt_state="present"
  fi
  printf 'ruTorrent add-only door: %s\n' "${state}"
  printf 'URL:                     https://%s/rtorrent-add\n' "${host}"
  printf 'Username:                %s\n' "${user}"
  printf 'Credentials file:        %s (%s)\n' "${home}/${SBOX_RT_DOOR_FILE}" "${txt_state}"
}

# ---------------------------------------------------------------------------
# Authelia (bare-metal web auth manager, part of the nginx app).
# Installed from Authelia's official Debian APT repo, runs as authelia.service
# on 127.0.0.1:9091 under /authelia. Secrets live in /etc/sbox-pack/
# authelia-secrets.conf (0600 root:root) and are rendered into
# /etc/authelia/configuration.yml (0440 authelia:authelia) without tracking or
# printing diffs. Passwords are always hashed via stdin/PTY, never in argv.
# ---------------------------------------------------------------------------

SBOX_AUTHELIA_FPR="192085915BD608A458AC58DCE461FA1531286EEA"
SBOX_AUTHELIA_KEY_URL="https://www.authelia.com/keys/authelia-security.gpg"
# Paths can be pointed elsewhere by tests (test-hostname.sh); the defaults are
# the only values a server uses.
SBOX_AUTHELIA_CONF="${SBOX_AUTHELIA_CONF:-/etc/authelia/configuration.yml}"
SBOX_AUTHELIA_USERS="${SBOX_AUTHELIA_USERS:-/etc/authelia/users_database.yml}"
SBOX_AUTHELIA_SECRETS="${SBOX_AUTHELIA_SECRETS:-/etc/sbox-pack/authelia-secrets.conf}"
SBOX_AUTHELIA_JWKS="${SBOX_AUTHELIA_JWKS:-/etc/authelia/oidc-jwks.pem}"

sbox_authelia_as_user() {
  runuser -u authelia -- "$@"
}

sbox_authelia_policy() {
  local p
  p=$(sbox_conf_get SBOX_AUTHELIA_POLICY 2>/dev/null || true)
  if [[ "${p}" == two_factor ]]; then
    printf 'two_factor\n'
  else
    printf 'one_factor\n'
  fi
}

sbox_authelia_has_totp() {
  local user=$1 out
  [[ -f "${SBOX_AUTHELIA_CONF}" ]] || return 1
  getent passwd authelia >/dev/null 2>&1 || return 1
  out=$(sbox_authelia_as_user authelia storage user totp export uri --config "${SBOX_AUTHELIA_CONF}" 2>/dev/null || true)
  grep -Eq "^otpauth://totp/([^?]*:)?${user}\?" <<<"${out}"
}

sbox_authelia_totp_delete() {
  local user=$1
  [[ -f "${SBOX_AUTHELIA_CONF}" ]] || return 0
  sbox_authelia_migrate_db
  sbox_authelia_as_user authelia storage user totp delete "${user}" --config "${SBOX_AUTHELIA_CONF}" >/dev/null 2>&1 || true
}

sbox_authelia_migrate_db() {
  if sbox_dry_run; then
    log "Would initialize /var/lib/authelia/db.sqlite3 schema."
    return 0
  fi
  install -d -m 0750 -o authelia -g authelia /var/lib/authelia
  local out rc=0
  out=$(sbox_authelia_as_user authelia storage migrate up --config "${SBOX_AUTHELIA_CONF}" 2>&1) || rc=$?
  if ((rc != 0)) && ! grep -q "schema already up to date" <<<"${out}"; then
    die "authelia storage migrate up failed: ${out}"
  fi
}

sbox_authelia_install_pkg() {
  local root
  root=$(sbox_root)
  sbox_install_keyring "${SBOX_AUTHELIA_KEY_URL}" /etc/apt/keyrings/authelia.gpg "${SBOX_AUTHELIA_FPR}"
  sbox_install_file "${root}/authelia/authelia.sources" /etc/apt/sources.list.d/sbox-authelia.sources 0644
  # Authelia's postinst invokes systemd-sysusers and systemd-tmpfiles. Real
  # Debian 13 hosts ship them with systemd; minimal containers need the
  # standalone helpers so dpkg --configure succeeds.
  if ! command -v systemd-sysusers >/dev/null 2>&1; then
    pkg_install systemd-standalone-sysusers systemd-standalone-tmpfiles
  fi
  sbox_pkg_update || die "apt-get update failed after adding Authelia's repository."
  pkg_install authelia qrencode python3 || die "installing authelia failed."
  if ! sbox_dry_run; then
    install -d -m 0750 -o authelia -g authelia /var/lib/authelia
  fi
  sbox_install_file "${root}/authelia/authelia.service.d-sbox.conf" /etc/systemd/system/authelia.service.d/sbox.conf 0644
  sbox_systemctl daemon-reload
}

# Authelia's PBKDF2-SHA512 digest of the secret on stdin (310000 rounds, the
# `$pbkdf2-sha512$<rounds>$<salt>$<hash>` form with passlib's base64: "." for
# "+", no padding), the way Authelia wants an OIDC client_secret. Computed in
# Python so the secret never lands in an argument list (authelia crypto hash
# generate takes it as --password only); `authelia crypto hash validate`
# accepts the result (checked by test-container.sh).
sbox_authelia_pbkdf2_stdin() {
  # shellcheck disable=SC2016 # the "$" signs belong to the Python program
  python3 -I -c '
import base64, hashlib, os, sys
pw = sys.stdin.readline().rstrip("\r\n")
if not pw:
    sys.exit(1)
salt = os.urandom(16)
rounds = 310000
digest = hashlib.pbkdf2_hmac("sha512", pw.encode(), salt, rounds, 64)
def ab64(b):
    return base64.b64encode(b).decode().rstrip("=").replace("+", ".")
print("$pbkdf2-sha512$%d$%s$%s" % (rounds, ab64(salt), ab64(digest)))
'
}

# One KEY=value line of the secrets file ("" when the key is missing). The
# file is read by key, never sourced: the PBKDF2 digest holds "$" characters.
_sbox_authelia_secret_get() {
  sed -n "s/^$1=//p" "${SBOX_AUTHELIA_SECRETS}" | tail -n 1
}

# The secrets file: session, storage and reset-JWT secrets (the first three
# ever created) plus the OpenID Connect ones (hmac secret, SFTPGo's and qui's
# client secrets and their PBKDF2 digests). A file from an older release only gets the
# keys it lacks appended; nothing it already holds is replaced (a new
# storage key would make Authelia's database unreadable). The OIDC signing key
# /etc/authelia/oidc-jwks.pem (RSA 2048, authelia:authelia 0440) is made once.
sbox_authelia_ensure_secrets() {
  if sbox_dry_run; then
    log "Would ensure Authelia secrets in ${SBOX_AUTHELIA_SECRETS} (0600 root:root) and ${SBOX_AUTHELIA_JWKS}."
    return 0
  fi
  install -d -m 0755 "$(dirname "${SBOX_AUTHELIA_SECRETS}")"
  local tmp key app csecret hash
  tmp=$(mktemp)
  (
    umask 077
    if [[ -f "${SBOX_AUTHELIA_SECRETS}" ]]; then
      cat -- "${SBOX_AUTHELIA_SECRETS}" >"${tmp}"
      [[ ! -s "${tmp}" || "$(tail -c 1 "${tmp}")" == "" ]] || printf '\n' >>"${tmp}"
    else
      : >"${tmp}"
    fi
  )
  local before
  before=$(cksum <"${tmp}")
  for key in AUTHELIA_SESSION_SECRET AUTHELIA_STORAGE_KEY AUTHELIA_JWT_SECRET AUTHELIA_OIDC_HMAC_SECRET; do
    grep -q "^${key}=." "${tmp}" || printf '%s=%s\n' "${key}" "$(openssl rand -hex 48)" >>"${tmp}"
  done
  # One client secret and its digest per app that signs in through Authelia.
  for app in SFTPGo qui; do
    key="AUTHELIA_${app^^}_CLIENT_SECRET"
    grep -q "^${key}=." "${tmp}" || printf '%s=%s\n' "${key}" "$(openssl rand -hex 32)" >>"${tmp}"
    grep -q "^${key}_HASH=." "${tmp}" && continue
    csecret=$(sed -n "s/^${key}=//p" "${tmp}" | tail -n 1)
    hash=$(printf '%s\n' "${csecret}" | sbox_authelia_pbkdf2_stdin) || die "could not hash the ${app} client secret."
    [[ "${hash}" == \$pbkdf2-sha512\$* ]] || die "unexpected PBKDF2 digest for the ${app} client secret."
    printf '%s_HASH=%s\n' "${key}" "${hash}" >>"${tmp}"
  done
  if [[ ! -f "${SBOX_AUTHELIA_SECRETS}" || "$(cksum <"${tmp}")" != "${before}" ]]; then
    install -m 0600 -o root -g root "${tmp}" "${SBOX_AUTHELIA_SECRETS}"
  else
    chmod 0600 "${SBOX_AUTHELIA_SECRETS}"
  fi
  rm -f -- "${tmp}"
  if [[ ! -f "${SBOX_AUTHELIA_JWKS}" ]]; then
    getent passwd authelia >/dev/null 2>&1 || die "the authelia user does not exist yet (install the package first)."
    install -d -m 0755 -o authelia -g authelia "$(dirname "${SBOX_AUTHELIA_JWKS}")"
    tmp=$(mktemp)
    openssl genrsa -out "${tmp}" 2048 >/dev/null 2>&1 || die "openssl could not create the OpenID Connect signing key."
    install -m 0440 -o authelia -g authelia "${tmp}" "${SBOX_AUTHELIA_JWKS}"
    rm -f -- "${tmp}"
    log "Created the OpenID Connect signing key ${SBOX_AUTHELIA_JWKS}."
  fi
}

sbox_authelia_host() {
  local host=${1:-$(sbox_web_host)}
  # Authelia requires session.cookies[].domain to have at least one dot (or be
  # an IP address). Before Let's Encrypt sets a public domain, a fresh host may
  # only have a single-label hostname; append .local until sbox-le-install.sh
  # switches both nginx and Authelia to the real FQDN.
  if [[ "${host}" == *.* ]]; then
    printf '%s\n' "${host}"
  else
    printf '%s.local\n' "${host}"
  fi
}

# 0 when two names cannot both be Authelia cookie domains: session.cookies
# rejects a duplicate and a parent/child pair (example.com, www.example.com).
sbox_authelia_domains_overlap() {
  local a=${1,,} b=${2,,}
  [[ "${a}" == "${b}" || "${a}" == *."${b}" || "${b}" == *."${a}" ]]
}

# sbox_web_alias [primary host]: the optional secondary web host name
# (SBOX_WEB_ALIAS in sbox.conf, set with sudo sbox hostname alias) that nginx,
# Authelia and the dashboard serve besides the primary one. Prints nothing
# when there is none, or when it overlaps the primary host or its cookie
# domain: a later rename must not leave Authelia with a config it rejects.
sbox_web_alias() {
  local primary=${1:-} name
  name=$(sbox_conf_get SBOX_WEB_ALIAS 2>/dev/null) || name=""
  name=${name,,}
  [[ -n "${name}" ]] || return 0
  [[ -n "${primary}" ]] || primary=$(sbox_web_host)
  if sbox_authelia_domains_overlap "${name}" "${primary}" ||
    sbox_authelia_domains_overlap "${name}" "$(sbox_authelia_host "${primary}")"; then
    return 0
  fi
  printf '%s\n' "${name}"
}

sbox_authelia_render_config() {
  local host=${1:-$(sbox_web_host)} policy=${2:-$(sbox_authelia_policy)} root cookie_host err
  root=$(sbox_root)
  cookie_host=$(sbox_authelia_host "${host}")
  if sbox_dry_run; then
    log "Would render ${SBOX_AUTHELIA_CONF} for ${cookie_host} (policy: ${policy})."
    return 0
  fi
  sbox_authelia_ensure_secrets
  # Read key by key, not sourced: the PBKDF2 digest holds "$" characters.
  local AUTHELIA_SESSION_SECRET AUTHELIA_STORAGE_KEY AUTHELIA_JWT_SECRET
  local AUTHELIA_OIDC_HMAC_SECRET AUTHELIA_SFTPGO_CLIENT_SECRET_HASH AUTHELIA_QUI_CLIENT_SECRET_HASH
  AUTHELIA_SESSION_SECRET=$(_sbox_authelia_secret_get AUTHELIA_SESSION_SECRET)
  AUTHELIA_STORAGE_KEY=$(_sbox_authelia_secret_get AUTHELIA_STORAGE_KEY)
  AUTHELIA_JWT_SECRET=$(_sbox_authelia_secret_get AUTHELIA_JWT_SECRET)
  AUTHELIA_OIDC_HMAC_SECRET=$(_sbox_authelia_secret_get AUTHELIA_OIDC_HMAC_SECRET)
  AUTHELIA_SFTPGO_CLIENT_SECRET_HASH=$(_sbox_authelia_secret_get AUTHELIA_SFTPGO_CLIENT_SECRET_HASH)
  AUTHELIA_QUI_CLIENT_SECRET_HASH=$(_sbox_authelia_secret_get AUTHELIA_QUI_CLIENT_SECRET_HASH)
  [[ -n "${AUTHELIA_SESSION_SECRET}" && -n "${AUTHELIA_STORAGE_KEY}" && -n "${AUTHELIA_JWT_SECRET}" &&
    -n "${AUTHELIA_OIDC_HMAC_SECRET}" && -n "${AUTHELIA_SFTPGO_CLIENT_SECRET_HASH}" &&
    -n "${AUTHELIA_QUI_CLIENT_SECRET_HASH}" ]] ||
    die "${SBOX_AUTHELIA_SECRETS} is incomplete."
  # The signing key goes into the YAML as a block scalar (Authelia takes the
  # PEM inline only), indented to sit under "key: |" in the template.
  local jwks
  jwks=$(sed 's/^/          /' "${SBOX_AUTHELIA_JWKS}") || die "cannot read ${SBOX_AUTHELIA_JWKS}."
  [[ "${jwks}" == *"PRIVATE KEY"* ]] || die "${SBOX_AUTHELIA_JWKS} is not a PEM private key."
  # The access rule's domains and one cookie block per web host name. TOTP
  # issuer and OpenID redirect URIs stay on the primary host.
  local web_alias domain access_domains="" session_cookies=""
  local -a domains=("${cookie_host}")
  web_alias=$(sbox_web_alias "${host}")
  [[ -z "${web_alias}" ]] || domains+=("${web_alias}")
  for domain in "${domains[@]}"; do
    access_domains+="${access_domains:+$'\n'}      - \"${domain}\""
    session_cookies+="${session_cookies:+$'\n'}    - domain: \"${domain}\""
    session_cookies+=$'\n'"      authelia_url: \"https://${domain}/authelia\""
    session_cookies+=$'\n'"      default_redirection_url: \"https://${domain}/panel/\""
  done
  local content tmp
  content=$(<"${root}/authelia/configuration.yml")
  content=${content//@ACCESS_DOMAINS@/${access_domains}}
  content=${content//@SESSION_COOKIES@/${session_cookies}}
  content=${content//@HOST@/${cookie_host}}
  content=${content//@POLICY@/${policy}}
  content=${content//@SESSION_SECRET@/${AUTHELIA_SESSION_SECRET}}
  content=${content//@STORAGE_KEY@/${AUTHELIA_STORAGE_KEY}}
  content=${content//@JWT_SECRET@/${AUTHELIA_JWT_SECRET}}
  content=${content//@OIDC_HMAC_SECRET@/${AUTHELIA_OIDC_HMAC_SECRET}}
  content=${content//@SFTPGO_CLIENT_SECRET_HASH@/${AUTHELIA_SFTPGO_CLIENT_SECRET_HASH}}
  content=${content//@QUI_CLIENT_SECRET_HASH@/${AUTHELIA_QUI_CLIENT_SECRET_HASH}}
  content=${content//@OIDC_JWKS_KEY@/${jwks}}
  if [[ "${content}" =~ @[A-Z][A-Z0-9_]*@ ]]; then
    die "authelia/configuration.yml: placeholder ${BASH_REMATCH[0]} has no value"
  fi
  tmp=$(mktemp)
  (
    umask 077
    printf '%s\n' "${content}" >"${tmp}"
  )
  install -d -m 0755 -o authelia -g authelia "$(dirname "${SBOX_AUTHELIA_CONF}")"
  install -m 0440 -o authelia -g authelia "${tmp}" "${SBOX_AUTHELIA_CONF}"
  rm -f -- "${tmp}"
  err=$(sbox_authelia_as_user authelia validate-config --config "${SBOX_AUTHELIA_CONF}" 2>&1) ||
    die "authelia validate-config failed for ${SBOX_AUTHELIA_CONF}: ${err}"
}

# Hash a password read from one line on stdin into an Argon2id digest via
# Authelia's own CLI over a private PTY (so the password never appears in
# process arguments or environment variables).
sbox_authelia_hash_stdin() {
  python3 -c '
import os, pty, select, subprocess, sys, termios, time
pw = sys.stdin.readline().rstrip("\r\n")
if not pw:
    sys.exit(1)
master, slave = pty.openpty()
proc = subprocess.Popen(
    ["authelia", "crypto", "hash", "generate", "argon2", "--no-confirm"],
    stdin=slave, stdout=slave, stderr=slave, close_fds=True,
)
os.close(slave)
buf = b""
sent = False
deadline = time.monotonic() + 20.0
while time.monotonic() < deadline:
    if not sent and b":" in buf:
        # Wait until term.ReadPassword disables ECHO so our write never races
        # its tcsetattr call.
        if not (termios.tcgetattr(master)[3] & termios.ECHO):
            os.write(master, (pw + "\n").encode("utf-8"))
            sent = True
    r, _, _ = select.select([master], [], [], 0.05)
    if r:
        try:
            chunk = os.read(master, 4096)
        except OSError:
            break
        if not chunk:
            break
        buf += chunk
    elif proc.poll() is not None:
        break
os.close(master)
rc = proc.wait(timeout=10)
text = buf.decode("utf-8", "replace")
if rc != 0:
    sys.stderr.write(text)
    sys.exit(rc)
for line in text.splitlines():
    if line.strip().startswith("Digest:"):
        print(line.split(None, 1)[1].strip())
        sys.exit(0)
sys.stderr.write(text)
sys.exit(1)
'
}

sbox_authelia_write_user_hash() {
  local user=$1 hash=$2 host tmp
  host=$(sbox_authelia_host)
  if sbox_dry_run; then
    log "Would write ${SBOX_AUTHELIA_USERS} (0640 authelia:authelia) for ${user}."
    return 0
  fi
  install -d -m 0755 -o authelia -g authelia "$(dirname "${SBOX_AUTHELIA_USERS}")"
  tmp=$(mktemp)
  (
    umask 077
    cat >"${tmp}" <<EOF
# /etc/authelia/users_database.yml, managed by sbox-pack (0640 authelia:authelia).
# Only the master user is listed here; FTP-only accounts (sbox adduser) stay out.
users:
  ${user}:
    disabled: false
    displayname: "${user}"
    password: '${hash}'
    email: "${user}@${host}"
    groups:
      - admins
EOF
  )
  install -m 0640 -o authelia -g authelia "${tmp}" "${SBOX_AUTHELIA_USERS}"
  rm -f -- "${tmp}"
}

sbox_authelia_set_password() {
  local user=$1
  local -n _apw=$2
  if sbox_dry_run; then
    log "Would hash ${user}'s password with Argon2id and write ${SBOX_AUTHELIA_USERS}."
    return 0
  fi
  local hash
  hash=$(printf '%s\n' "${_apw}" | sbox_authelia_hash_stdin) ||
    die "authelia could not hash the password for ${user}."
  [[ "${hash}" == \$argon2id\$* ]] || die "unexpected Authelia hash output."
  sbox_authelia_write_user_hash "${user}" "${hash}"
}

# ---------------------------------------------------------------------------
# nginx. Shared by the nginx app and letsencrypt/sbox-le-install.sh. The
# site's server_name and certificate paths follow SBOX_WEB_HOST in sbox.conf.
# ---------------------------------------------------------------------------

SBOX_NGINX_DIR="${SBOX_NGINX_DIR:-/etc/nginx}"
SBOX_NGINX_SSL="${SBOX_NGINX_SSL:-/etc/nginx/ssl}"

# A name nginx may serve: letters, digits, dots, hyphens.
sbox_hostname_ok() {
  [[ "$1" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]{0,251}[A-Za-z0-9])?$ && "$1" != *..* ]]
}

# A public DNS name Let's Encrypt can issue for: at least one dot and a
# letter-only top-level label, so neither an IP address nor "localhost".
sbox_public_hostname_ok() {
  [[ "$1" =~ ^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}$ ]]
}

sbox_web_host() {
  local host
  host=$(sbox_conf_get SBOX_WEB_HOST 2>/dev/null) || host=""
  if [[ -z "${host}" ]]; then
    host=$(sbox_conf_get SBOX_HOSTNAME 2>/dev/null) || host=""
  fi
  if [[ -z "${host}" ]]; then
    host=$(hostname -f 2>/dev/null || hostname)
  fi
  printf '%s\n' "${host}"
}

# The subjectAltName of the placeholder certificate. A host name without a
# dot (sboxvm) is served by Authelia under <host>.local (sbox_authelia_host:
# Authelia refuses a cookie domain without a dot), and SFTPGo and qui check that
# name against this certificate when they fetch the OpenID Connect discovery
# document, so the .local name must be in it too. An IPv4 address gets an IP
# entry (a DNS entry never matches an address).
sbox_selfsigned_san() {
  local host=$1
  if [[ "${host}" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    printf 'IP:%s\n' "${host}"
  elif [[ "${host}" == *.* ]]; then
    printf 'DNS:%s\n' "${host}"
  else
    printf 'DNS:%s,DNS:%s.local\n' "${host}" "${host}"
  fi
}

# 0 when certbot manages a Let's Encrypt certificate for the web host (its
# renewal file exists; sbox-le-install.sh runs certbot with --cert-name <host>).
# Not an app marker: sudo sbox install letsencrypt is the nginx app's own
# installer. SBOX_LE_DIR is for tests.
sbox_letsencrypt_installed() {
  local host=${1:-$(sbox_web_host)}
  [[ -f "${SBOX_LE_DIR:-/etc/letsencrypt}/renewal/${host}.conf" ]]
}

# 0 when the certificate file is self-signed (subject = issuer).
sbox_cert_selfsigned() {
  local subject issuer
  subject=$(openssl x509 -noout -subject -in "$1" 2>/dev/null) || return 1
  issuer=$(openssl x509 -noout -issuer -in "$1" 2>/dev/null) || return 1
  [[ "${subject#subject=}" == "${issuer#issuer=}" ]]
}

# A self-signed placeholder, so the 443 server can start before Let's
# Encrypt has issued a certificate. An existing certificate is left alone.
sbox_nginx_selfsigned() {
  local host=$1 dir="${SBOX_NGINX_SSL}/$1"
  if [[ -f "${dir}/fullchain.pem" && -f "${dir}/key.pem" ]]; then
    log "Keeping the existing certificate in ${dir}."
    return 0
  fi
  if sbox_dry_run; then
    log "Would create a self-signed placeholder certificate for ${host} in ${dir}."
    return 0
  fi
  install -d -m 0755 "${SBOX_NGINX_SSL}" "${dir}"
  (
    umask 077
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 365 \
      -subj "/CN=${host}" -addext "subjectAltName=$(sbox_selfsigned_san "${host}")" \
      -keyout "${dir}/key.pem" -out "${dir}/fullchain.pem" >/dev/null 2>&1
  ) || die "openssl could not create the placeholder certificate for ${host}."
  chmod 0644 "${dir}/fullchain.pem"
  log "Created a self-signed placeholder certificate for ${host} (browsers warn until Let's Encrypt replaces it)."
}

# Placeholder certificates made before OpenID Connect lack the <host>.local
# name SFTPGo and qui check (see sbox_selfsigned_san). Replace such a one, only when
# it is a self-signed placeholder of a dot-less web host; a real certificate
# is never touched. Returns 0 when it was replaced (nginx reads it on reload).
sbox_nginx_selfsigned_san_fix() {
  local host=$1 dir="${SBOX_NGINX_SSL}/$1"
  [[ "${host}" != *.* && -f "${dir}/fullchain.pem" && -f "${dir}/key.pem" ]] || return 1
  sbox_cert_selfsigned "${dir}/fullchain.pem" || return 1
  openssl x509 -noout -ext subjectAltName -in "${dir}/fullchain.pem" 2>/dev/null | grep -qF "DNS:${host}.local" && return 1
  if sbox_dry_run; then
    log "Would replace the placeholder certificate of ${host} with one that also names ${host}.local."
    return 0
  fi
  rm -f -- "${dir}/fullchain.pem" "${dir}/key.pem"
  sbox_nginx_selfsigned "${host}"
}

# Delete the self-signed placeholders nothing uses any more: after Let's
# Encrypt switched the site to another host name (sboxvm -> sboxvm.example.com),
# the placeholder made for the old name stays in /etc/nginx/ssl/<old>/ and the
# dashboard would list it. Removed only when the folder holds a self-signed
# certificate (never a Let's Encrypt copy), is not the web host's, and no file
# in /etc/nginx or /etc/vsftpd.conf names the folder (your own sites keep
# theirs). Run by the LE installer after the switch and by migration 0011.
sbox_nginx_drop_placeholders() {
  local web dir name subject issuer
  web=$(sbox_web_host)
  [[ -d "${SBOX_NGINX_SSL}" ]] || return 0
  for dir in "${SBOX_NGINX_SSL}"/*/; do
    dir=${dir%/}
    name=${dir##*/}
    [[ -d "${dir}" && ! -L "${dir}" && "${name}" != "${web}" && -f "${dir}/fullchain.pem" ]] || continue
    subject=$(openssl x509 -noout -subject -in "${dir}/fullchain.pem" 2>/dev/null) || continue
    issuer=$(openssl x509 -noout -issuer -in "${dir}/fullchain.pem" 2>/dev/null) || continue
    [[ "${subject#subject=}" == "${issuer#issuer=}" ]] || continue
    if grep -rqsF -- "${dir}/" "${SBOX_NGINX_DIR}" "${SBOX_VSFTPD_CONF:-/etc/vsftpd.conf}"; then
      log "Keeping the self-signed certificate in ${dir}: a config file still uses it."
      continue
    fi
    log "Removing the unused self-signed placeholder ${dir} (the site now uses ${web})."
    sbox_run rm -rf -- "${dir}"
  done
}

# Render the site for a host and enable it. IPv6 listeners only where the
# kernel has IPv6; nginx refuses to start on [::] otherwise.
sbox_nginx_render_site() {
  local host=$1 v6_80="# no IPv6 on this host" v6_443="# no IPv6 on this host" root_action="return 404;"
  if [[ -e /proc/net/if_inet6 ]]; then
    v6_80="listen [::]:80 default_server;"
    v6_443="listen [::]:443 ssl default_server;"
  fi
  local n=${SBOX_NGINX_DIR}
  if [[ "${SBOX_WEBSITE_REMOVING:-0}" != 1 ]] && { sbox_marker_installed website || [[ "${SBOX_WEBSITE_INSTALLING:-0}" == 1 ]]; } && [[ -f "${n}/snippets/website.conf" ]]; then
    root_action="include snippets/website.conf;"
  fi
  # sites/sbox.conf includes snippets/authelia-location.conf; ensure it exists
  # before rendering so earlier migrations (e.g. 0010, 0030) pass nginx -t when
  # jumping across versions before 0034-authelia.sh runs.
  if [[ ! -f "${n}/snippets/authelia-location.conf" && -f "${SBOX_ROOT}/nginx/snippets/authelia-location.conf" ]]; then
    sbox_install_file "${SBOX_ROOT}/nginx/snippets/authelia-location.conf" "${n}/snippets/authelia-location.conf" 0644
  fi
  local web_alias server_names
  web_alias=$(sbox_web_alias "${host}")
  server_names="${host}${web_alias:+ ${web_alias}}"
  sbox_render_template "${SBOX_ROOT}/nginx/sites/sbox.conf" "${n}/sites-available/sbox.conf" 0644 \
    "HOST=${host}" "SERVER_NAMES=${server_names}" "LISTEN6_80=${v6_80}" "LISTEN6_443=${v6_443}" "ROOT_ACTION=${root_action}"
  sbox_run ln -sfn "${n}/sites-available/sbox.conf" "${n}/sites-enabled/sbox.conf"
}

# nginx -t, then reload (or start) nginx. Without systemd (the test
# containers) a running nginx is signalled directly.
sbox_nginx_reload() {
  if sbox_dry_run; then
    log "Would run nginx -t and reload nginx."
    return 0
  fi
  local err
  err=$(nginx -t 2>&1) || die "nginx -t failed, so nginx was not reloaded: ${err}"
  if sbox_systemd_running; then
    systemctl enable --quiet nginx.service
    systemctl reload-or-restart nginx.service
  elif [[ -s /run/nginx.pid ]] && kill -0 "$(cat /run/nginx.pid)" 2>/dev/null; then
    nginx -s reload
  else
    log "systemd is not running here and nginx is not started; skipped the reload."
  fi
}

# ---------------------------------------------------------------------------
# vsftpd. The vsftpd app and letsencrypt/sbox-le-install.sh render the
# config: it names the certificate of the web host name.
# ---------------------------------------------------------------------------

SBOX_VSFTPD_CONF="${SBOX_VSFTPD_CONF:-/etc/vsftpd.conf}"

# Render /etc/vsftpd.conf for a host (the caller restarts vsftpd). Like
# nginx: the IPv6 listener only where the kernel has IPv6 addresses;
# listen_ipv6 also takes IPv4, and vsftpd refuses to start on [::] without.
sbox_vsftpd_render() {
  local host=$1 listen=YES listen6=NO
  # /proc/net/if_inet6 is a virtual file (st_size is always 0), so read it
  # rather than testing -s.
  if [[ -r /proc/net/if_inet6 ]] && grep -q . /proc/net/if_inet6 2>/dev/null; then
    listen=NO
    listen6=YES
  fi
  sbox_render_template "$(sbox_root)/vsftpd/vsftpd.conf" "${SBOX_VSFTPD_CONF}" 0644 \
    "HOST=${host}" "LISTEN=${listen}" "LISTEN_IPV6=${listen6}"
}

