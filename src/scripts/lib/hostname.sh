# shellcheck shell=bash
# lib/hostname.sh — `sbox hostname`: status and rename of the server's name across the OS,
# /etc/hosts, nginx, certificates, Authelia and the containers.
#
# Loaded by scripts/lib/common.sh (at its end), never sourced on its own: it
# defines functions and defaults only and uses the core helpers (log, die,
# sbox_run, sbox_install_file, ...) from common.sh.

# ---------------------------------------------------------------------------
# Host name (sbox hostname). The server's name lives in many places: the OS
# (hostnamectl, /etc/hostname, /etc/hosts), sbox.conf (SBOX_HOSTNAME,
# SBOX_WEB_HOST), the containers (SBOX_HOSTNAME = short name in ~/docker/.env,
# read by every compose fragment's `hostname:`), nginx's server_name and its
# certificate folder, Authelia (cookie domain, TOTP issuer, the master's
# email), vsftpd's certificate, the dashboard's allowed_hosts, SFTPGo's and
# qui's OpenID Connect settings, the WireGuard endpoint and ~/rtorrent-door.txt.
# `sbox hostname` shows them side by side; `sudo sbox hostname set <host>`
# renames all of them in one run (a server moved to another name).
# `sudo sbox hostname alias <host>` adds one secondary web host name
# (SBOX_WEB_ALIAS) that nginx, Authelia and the dashboard serve too, and adds
# it to the web host's Let's Encrypt certificate (SAN). Lives in
# this library so servers get it with sbox update, without a new core file.
# ---------------------------------------------------------------------------

SBOX_HOSTS_FILE="${SBOX_HOSTS_FILE:-/etc/hosts}"
SBOX_HOSTNAME_FILE="${SBOX_HOSTNAME_FILE:-/etc/hostname}"

# 0 for an IPv4 or IPv6 address (an OS host name can never be one).
sbox_is_ip_address() {
  [[ "$1" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ || "$1" == *:* ]]
}

# The OS host name as hostnamectl keeps it (static), else hostname(1).
sbox_os_hostname() {
  local h=""
  if sbox_systemd_running && command -v hostnamectl >/dev/null 2>&1; then
    h=$(hostnamectl --static 2>/dev/null || true)
  fi
  [[ -n "${h}" ]] || h=$(hostname 2>/dev/null || true)
  printf '%s\n' "${h}"
}

# The names on the first 127.0.1.1 line of /etc/hosts (Debian's line for
# the machine's own name), or nothing.
sbox_hosts_own_line() {
  [[ -r "${SBOX_HOSTS_FILE}" ]] || return 0
  awk '$1 == "127.0.1.1" { sub(/#.*/, ""); $1 = ""; sub(/^ +/, ""); print; exit }' "${SBOX_HOSTS_FILE}"
}

# sbox_hosts_update <new host> <new short> <old name>...: rewrite
# /etc/hosts for the new name in one atomic replacement (Python, a temporary
# file in the same folder, 0644, os.replace; no .bak, no sed -i).
#   - the first 127.0.1.1 line becomes "127.0.1.1<TAB><host> <short>"
#     (other names on it that are not old names stay after them)
#   - 127.0.0.1 lines lose the old names (localhost and friends never move);
#     a line left with no name at all is dropped
#   - any other line that names one of the old names in full (::1, a public
#     address as cloud images write it) gets the new names in their place;
#     an old short name alone (e.g. "mail") is not enough to touch a line,
#     because it can belong to another machine
#   - no 127.0.1.1 line, and no line naming the new host: one is added
#     right after the first 127.0.0.1 line (or at the end)
# Comments, blank lines, IPv6 lines and unrelated entries are kept as they
# are. Prints "changed" or "unchanged"; with --dry-run (SBOX_DRY_RUN) only
# shows the difference.
sbox_hosts_update() {
  local new=$1 short=$2 dry=0
  shift 2
  sbox_dry_run && dry=1
  if [[ ! -f "${SBOX_HOSTS_FILE}" ]]; then
    log "${SBOX_HOSTS_FILE} does not exist; it gets a localhost line first."
    if ((dry)); then
      printf 'changed\n'
      return 0
    fi
    printf '127.0.0.1\tlocalhost\n' >"${SBOX_HOSTS_FILE}"
  fi
  python3 - "${SBOX_HOSTS_FILE}" "${dry}" "${new}" "${short}" "$@" <<'PYEOF'
import difflib
import ipaddress
import os
import sys
import tempfile

path, dry, new, short = sys.argv[1], sys.argv[2] == "1", sys.argv[3].lower(), sys.argv[4].lower()
protected = {"localhost", "localhost.localdomain", "ip6-localhost", "ip6-loopback"}


def is_ip(text):
    try:
        ipaddress.ip_address(text)
    except ValueError:
        return False
    return True


full = set()
for name in sys.argv[5:]:
    name = name.strip().lower()
    if name and not is_ip(name) and name not in protected:
        full.add(name)
old = set(full)
for name in full:
    if "." in name:
        part = name.split(".", 1)[0]
        if part and part not in protected:
            old.add(part)
wanted = [new] if new == short else [new, short]

with open(path, encoding="utf-8") as fh:
    lines = fh.read().splitlines()


def split(line):
    body, sep, comment = line.partition("#")
    return body.split(), (sep + comment) if sep else ""


def join(ip, names, comment):
    text = ip + "\t" + " ".join(names)
    return text + (" " + comment if comment else "")


def replace(names):
    out, placed = [], False
    for name in names:
        if name.lower() in old or name.lower() in wanted:
            if not placed:
                out.extend(wanted)
                placed = True
            continue
        out.append(name)
    return out


result, own_done, own_line = [], False, None
for line in lines:
    fields, comment = split(line)
    if len(fields) < 1 or not is_ip(fields[0]):
        result.append(line)
        continue
    ip, names = fields[0], fields[1:]
    lower = [n.lower() for n in names]
    if ip == "127.0.1.1" and not own_done:
        own_done = True
        rest = [n for n in names if n.lower() not in old and n.lower() not in wanted]
        new_line = join(ip, wanted + rest, comment)
        result.append(new_line if new_line != line else line)
        continue
    if ip == "127.0.0.1":
        kept = [n for n in names if n.lower() not in old or n.lower() in protected]
        if kept == names:
            result.append(line)
        elif kept:
            result.append(join(ip, kept, comment))
        continue
    if any(n in full for n in lower):
        changed = replace(names)
        result.append(line if changed == names else join(ip, changed, comment))
        continue
    result.append(line)


def names_new(entry):
    fields, _ = split(entry)
    return len(fields) > 1 and is_ip(fields[0]) and new in [n.lower() for n in fields[1:]]


if not own_done and not any(names_new(r) for r in result):
    entry = join("127.0.1.1", wanted, "")
    at = next((i + 1 for i, r in enumerate(result) if split(r)[0][:1] == ["127.0.0.1"]), len(result))
    result.insert(at, entry)

if result == lines:
    print("unchanged")
    sys.exit(0)
if dry:
    sys.stderr.write("".join(difflib.unified_diff(
        [x + "\n" for x in lines], [x + "\n" for x in result], path, path + " (new)")))
    print("changed")
    sys.exit(0)
target = os.path.realpath(path)
fd, tmp = tempfile.mkstemp(dir=os.path.dirname(target), prefix=".hosts.")
try:
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        fh.write("\n".join(result) + "\n")
    os.chmod(tmp, 0o644)
    os.replace(tmp, target)
except BaseException:
    os.unlink(tmp)
    raise
print("changed")
PYEOF
}

# Set the OS host name: hostnamectl on systemd, else /etc/hostname and
# hostname(1) (the test containers).
sbox_os_hostname_set() {
  local host=$1 tmp
  if sbox_systemd_running && command -v hostnamectl >/dev/null 2>&1; then
    sbox_run hostnamectl set-hostname "${host}"
    return 0
  fi
  if sbox_dry_run; then
    log "Would write ${host} to ${SBOX_HOSTNAME_FILE} and run hostname ${host}."
    return 0
  fi
  tmp=$(mktemp "$(dirname "${SBOX_HOSTNAME_FILE}")/.hostname.XXXXXX")
  printf '%s\n' "${host}" >"${tmp}"
  chmod 0644 "${tmp}"
  mv -f -- "${tmp}" "${SBOX_HOSTNAME_FILE}"
  hostname "${host}" 2>/dev/null || true
}

# The master's email in Authelia's user file follows the host name
# (<user>@<cookie host>). Only that line changes: the password hash and
# every other line are copied as they are, so no password is needed. Written
# atomically next to the file, 0640 authelia:authelia.
sbox_authelia_refresh_user_email() {
  local user=$1 host=$2 email tmp dir out
  email="${user}@$(sbox_authelia_host "${host}")"
  [[ -f "${SBOX_AUTHELIA_USERS}" ]] || return 0
  if sbox_dry_run; then
    log "Would set ${user}'s email in ${SBOX_AUTHELIA_USERS} to ${email} (password hash kept)."
    return 0
  fi
  [[ ! -L "${SBOX_AUTHELIA_USERS}" ]] || die "refusing to rewrite ${SBOX_AUTHELIA_USERS}: it is a symlink"
  dir=$(dirname "${SBOX_AUTHELIA_USERS}")
  tmp=$(mktemp "${dir}/.users.XXXXXX")
  out=$(python3 - "${SBOX_AUTHELIA_USERS}" "${tmp}" "${user}" "${email}" <<'PYEOF'
import re
import sys

src, dest, user, email = sys.argv[1:5]
with open(src, encoding="utf-8") as fh:
    lines = fh.read().split("\n")
block, indent, changed = False, None, False
for i, line in enumerate(lines):
    m = re.match(r"^(\s*)([^\s#:][^:]*):\s*$", line)
    if m and (indent is None or len(m.group(1)) <= indent):
        block = m.group(2).strip().strip("'\"") == user
        indent = len(m.group(1)) if block else None
        continue
    e = re.match(r"^(\s+)email:\s*(.*)$", line)
    if block and e:
        new = '%semail: "%s"' % (e.group(1), email)
        if new != line:
            lines[i] = new
            changed = True
with open(dest, "w", encoding="utf-8") as fh:
    fh.write("\n".join(lines))
print("changed" if changed else "unchanged")
PYEOF
  ) || {
    rm -f -- "${tmp}"
    die "could not rewrite ${SBOX_AUTHELIA_USERS}."
  }
  if [[ "${out}" != changed ]]; then
    rm -f -- "${tmp}"
    return 0
  fi
  chmod 0640 "${tmp}"
  if [[ "$(id -u)" -eq 0 ]] && getent passwd authelia >/dev/null 2>&1; then
    chown authelia:authelia "${tmp}"
  fi
  mv -f -- "${tmp}" "${SBOX_AUTHELIA_USERS}"
  log "Authelia: ${user}'s email is now ${email}."
}

# ~/rtorrent-door.txt names the web host in its URL. Rewrite it for a new
# host with the same token: the token is read as the master user (never
# logged, never an argument) and handed to sbox_rtorrent_add_door_write_txt.
sbox_rtorrent_add_door_refresh_host() {
  local host=$1 user home f token
  user=$(master_user)
  home=$(sbox_master_home)
  f="${home}/${SBOX_RT_DOOR_FILE}"
  [[ -f "${f}" && ! -L "${f}" ]] || return 0
  if grep -qF "https://${host}/rtorrent-add" "${f}" 2>/dev/null; then
    return 0
  fi
  if sbox_dry_run; then
    log "Would rewrite ~/${SBOX_RT_DOOR_FILE} for https://${host}/rtorrent-add (same token)."
    return 0
  fi
  token=$(runuser -u "${user}" -- sed -n 's/^  Password:  //p' "${f}" | head -n 1)
  if [[ -z "${token}" ]]; then
    warn "the master's ${SBOX_RT_DOOR_FILE} has no token line; run sudo sbox rtorrent add-door rotate for a new one."
    return 0
  fi
  sbox_rtorrent_add_door_write_txt "${user}" "${home}" "${host}" "${token}"
  token=""
  log "${SBOX_RT_DOOR_FILE} (in ${home}) now names https://${host}/rtorrent-add (token unchanged)."
}

# Installed Docker apps (container = service = app id) and whether their
# compose fragment sets `hostname: ${SBOX_HOSTNAME}`: "app 1" or "app 0".
_sbox_hostname_docker_apps() {
  local app frag
  sbox_apps_load
  while IFS= read -r app; do
    [[ -n "${SBOX_APP_TYPE[${app}]+x}" ]] || continue
    [[ "${app}" != docker && "${SBOX_APP_TYPE[${app}]}" == docker ]] || continue
    frag="$(sbox_root)/docker/compose.d/${app}.yml"
    if grep -qE '^[[:space:]]*hostname:[[:space:]]*\$\{SBOX_HOSTNAME\}' "${frag}" 2>/dev/null; then
      printf '%s 1\n' "${app}"
    else
      printf '%s 0\n' "${app}"
    fi
  done < <(sbox_markers_list)
}

# "<status> <hostname>" of a container (docker inspect), or nothing.
_sbox_container_state() {
  docker inspect -f '{{.State.Status}} {{.Config.Hostname}}' "$1" 2>/dev/null || true
}

# A certificate folder in /etc/nginx/ssl or the certbot lineage of that
# name is in use when a file in /etc/nginx or vsftpd.conf names it.
_sbox_cert_referenced() {
  local name=$1
  grep -rqsF -e "${SBOX_NGINX_SSL}/${name}/" -e "${SBOX_LE_DIR:-/etc/letsencrypt}/live/${name}/" \
    -- "${SBOX_NGINX_DIR}" "${SBOX_VSFTPD_CONF}"
}

# One line describing a certificate: "Let's Encrypt, expires <date>",
# "self-signed placeholder, expires <date>" or "missing".
_sbox_cert_describe() {
  local name=$1 f="${SBOX_NGINX_SSL}/$1/fullchain.pem" kind end
  if [[ ! -f "${f}" ]]; then
    printf 'missing (%s)\n' "${f}"
    return 0
  fi
  end=$(openssl x509 -noout -enddate -in "${f}" 2>/dev/null | cut -d= -f2) || end=""
  if sbox_cert_selfsigned "${f}"; then
    kind="self-signed placeholder"
  elif sbox_letsencrypt_installed "${name}" || openssl x509 -noout -issuer -in "${f}" 2>/dev/null | grep -q "Let's Encrypt"; then
    kind="Let's Encrypt"
  else
    kind="certificate"
  fi
  printf '%s, expires %s\n' "${kind}" "${end:-?}"
}

# 0 when the certificate file names <domain> in its subjectAltName: the whole
# DNS entry, ignoring case.
_sbox_cert_has_san() {
  local cert=$1 domain=${2,,} san
  [[ -f "${cert}" ]] || return 1
  san=$(openssl x509 -noout -ext subjectAltName -in "${cert}" 2>/dev/null) || return 1
  # openssl prints "DNS:a, DNS:b" on an indented line: with every blank and
  # line end turned into a comma, each entry stands between two commas.
  san=",${san//[[:space:]]/,},"
  [[ "${san,,}" == *",dns:${domain},"* ]]
}

# sbox hostname [status]: every host-dependent setting side by side, with
# "!" in front of a setting that does not match the rest. Read-only; a file
# the caller may not read is reported as such (sudo shows everything).
sbox_hostname_status() {
  local -a drift=()
  local os fqdn own sbox_host web expect_short env_file env_host auth_host_env raw_alias web_alias
  _row() { printf '  %-26s %s\n' "$1" "$2"; }
  _bad() {
    drift+=("$1")
    printf '  ! %s\n' "$1"
  }
  os=$(sbox_os_hostname)
  fqdn=$(hostname -f 2>/dev/null || true)
  own=$(sbox_hosts_own_line)
  sbox_host=$(sbox_conf_get SBOX_HOSTNAME 2>/dev/null || true)
  web=$(sbox_conf_get SBOX_WEB_HOST 2>/dev/null || true)
  raw_alias=$(sbox_conf_get SBOX_WEB_ALIAS 2>/dev/null || true)
  web_alias=$(sbox_web_alias "$(sbox_web_host)")

  printf 'Operating system\n'
  _row "static host name:" "${os:-(unknown)}"
  _row "FQDN (hostname -f):" "${fqdn:-(does not resolve)}"
  _row "hosts file 127.0.1.1:" "${own:-(no such line in ${SBOX_HOSTS_FILE})}"
  if [[ -n "${own}" && -n "${os}" && " ${own,,} " != *" ${os,,} "* ]]; then
    _bad "${SBOX_HOSTS_FILE}: the 127.0.1.1 line does not name ${os}."
  fi

  printf '\nsbox-pack settings (%s)\n' "${SBOX_CONF}"
  _row "SBOX_HOSTNAME:" "${sbox_host:-(not set)}"
  _row "SBOX_WEB_HOST:" "${web:-(not set)}"
  [[ -z "${raw_alias}" ]] || _row "SBOX_WEB_ALIAS:" "${raw_alias}"
  if [[ -n "${raw_alias}" && -z "${web_alias}" ]]; then
    _bad "SBOX_WEB_ALIAS ${raw_alias} overlaps the web host $(sbox_web_host) and is ignored (sudo sbox hostname alias --clear)."
  fi
  if [[ -n "${sbox_host}" && -n "${os}" && "${os,,}" != "${sbox_host,,}" ]]; then
    _bad "OS host name ${os} differs from SBOX_HOSTNAME ${sbox_host}."
  fi
  if [[ -n "${web}" && -n "${sbox_host}" && "${web,,}" != "${sbox_host,,}" ]]; then
    _bad "SBOX_HOSTNAME ${sbox_host} differs from SBOX_WEB_HOST ${web} (the site uses SBOX_WEB_HOST)."
  fi
  web=$(sbox_web_host)

  env_file=""
  if sbox_marker_installed docker && sbox_conf_get SBOX_MASTER >/dev/null 2>&1; then
    env_file=$(sbox_compose_env_file 2>/dev/null || true)
  fi
  if [[ -n "${env_file}" && ( -e "${env_file}" || -L "${env_file}" ) ]]; then
    printf '\nDocker (%s)\n' "${env_file}"
    expect_short=$(sbox_container_hostname)
    if [[ -r "${env_file}" ]]; then
      env_host=$(sbox_conf_get SBOX_HOSTNAME "${env_file}" 2>/dev/null || true)
      auth_host_env=$(sbox_conf_get SBOX_AUTHELIA_HOST "${env_file}" 2>/dev/null || true)
      _row "SBOX_HOSTNAME:" "${env_host:-(not set)} (expected: ${expect_short})"
      [[ -z "${auth_host_env}" ]] || _row "SBOX_AUTHELIA_HOST:" "${auth_host_env}"
      if [[ "${env_host}" != "${expect_short}" ]]; then
        _bad "containers are told host name ${env_host:-(none)}, expected ${expect_short} (short name of SBOX_HOSTNAME)."
      fi
      if [[ -n "${auth_host_env}" && "${auth_host_env}" != "$(sbox_authelia_host "${web}")" ]]; then
        _bad "SBOX_AUTHELIA_HOST ${auth_host_env} differs from $(sbox_authelia_host "${web}") (SFTPGo and qui reach Authelia under the web host)."
      fi
    else
      _row "SBOX_HOSTNAME:" "(cannot read ${env_file}; run with sudo)"
      env_host=${expect_short}
    fi
    if ! command -v docker >/dev/null 2>&1; then
      _row "containers:" "(docker is not installed)"
    elif ! docker ps -q >/dev/null 2>&1; then
      _row "containers:" "(run with sudo to inspect containers)"
    else
      local app uses st state chost n_ok=0 n_drift=0
      while read -r app uses; do
        ((uses)) || continue
        st=$(_sbox_container_state "${app}")
        [[ -n "${st}" ]] || continue
        state=${st%% *}
        chost=${st#* }
        if [[ "${chost}" == "${env_host}" ]]; then
          n_ok=$((n_ok + 1))
        else
          n_drift=$((n_drift + 1))
          _bad "container ${app} (${state}) runs with host name ${chost}, not ${env_host}; it needs to be re-created."
        fi
      done < <(_sbox_hostname_docker_apps)
      _row "containers:" "${n_ok} with host name ${env_host}, ${n_drift} drifted"
    fi
  fi

  if sbox_marker_installed nginx; then
    printf '\nWeb and TLS\n'
    local site="${SBOX_NGINX_DIR}/sites-available/sbox.conf" server_name="" name dir used
    if [[ -r "${site}" ]]; then
      server_name=$(awk '$1 == "server_name" && $2 != "_;" { $1 = ""; sub(/^ +/, ""); sub(/;[[:space:]]*$/, ""); print; exit }' "${site}")
    fi
    _row "nginx server_name:" "${server_name:-(not found in ${site})}"
    local expect_sn="${web}${web_alias:+ ${web_alias}}"
    if [[ -n "${server_name}" && "${server_name}" != "${expect_sn}" ]]; then
      _bad "nginx serves ${server_name}, expected ${expect_sn} (SBOX_WEB_HOST${web_alias:+ and SBOX_WEB_ALIAS})."
    fi
    local web_cert="${SBOX_NGINX_SSL}/${web}/fullchain.pem" covers=""
    # Information only, not drift: sbox hostname alias --nossl is a choice.
    if [[ -n "${web_alias}" && -f "${web_cert}" ]] && ! sbox_cert_selfsigned "${web_cert}"; then
      if _sbox_cert_has_san "${web_cert}" "${web_alias}"; then
        covers=", covers ${web} and ${web_alias}"
      else
        covers=", covers ${web} only"
      fi
    fi
    _row "certificate:" "${web}: $(_sbox_cert_describe "${web}")${covers}"
    if [[ -d "${SBOX_NGINX_SSL}" ]]; then
      for dir in "${SBOX_NGINX_SSL}"/*/; do
        [[ -d "${dir}" ]] || continue
        dir=${dir%/}
        name=${dir##*/}
        [[ "${name}" != "${web}" ]] || continue
        used="unused"
        _sbox_cert_referenced "${name}" && used="still named in a config file"
        _row "other certificate:" "${name}: $(_sbox_cert_describe "${name}") (${used})"
      done
    fi
    if [[ -f "${SBOX_AUTHELIA_CONF}" ]]; then
      if [[ -r "${SBOX_AUTHELIA_CONF}" ]]; then
        local a_urls a_url a_issuer want
        want=$(sbox_authelia_host "${web}")
        # One portal per cookie domain; the primary host's comes first.
        a_urls=$(sed -n 's/^[[:space:]]*authelia_url:[[:space:]]*"\{0,1\}\([^"]*\)"\{0,1\}[[:space:]]*$/\1/p' "${SBOX_AUTHELIA_CONF}")
        a_url=${a_urls%%$'\n'*}
        a_issuer=$(sed -n 's/^[[:space:]]*issuer:[[:space:]]*"\{0,1\}\([^"]*\)"\{0,1\}[[:space:]]*$/\1/p' "${SBOX_AUTHELIA_CONF}" | head -n 1)
        _row "Authelia portal:" "${a_url:-(not found)}"
        _row "Authelia TOTP issuer:" "${a_issuer:-(not found)}"
        if ! grep -qxF "https://${want}/authelia" <<<"${a_urls}"; then
          _bad "Authelia's cookie domain/portal is ${a_url:-unset}, expected https://${want}/authelia."
        fi
        if [[ -n "${web_alias}" ]]; then
          if grep -qxF "https://${web_alias}/authelia" <<<"${a_urls}"; then
            _row "Authelia alias portal:" "https://${web_alias}/authelia"
          else
            _row "Authelia alias portal:" "(not found)"
            _bad "Authelia has no cookie domain/portal for the secondary host name ${web_alias}."
          fi
        fi
      else
        _row "Authelia:" "(run with sudo to read ${SBOX_AUTHELIA_CONF})"
      fi
    fi
    if sbox_marker_installed dashboard; then
      if [[ -r "${SBOX_DASH_CONFIG}" ]]; then
        local allowed
        allowed=$(sed -n 's/^allowed_hosts = \[\(.*\)\]$/\1/p' "${SBOX_DASH_CONFIG}" | tr -d '"')
        _row "dashboard allowed_hosts:" "${allowed:-(not found)}"
        local expect_allowed="${web}${web_alias:+, ${web_alias}}"
        if [[ "${allowed}" != "${expect_allowed}" ]]; then
          _bad "the dashboard accepts ${allowed:-nothing}, not ${expect_allowed}."
        fi
      else
        _row "dashboard allowed_hosts:" "(cannot read ${SBOX_DASH_CONFIG})"
      fi
    fi
  fi

  local apps_header=0
  _apps() {
    ((apps_header)) || printf '\nOther apps\n'
    apps_header=1
  }
  if sbox_marker_installed vsftpd; then
    _apps
    local cert=""
    [[ -r "${SBOX_VSFTPD_CONF}" ]] && cert=$(sed -n 's/^rsa_cert_file=//p' "${SBOX_VSFTPD_CONF}" | head -n 1)
    _row "vsftpd certificate:" "${cert:-(not found in ${SBOX_VSFTPD_CONF})}"
    if [[ -n "${cert}" && "${cert}" != */"${web}"/fullchain.pem ]]; then
      _bad "vsftpd uses ${cert}, not the certificate of ${web}."
    fi
  fi
  local oidc_app oidc_label oidc_key oidc cfg
  while read -r oidc_app oidc_label oidc_key; do
    sbox_marker_installed "${oidc_app}" || continue
    sbox_conf_get SBOX_MASTER >/dev/null 2>&1 || continue
    _apps
    cfg=""
    oidc="$(sbox_docker_dir 2>/dev/null)/${oidc_app}/oidc.env"
    if [[ -r "${oidc}" ]]; then
      # Only the URL: the file also holds the client secret.
      cfg=$(sed -n "s/^${oidc_key}=//p" "${oidc}" | head -n 1)
      _row "${oidc_label} OpenID config URL:" "${cfg:-(not set)}"
      if [[ "${cfg}" != "https://$(sbox_authelia_host "${web}")/authelia" ]]; then
        _bad "${oidc_label} signs in through ${cfg:-nothing}, expected https://$(sbox_authelia_host "${web}")/authelia."
      fi
    elif [[ -e "${oidc}" ]]; then
      _row "${oidc_label} OpenID config URL:" "(run with sudo to read ${oidc})"
    else
      _row "${oidc_label} OpenID config URL:" "(no ${oidc})"
    fi
  done <<'APPS'
sftpgo SFTPGo SFTPGO_HTTPD__BINDINGS__0__OIDC__CONFIG_URL
qui qui QUI__OIDC_ISSUER
APPS
  if sbox_marker_installed wireguard; then
    _apps
    local ep kind="host name"
    ep=$(sbox_conf_get SBOX_WG_ENDPOINT 2>/dev/null || true)
    sbox_is_ip_address "${ep}" && kind="IP address"
    [[ -n "${ep}" ]] || kind="not set"
    _row "WireGuard endpoint:" "${ep:-(none)} (${kind})"
  fi
  if sbox_marker_installed rtorrent && [[ -f "${SBOX_RT_DOOR_CONF}" ]]; then
    _apps
    _row "ruTorrent add-only door:" "https://${web}/rtorrent-add"
    local door_home door_url=""
    door_home=$(sbox_master_home 2>/dev/null || true)
    if [[ -n "${door_home}" && -r "${door_home}/${SBOX_RT_DOOR_FILE}" ]]; then
      door_url=$(sed -n 's/^  URL:[[:space:]]*//p' "${door_home}/${SBOX_RT_DOOR_FILE}" | head -n 1)
      if [[ -n "${door_url}" && "${door_url}" != "https://${web}/rtorrent-add" ]]; then
        _bad "${door_home}/${SBOX_RT_DOOR_FILE} still names ${door_url}."
      fi
    fi
  fi

  printf '\n'
  if ((${#drift[@]} == 0)); then
    printf 'Everything names %s. Rename the server with: sudo sbox hostname set <new-host>\n' "${web}"
  else
    printf '%d setting(s) do not match (marked !). sudo sbox hostname set %s puts them in line again.\n' "${#drift[@]}" "${web}"
  fi
}

# sbox_hostname_set <host> <letsencrypt: yes|no|ask> <email> <old cert:
# remove|keep|ask>: rename the server (see the section comment). Nothing is
# changed before every check passed; after that every step runs even when
# Let's Encrypt or one container fails, so the server is never left half
# renamed (exit 1 then, with the reason in the summary).
sbox_hostname_set() {
  local new_host=${1:-} le_mode=${2:-ask} le_email=${3:-} old_cert_mode=${4:-ask}
  local new_short label master
  local -a labels=()

  # --- 1. checks, before anything changes -----------------------------------
  sbox_require_root "sbox hostname set"
  new_host=${new_host,,}
  [[ -n "${new_host}" ]] || usage_error "sbox hostname set needs a host name. See sbox hostname --help"
  if sbox_is_ip_address "${new_host}"; then
    usage_error "${new_host} is an IP address; a host name cannot be one."
  fi
  sbox_hostname_ok "${new_host}" || usage_error "${new_host} is not a valid host name (letters, digits, hyphens; labels separated by single dots)."
  IFS=. read -r -a labels <<<"${new_host}"
  for label in "${labels[@]}"; do
    [[ "${label}" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || usage_error "${new_host}: label '${label}' is not valid (1-63 letters, digits or hyphens, not starting or ending with a hyphen)."
  done
  new_short=${new_host%%.*}
  if [[ "${le_mode}" == yes ]]; then
    sbox_marker_installed nginx || die "--letsencrypt needs the nginx app (sudo sbox install nginx). Nothing was changed."
    sbox_public_hostname_ok "${new_host}" || usage_error "--letsencrypt needs a public DNS name (with a dot and a real top-level domain), not ${new_host}."
  fi
  if [[ -n "${le_email}" && ! "${le_email}" =~ ^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$ ]]; then
    usage_error "${le_email} does not look like an email address."
  fi
  master=$(master_user)

  local old_os_host old_sbox_host old_web_host
  old_os_host=$(sbox_os_hostname)
  old_sbox_host=$(sbox_conf_get SBOX_HOSTNAME 2>/dev/null || true)
  old_web_host=$(sbox_web_host)

  # --- 2. Let's Encrypt or not -------------------------------------------------
  local want_le=0
  case "${le_mode}" in
    yes) want_le=1 ;;
    no) want_le=0 ;;
    *)
      if sbox_marker_installed nginx && sbox_public_hostname_ok "${new_host}" && ! sbox_letsencrypt_installed "${new_host}"; then
        if sbox_dry_run; then
          log "Would not request a Let's Encrypt certificate for ${new_host} (pass --letsencrypt to request one in the same run)."
        elif sbox_noninteractive; then
          log "No Let's Encrypt certificate requested for ${new_host} (non-interactive; pass --letsencrypt to request one)."
        elif ask_yesno "Also request a new Let's Encrypt certificate for ${new_host} now? (DNS A/AAAA for ${new_host} must already point to this server. Choose No to keep a self-signed certificate for now and run \`sudo sbox install letsencrypt\` later.)" 14; then
          want_le=1
        fi
      fi
      ;;
  esac

  log "Renaming this server: ${old_os_host:-?} (sbox-pack: ${old_sbox_host:-?}, web: ${old_web_host:-?}) -> ${new_host} (containers: ${new_short})."
  local -a done_items=() reminders=() failed=()

  # --- 3. OS host name and /etc/hosts ------------------------------------------
  if [[ "${old_os_host}" != "${new_host}" ]]; then
    sbox_os_hostname_set "${new_host}"
    done_items+=("OS host name: ${new_host}")
  fi
  local hosts_out
  hosts_out=$(sbox_hosts_update "${new_host}" "${new_short}" "${old_os_host}" "${old_sbox_host}" "${old_web_host}") ||
    die "could not update ${SBOX_HOSTS_FILE}."
  if [[ "${hosts_out}" == changed ]]; then
    log "${SBOX_HOSTS_FILE}: names updated for ${new_host}."
    done_items+=("${SBOX_HOSTS_FILE}")
  fi

  # --- 4. sbox.conf ------------------------------------------------------------
  sbox_conf_set SBOX_HOSTNAME "${new_host}"
  if sbox_marker_installed nginx || sbox_conf_get SBOX_WEB_HOST >/dev/null 2>&1; then
    sbox_conf_set SBOX_WEB_HOST "${new_host}"
  fi
  done_items+=("${SBOX_CONF}: SBOX_HOSTNAME, SBOX_WEB_HOST")
  # A secondary web host name stays, unless the new name makes it a duplicate
  # or a parent/child of the primary one (Authelia would reject that).
  local web_alias
  web_alias=$(sbox_conf_get SBOX_WEB_ALIAS 2>/dev/null || true)
  if [[ -n "${web_alias}" ]] &&
    { sbox_authelia_domains_overlap "${web_alias}" "${new_host}" ||
      sbox_authelia_domains_overlap "${web_alias}" "$(sbox_authelia_host "${new_host}")"; }; then
    sbox_conf_unset SBOX_WEB_ALIAS
    log "Cleared SBOX_WEB_ALIAS ${web_alias} because it conflicts with the new host name ${new_host}."
    done_items+=("${SBOX_CONF}: SBOX_WEB_ALIAS ${web_alias} cleared (it conflicts with ${new_host})")
  fi

  # --- 5. ~/docker/.env (containers' host name) --------------------------------
  local env_file="" docker_on=0 app uses st
  local -A ct_state=() ct_uses=()
  if sbox_marker_installed docker; then
    env_file=$(sbox_compose_env_file)
    [[ -f "${env_file}" ]] && docker_on=1
  fi
  if ((docker_on)); then
    # How each container is now (running or not), before anything touches
    # it: a stopped container stays stopped.
    while read -r app uses; do
      ct_uses[${app}]=${uses}
      st=""
      command -v docker >/dev/null 2>&1 && st=$(_sbox_container_state "${app}")
      ct_state[${app}]=${st:-absent}
    done < <(_sbox_hostname_docker_apps)
    sbox_conf_set SBOX_HOSTNAME "${new_short}" "${env_file}"
    done_items+=("${env_file}: SBOX_HOSTNAME=${new_short}")
  fi

  # --- 6. nginx, certificate, Authelia, vsftpd, dashboard, Let's Encrypt -------
  local le_failed=0
  if sbox_marker_installed nginx; then
    sbox_nginx_selfsigned "${new_host}"
    sbox_nginx_render_site "${new_host}"
    sbox_nginx_reload
    done_items+=("nginx site: server_name ${new_host}")
    if [[ -f "${SBOX_AUTHELIA_CONF}" ]]; then
      sbox_authelia_render_config "${new_host}"
      sbox_authelia_refresh_user_email "${master}" "${new_host}"
      sbox_systemctl restart authelia.service
      if sbox_systemd_running && ! sbox_dry_run; then
        _sbox_wait_url "http://127.0.0.1:9091/authelia/api/health" 30 || warn "Authelia did not answer on its health URL within 30 s (see: journalctl -u authelia)."
      fi
      done_items+=("Authelia: https://$(sbox_authelia_host "${new_host}")/authelia")
    fi
    if sbox_marker_installed vsftpd; then
      sbox_vsftpd_render "${new_host}"
      sbox_systemctl restart vsftpd.service
      done_items+=("vsftpd: certificate of ${new_host}")
    fi
    sbox_dash_refresh
    sbox_marker_installed dashboard && done_items+=("dashboard: allowed_hosts ${new_host}")
    if ((want_le)); then
      local -a le_args=(--hostname "${new_host}")
      [[ -z "${le_email}" ]] || le_args+=(--email "${le_email}")
      if sbox_dry_run; then
        log "Would run: sbox-le-install.sh ${le_args[*]}"
      else
        sbox_fetch letsencrypt/sbox-le-install.sh
        sbox_fetch letsencrypt/sbox-deploy
        if bash "$(sbox_root)/letsencrypt/sbox-le-install.sh" "${le_args[@]}"; then
          done_items+=("Let's Encrypt certificate for ${new_host}")
        else
          le_failed=1
          failed+=("Let's Encrypt for ${new_host}: the server WAS renamed (certificate now: $(_sbox_cert_describe "${new_host}")); fix DNS, then: sudo sbox install letsencrypt")
          warn "Let's Encrypt failed for ${new_host}. The server WAS renamed to ${new_host} all the same (certificate now: $(_sbox_cert_describe "${new_host}")). Once DNS for ${new_host} points here, run: sudo sbox install letsencrypt"
        fi
      fi
    fi
    sbox_nginx_drop_placeholders
  fi

  # --- 7. SFTPGo, qui and the containers -----------------------------------------
  if ((docker_on)); then
    if sbox_marker_installed sftpgo; then
      if sbox_sftpgo_oidc_refresh "${new_host}"; then
        done_items+=("SFTPGo: OpenID Connect via https://$(sbox_authelia_host "${new_host}")/authelia")
      fi
    fi
    if sbox_marker_installed qui; then
      if sbox_qui_oidc_refresh "${new_host}"; then
        done_items+=("qui: OpenID Connect via https://$(sbox_authelia_host "${new_host}")/authelia")
      fi
    fi
    local state chost need n_re=0
    for app in "${!ct_state[@]}"; do
      st=${ct_state[${app}]}
      if [[ "${st}" == absent ]]; then
        log "${app}: no container yet; it gets the new host name when it is created."
        continue
      fi
      state=${st%% *}
      chost=${st#* }
      need=0
      [[ "${app}" == sftpgo || "${app}" == qui ]] && need=1
      if [[ "${ct_uses[${app}]}" == 1 && "${chost}" != "${new_short}" ]]; then
        need=1
      fi
      ((need)) || continue
      if [[ "${state}" == running || "${state}" == restarting ]]; then
        if sbox_compose up -d --no-deps --force-recreate "${app}"; then
          n_re=$((n_re + 1))
        else
          failed+=("container ${app}: re-create failed (sudo sbox update ${app}, or docker compose up -d ${app} in ~/docker)")
        fi
      else
        # Re-created with the new settings, but not started: it was stopped.
        if sbox_compose up --no-start --no-deps --force-recreate "${app}"; then
          n_re=$((n_re + 1))
        else
          failed+=("container ${app}: re-create failed")
        fi
      fi
    done
    ((n_re == 0)) || done_items+=("${n_re} container(s) re-created with host name ${new_short} (stopped ones stay stopped)")
    if [[ -x "$(sbox_root)/scripts/sbox-docker-status" ]] && ! sbox_dry_run; then
      "$(sbox_root)/scripts/sbox-docker-status" >/dev/null 2>&1 || true
    fi
  fi

  # --- 8. other files that name the host -----------------------------------------
  if sbox_marker_installed rtorrent; then
    local door
    door="$(sbox_master_home)/${SBOX_RT_DOOR_FILE}"
    if [[ -f "${door}" && ! -L "${door}" ]]; then
      sbox_rtorrent_add_door_refresh_host "${new_host}"
      done_items+=("${door}: https://${new_host}/rtorrent-add")
      reminders+=("ruTorrent add-only door: set https://${new_host}/rtorrent-add in your browser add-on (token unchanged).")
    fi
  fi
  if sbox_marker_installed wireguard; then
    local ep
    ep=$(sbox_conf_get SBOX_WG_ENDPOINT 2>/dev/null || true)
    if [[ -n "${ep}" && "${ep}" != "${new_host}" ]] && ! sbox_is_ip_address "${ep}" &&
      { [[ "${ep}" == "${old_sbox_host}" ]] || [[ "${ep}" == "${old_web_host}" ]]; }; then
      sbox_conf_set SBOX_WG_ENDPOINT "${new_host}"
      done_items+=("WireGuard endpoint: ${new_host}:<port>")
      reminders+=("WireGuard: peers already on your devices still connect to ${ep} until you change their Endpoint (sudo sbox wg peer sync rewrites the copies in ~/.wireguard).")
    fi
  fi
  sbox_guide_write
  if [[ -x "$(sbox_root)/scripts/sbox-health" ]] && ! sbox_dry_run; then
    "$(sbox_root)/scripts/sbox-health" >/dev/null 2>&1 || true
  fi

  # --- 9. the old Let's Encrypt certificate --------------------------------------
  if sbox_marker_installed nginx && [[ -n "${old_web_host}" && "${old_web_host}" != "${new_host}" ]] && sbox_hostname_ok "${old_web_host}"; then
    _sbox_hostname_old_cert "${old_web_host}" "${old_cert_mode}"
  fi

  # --- 10. summary ---------------------------------------------------------------
  if sbox_marker_installed syncthing; then
    reminders+=("Syncthing: its device name stays as it is until you rename it (Actions > Settings > General > Device Name).")
  fi
  if [[ -f "${SBOX_AUTHELIA_CONF}" && "$(sbox_authelia_policy)" == two_factor ]]; then
    reminders+=("Authelia TOTP: your authenticator entries keep working; only new enrolments show ${new_host} as issuer.")
  fi
  reminders+=("Bookmarks and other clients (FTP programs, browser bookmarks, add-ons) still name ${old_web_host:-the old name}: point them at ${new_host}.")
  local line
  if sbox_dry_run; then
    log "Dry run: nothing was changed."
    return 0
  fi
  log ""
  log "Renamed to ${new_host}. Updated:"
  for line in "${done_items[@]}"; do log "  - ${line}"; done
  log "Not changed by sbox-pack (yours to do):"
  for line in "${reminders[@]}"; do log "  - ${line}"; done
  if ((${#failed[@]} > 0)); then
    log "Needs attention:"
    for line in "${failed[@]}"; do log "  - ${line}"; done
    log "Check with: sbox hostname"
    return 1
  fi
  log "Check with: sbox hostname"
  ((le_failed == 0))
}

# The certificate of the old web host after a rename: Let's Encrypt keeps
# renewing it (and the dashboard warns when it expires once the name points
# elsewhere). Removed only when no config file names it any more: with
# --remove-old-cert, after a yes in a terminal, never unattended (then the
# command to do it later is shown).
_sbox_hostname_old_cert() {
  local old=$1 mode=$2 renewal dir
  renewal="${SBOX_LE_DIR:-/etc/letsencrypt}/renewal/${old}.conf"
  dir="${SBOX_NGINX_SSL}/${old}"
  if [[ ! -f "${renewal}" ]] && { [[ ! -f "${dir}/fullchain.pem" ]] || sbox_cert_selfsigned "${dir}/fullchain.pem"; }; then
    return 0
  fi
  if _sbox_cert_referenced "${old}"; then
    log "Keeping the certificate of ${old}: a file in ${SBOX_NGINX_DIR} or ${SBOX_VSFTPD_CONF} still names it."
    return 0
  fi
  local later="sudo certbot delete --cert-name ${old} && sudo rm -rf ${dir}"
  case "${mode}" in
    remove) ;;
    keep)
      log "Kept the unused certificate of ${old}. Remove it later with: ${later}"
      return 0
      ;;
    *)
      if sbox_noninteractive || sbox_dry_run; then
        log "Kept the unused certificate of ${old}. Remove it later with: ${later}"
        return 0
      fi
      if ! ask_yesno "The Let's Encrypt certificate of ${old} is not used any more. Remove it? (Otherwise certbot keeps renewing it, and renewals and expiry alerts fail once ${old} points at another server.)" 14; then
        log "Kept the certificate of ${old}. Remove it later with: ${later}"
        return 0
      fi
      ;;
  esac
  if [[ -f "${renewal}" ]]; then
    if command -v certbot >/dev/null 2>&1; then
      sbox_run certbot delete --non-interactive --cert-name "${old}" || warn "certbot delete --cert-name ${old} failed; see /var/log/letsencrypt/letsencrypt.log."
    else
      warn "certbot is not installed; ${renewal} stays."
    fi
  fi
  sbox_run rm -rf -- "${dir}"
  log "Removed the certificate of ${old}."
  if [[ -x "$(sbox_root)/scripts/sbox-health" ]] && ! sbox_dry_run; then
    "$(sbox_root)/scripts/sbox-health" >/dev/null 2>&1 || true
  fi
}

# What depends on SBOX_WEB_ALIAS, rendered again for the web host.
_sbox_hostname_alias_apply() {
  local web=$1
  sbox_nginx_render_site "${web}"
  sbox_nginx_reload
  if [[ -f "${SBOX_AUTHELIA_CONF}" ]]; then
    sbox_authelia_render_config "${web}"
    sbox_systemctl restart authelia.service
    if sbox_systemd_running && ! sbox_dry_run; then
      _sbox_wait_url "http://127.0.0.1:9091/authelia/api/health" 30 || warn "Authelia did not answer on its health URL within 30 s (see: journalctl -u authelia)."
    fi
  fi
  sbox_dash_refresh
}

# sbox hostname alias [<host> | --clear] [ssl|nossl]: show, set or remove the
# secondary web host name, e.g. a CDN name next to a primary name that stays
# DNS-only for SSH, FTP and WireGuard. nginx's server_name, Authelia's domains
# and the dashboard's allowed_hosts follow it. With ssl (the default) and a
# Let's Encrypt certificate for SBOX_WEB_HOST, that certificate gets the name
# as a second one, or loses it on --clear; nossl leaves the certificate as it
# is. Everything else stays on SBOX_WEB_HOST. The alias is applied before
# certbot runs and stays when certbot fails (exit 1 then). Showing is
# read-only and needs no root.
sbox_hostname_alias() {
  local arg=${1:-} ssl_mode=${2:-ssl} web current name label cert le_failed=0 tls_note
  local -a labels=()
  current=$(sbox_conf_get SBOX_WEB_ALIAS 2>/dev/null || true)
  web=$(sbox_web_host)

  if [[ -z "${arg}" ]]; then
    if [[ -z "${current}" ]]; then
      printf 'No secondary web hostname is set.\n'
    else
      printf 'Secondary web hostname (SBOX_WEB_ALIAS): %s\n' "${current}"
      if [[ -z "$(sbox_web_alias "${web}")" ]]; then
        printf 'It is ignored: it overlaps the web host %s.\n' "${web}"
      fi
    fi
    return 0
  fi

  if [[ "${arg}" == --clear ]]; then
    sbox_require_root "sbox hostname alias --clear"
    sbox_marker_installed nginx || die "sbox hostname alias needs the nginx app (sudo sbox install nginx). Nothing was changed."
    if [[ -z "${current}" ]]; then
      log "No secondary web hostname is set."
      return 0
    fi
    sbox_conf_unset SBOX_WEB_ALIAS
    _sbox_hostname_alias_apply "${web}"
    # A certificate that keeps the removed name fails to renew once that name
    # no longer reaches this server.
    if [[ "${ssl_mode}" == ssl ]] && sbox_letsencrypt_installed "${web}" && sbox_public_hostname_ok "${web}" &&
      _sbox_cert_has_san "${SBOX_NGINX_SSL}/${web}/fullchain.pem" "${current}"; then
      if sbox_dry_run; then
        log "Would run: sbox-le-install.sh --hostname ${web} --no-alias"
      else
        sbox_fetch letsencrypt/sbox-le-install.sh
        sbox_fetch letsencrypt/sbox-deploy
        if ! bash "$(sbox_root)/letsencrypt/sbox-le-install.sh" --hostname "${web}" --no-alias; then
          le_failed=1
          warn "The secondary web hostname ${current} WAS removed, but refreshing the Let's Encrypt certificate of ${web} to drop ${current} failed. Retry with: sudo sbox install letsencrypt"
        fi
      fi
    fi
    if sbox_dry_run; then
      log "Dry run: nothing was changed."
    else
      log "Removed the secondary web hostname ${current}. The server answers as ${web}."
    fi
    ((le_failed == 0)) || return 1
    return 0
  fi

  # Every check before anything changes.
  sbox_require_root "sbox hostname alias"
  name=${arg,,}
  if sbox_is_ip_address "${name}"; then
    usage_error "${name} is an IP address; the secondary web hostname must be a name."
  fi
  sbox_hostname_ok "${name}" || usage_error "${name} is not a valid host name (letters, digits, hyphens; labels separated by single dots)."
  IFS=. read -r -a labels <<<"${name}"
  for label in "${labels[@]}"; do
    [[ "${label}" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || usage_error "${name}: label '${label}' is not valid (1-63 letters, digits or hyphens, not starting or ending with a hyphen)."
  done
  [[ "${name}" == *.* ]] || usage_error "${name} has no dot; Authelia needs one in a cookie domain."
  sbox_marker_installed nginx || die "sbox hostname alias needs the nginx app (sudo sbox install nginx). Nothing was changed."
  if sbox_authelia_domains_overlap "${name}" "${web}" ||
    sbox_authelia_domains_overlap "${name}" "$(sbox_authelia_host "${web}")"; then
    usage_error "${name} conflicts with the web host ${web}: Authelia's cookie domains cannot be the same name or a parent/child pair. Use a sibling name (cdn.example.com next to www.example.com) or another domain."
  fi

  sbox_conf_set SBOX_WEB_ALIAS "${name}"
  _sbox_hostname_alias_apply "${web}"

  cert="${SBOX_NGINX_SSL}/${web}/fullchain.pem"
  tls_note="The TLS certificate stays ${web}'s (enough for Cloudflare SSL/TLS mode Full; Full (Strict) needs a certificate that covers ${name})."
  if [[ "${ssl_mode}" == nossl ]]; then
    tls_note="--nossl: the certificate of ${web} stays as it is (enough for Cloudflare SSL/TLS mode Full)."
  elif ! sbox_letsencrypt_installed "${web}"; then
    tls_note="No Let's Encrypt certificate is installed for ${web} yet; run sudo sbox install letsencrypt later to cover both names."
  elif ! sbox_public_hostname_ok "${web}" || ! sbox_public_hostname_ok "${name}"; then
    tls_note="${tls_note} Let's Encrypt only issues for public DNS names."
  else
    tls_note="The Let's Encrypt certificate covers both ${web} and ${name} (works directly and with Cloudflare SSL/TLS mode Full (Strict))."
    if _sbox_cert_has_san "${cert}" "${name}"; then
      log "The Let's Encrypt certificate of ${web} already covers ${name}."
    elif sbox_dry_run; then
      log "Would run: sbox-le-install.sh --hostname ${web} --alias ${name}"
    else
      sbox_fetch letsencrypt/sbox-le-install.sh
      sbox_fetch letsencrypt/sbox-deploy
      if ! bash "$(sbox_root)/letsencrypt/sbox-le-install.sh" --hostname "${web}" --alias "${name}"; then
        le_failed=1
        tls_note="Let's Encrypt failed: the TLS certificate is still the one of ${web} (see the warning above)."
        warn "The alias ${name} IS active with the existing certificate of ${web} (enough for Cloudflare SSL/TLS mode Full), but Let's Encrypt could not validate it (HTTP-01 on ${name}: check its DNS record, and Cloudflare's Always Use HTTPS and Bot Fight Mode). Retry with: sudo sbox hostname alias ${name} (or sudo sbox install letsencrypt)."
      fi
    fi
  fi

  if sbox_dry_run; then
    log "Dry run: nothing was changed."
    return 0
  fi
  printf '\nSecondary web hostname: %s\n' "${name}"
  printf '  - Active on both https://%s/ and https://%s/. Authelia keeps a separate login session per host name; an existing TOTP works on both; the dashboard accepts both.\n' "${web}" "${name}"
  printf '  - %s\n' "${tls_note}"
  printf '  - OpenID Connect apps (SFTPGo WebClient, qui) send the sign-in to %s; SFTPGo public share links (/sftpgo/web/client/pubshares/...) work directly on %s.\n' "${web}" "${name}"
  printf '  - Remove it any time with: sudo sbox hostname alias --clear\n'
  ((le_failed == 0))
}
