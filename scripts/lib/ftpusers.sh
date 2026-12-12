#!/usr/bin/env bash
# lib/ftpusers.sh — sbox adduser | deluser | passwd | users | fixperms.
#
# Sourced by scripts/sbox (after common.sh) when the vsftpd app is installed;
# it ships with that app. These commands manage FTP-only accounts and
# nothing else, unlike Swizzin's `box adduser`:
#   - shell /usr/sbin/nologin, own group, home /home/<name> (2770)
#   - group ftponly, which sshd denies (DenyGroups ftponly, base app): no
#     SSH login and no port-forwarding tunnel to the 127.0.0.1 services
#   - not in sudo, no sudoers entry, not in AllowUsers, not in the web
#     password file, not in /etc/vsftpd.chroot_list (so vsftpd jails them in
#     their home)
#   - the master user is in the account's group, so with vsftpd's
#     local_umask 007 the master can read and change every upload
# Passwords are typed twice (hidden) or read from stdin with
# --password-stdin, and reach chpasswd on stdin only: never an argument,
# never logged.
#
# Every command refuses the master user and any account that is not in
# group ftponly.

SBOX_FTP_GROUP=ftponly
SBOX_FTP_SHELL=/usr/sbin/nologin
SBOX_FTP_HOME_BASE="${SBOX_FTP_HOME_BASE:-/home}"

_sbox_ftp_require_vsftpd() {
  sbox_marker_installed vsftpd || die "FTP accounts need the vsftpd app: sudo sbox install vsftpd"
}

_sbox_ftp_members() {
  getent group "${SBOX_FTP_GROUP}" | cut -d: -f4 | tr ',' '\n' | sed '/^$/d'
}

# An existing FTP-only account: valid name, in ftponly, not the master user,
# a normal uid, and the home sbox adduser gives it. Everything that changes
# files below that home relies on this check.
_sbox_ftp_assert_account() {
  local name=$1 master entry uid home shell
  sbox_username_valid "${name}" || die "invalid user name: ${name}"
  master=$(master_user)
  [[ "${name}" != "${master}" ]] || die "${name} is the master user. These commands only manage FTP-only accounts."
  entry=$(getent passwd "${name}") || die "no such user: ${name}"
  _sbox_ftp_members | grep -qx -- "${name}" || die "${name} is not an FTP-only account (not in group ${SBOX_FTP_GROUP}). Nothing was changed."
  IFS=: read -r _ _ uid _ _ home shell <<<"${entry}"
  ((uid >= 1000 && uid < 60000)) || die "${name} has uid ${uid}, not a normal account. Nothing was changed."
  [[ "${home}" == "${SBOX_FTP_HOME_BASE}/${name}" ]] || die "${name}'s home is ${home}, not ${SBOX_FTP_HOME_BASE}/${name}. Nothing was changed."
  [[ "${shell}" == "${SBOX_FTP_SHELL}" ]] || die "${name}'s shell is ${shell}, not ${SBOX_FTP_SHELL}. Nothing was changed."
}

# A new password into the variable named by $2: one line from stdin with
# --password-stdin ($1 = 1), otherwise typed twice without echo.
_sbox_ftp_read_password() {
  local from_stdin=$1
  local -n _pw=$2
  local first="" second=""
  if ((from_stdin)); then
    IFS= read -r first || [[ -n "${first}" ]] || die "could not read the password from stdin."
    first=${first%$'\r'}
  else
    [[ -t 0 ]] || die "no terminal to type the password on. Use --password-stdin."
    IFS= read -r -s -p "Password: " first || die "cancelled"
    printf '\n' >&2
    IFS= read -r -s -p "Repeat the password: " second || die "cancelled"
    printf '\n' >&2
    if [[ "${first}" != "${second}" ]]; then
      first="" second=""
      die "the two passwords do not match."
    fi
  fi
  second=""
  if ((${#first} < SBOX_PASSWORD_MIN)); then
    first=""
    die "the password must have at least ${SBOX_PASSWORD_MIN} characters."
  fi
  _pw=${first}
  first=""
}

# chpasswd reads "name:password" on stdin. printf is a shell builtin, so the
# password never shows up in the process list.
_sbox_ftp_set_password() {
  local name=$1
  local -n _secret=$2
  if sbox_dry_run; then
    log "Would set the password of ${name}."
    return 0
  fi
  printf '%s:%s\n' "${name}" "${_secret}" | chpasswd || die "chpasswd failed for ${name}."
}

sbox_ftp_adduser() {
  local name="" uid="" dirs="" from_stdin=0
  while (($#)); do
    case "$1" in
      --uid)
        [[ $# -ge 2 ]] || usage_error "--uid needs a number"
        uid=$2
        shift 2
        ;;
      --uid=*) uid=${1#*=}; shift ;;
      --dirs)
        [[ $# -ge 2 ]] || usage_error "--dirs needs a comma-separated list"
        dirs=$2
        shift 2
        ;;
      --dirs=*) dirs=${1#*=}; shift ;;
      --password-stdin) from_stdin=1; shift ;;
      --dry-run) export SBOX_DRY_RUN=1; shift ;;
      -*) usage_error "unknown option: $1" ;;
      *)
        [[ -z "${name}" ]] || usage_error "sbox adduser takes one name"
        name=$1
        shift
        ;;
    esac
  done
  [[ -n "${name}" ]] || usage_error "sbox adduser needs a name. See sbox adduser --help"
  sbox_require_root "sbox adduser"
  _sbox_ftp_require_vsftpd
  local master
  master=$(master_user)
  [[ "${name}" != "${master}" ]] || die "${name} is the master user."
  sbox_validate_new_username "${name}"
  if [[ -n "${uid}" ]]; then
    if [[ ! "${uid}" =~ ^[1-9][0-9]*$ ]] || ((uid < 1000 || uid >= 60000)); then
      die "--uid must be a number from 1000 to 59999."
    fi
    ! getent passwd "${uid}" >/dev/null || die "uid ${uid} is already taken by $(getent passwd "${uid}" | cut -d: -f1)."
    ! getent group "${uid}" >/dev/null || die "gid ${uid} is already taken by group $(getent group "${uid}" | cut -d: -f1)."
  fi
  local -a dir_list=()
  local d
  if [[ -n "${dirs}" ]]; then
    IFS=',' read -r -a dir_list <<<"${dirs}"
    for d in "${dir_list[@]}"; do
      [[ "${d}" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]*$ ]] || die "bad directory name in --dirs: '${d}' (letters, digits, . _ -, no slashes)."
    done
  fi
  getent group "${SBOX_FTP_GROUP}" >/dev/null || die "group ${SBOX_FTP_GROUP} is missing; reinstall the vsftpd app."
  if grep -qx -- "${name}" /etc/vsftpd.chroot_list 2>/dev/null; then
    die "${name} is in /etc/vsftpd.chroot_list and would not be jailed. Remove that line first."
  fi
  grep -qx 'local_umask=007' "${SBOX_VSFTPD_CONF}" 2>/dev/null || sbox_dry_run ||
    die "${SBOX_VSFTPD_CONF} does not set local_umask=007; the master could not change uploads. Reinstall the vsftpd app."

  local password=""
  if ! sbox_dry_run; then
    _sbox_ftp_read_password "${from_stdin}" password
  fi

  local home="${SBOX_FTP_HOME_BASE}/${name}"
  [[ ! -e "${home}" && ! -L "${home}" ]] || die "${home} already exists. Move it away or pick another name."
  log "Creating the FTP-only account ${name} (home ${home}, shell ${SBOX_FTP_SHELL}, group ${SBOX_FTP_GROUP})."
  local -a args=(--create-home --home-dir "${home}" --shell "${SBOX_FTP_SHELL}" --user-group --groups "${SBOX_FTP_GROUP}")
  [[ -z "${uid}" ]] || args+=(--uid "${uid}")
  if sbox_dry_run; then
    log "Would run: useradd ${args[*]} --skel <empty> ${name}"
  else
    # An empty skeleton: an FTP share has no use for .bashrc and .profile.
    local skel
    skel=$(mktemp -d)
    if ! useradd "${args[@]}" --skel "${skel}" "${name}"; then
      rmdir "${skel}"
      password=""
      die "useradd failed for ${name}."
    fi
    rmdir "${skel}"
  fi
  _sbox_ftp_set_password "${name}" password
  unset password
  sbox_run usermod -aG "${name}" "${master}"
  sbox_run chown "${name}:${name}" "${home}"
  sbox_run chmod 2770 "${home}"
  for d in "${dir_list[@]+"${dir_list[@]}"}"; do
    sbox_run install -d -m 2770 -o "${name}" -g "${name}" "${home}/${d}"
  done
  log "Done. ${name} can log in with explicit FTP over TLS to $(sbox_web_host):21 and sees only ${home}."
  log "${master} is in group ${name} from the next login, and can then change everything ${name} uploads."
  log "Test: curl --ssl-reqd --user ${name} ftp://$(sbox_web_host)/"
}

sbox_ftp_deluser() {
  local name="" keep_home=0 yes=0
  while (($#)); do
    case "$1" in
      --keep-home) keep_home=1; shift ;;
      --yes) yes=1; shift ;;
      --dry-run) export SBOX_DRY_RUN=1; shift ;;
      -*) usage_error "unknown option: $1" ;;
      *)
        [[ -z "${name}" ]] || usage_error "sbox deluser takes one name"
        name=$1
        shift
        ;;
    esac
  done
  [[ -n "${name}" ]] || usage_error "sbox deluser needs a name. See sbox deluser --help"
  sbox_require_root "sbox deluser"
  _sbox_ftp_assert_account "${name}"
  local home="${SBOX_FTP_HOME_BASE}/${name}" master
  master=$(master_user)
  if ((keep_home == 0 && yes == 0)); then
    if sbox_noninteractive || [[ ! -t 0 ]]; then
      die "refusing to delete ${home} without --yes (or keep it with --keep-home)."
    fi
    ask_yesno "Delete the FTP account ${name} and everything in ${home}? This cannot be undone." || die "cancelled"
  fi
  log "Deleting the FTP-only account ${name}$( ((keep_home)) && printf ', keeping %s' "${home}")."
  sbox_run usermod --lock "${name}"
  # Open FTP sessions run as the user; they end now.
  sbox_run pkill -KILL -u "${name}" || true
  # The group goes with the user only once nobody else is in it.
  if id -nG "${master}" | tr ' ' '\n' | grep -qx -- "${name}"; then
    sbox_run gpasswd -d "${master}" "${name}"
  fi
  if ((keep_home)); then
    sbox_run userdel "${name}"
  else
    sbox_run userdel --remove "${name}"
  fi
  if ! sbox_dry_run && getent group "${name}" >/dev/null; then
    groupdel "${name}"
  fi
  log "Deleted ${name}.$( ((keep_home)) && printf ' %s stays, owned by the old uid.' "${home}")"
}

sbox_ftp_passwd() {
  local name="" from_stdin=0
  while (($#)); do
    case "$1" in
      --password-stdin) from_stdin=1; shift ;;
      --dry-run) export SBOX_DRY_RUN=1; shift ;;
      -*) usage_error "unknown option: $1" ;;
      *)
        [[ -z "${name}" ]] || usage_error "sbox passwd takes one name"
        name=$1
        shift
        ;;
    esac
  done
  [[ -n "${name}" ]] || usage_error "sbox passwd needs a name. See sbox passwd --help"
  sbox_require_root "sbox passwd"
  _sbox_ftp_assert_account "${name}"
  # shellcheck disable=SC2034 # filled and read through namerefs
  local password=""
  if ! sbox_dry_run; then
    _sbox_ftp_read_password "${from_stdin}" password
  fi
  _sbox_ftp_set_password "${name}" password
  unset password
  log "Changed the password of ${name}."
}

# The newest successful FTP login of a user from vsftpd's log (root:adm 0640,
# so only with sudo or for group adm).
_sbox_ftp_last_login() {
  local name=$1 log_file=/var/log/vsftpd.log line
  if [[ ! -e "${log_file}" ]]; then
    printf '%s' "never (this log)"
    return 0
  fi
  if [[ ! -r "${log_file}" ]]; then
    printf '%s' "(sudo shows it)"
    return 0
  fi
  line=$(grep -F "] [${name}] OK LOGIN:" "${log_file}" | tail -n 1 || true)
  if [[ -z "${line}" ]]; then
    printf '%s' "never (this log)"
  else
    printf '%s' "${line%% \[pid*}"
  fi
}

sbox_ftp_users() {
  (($# == 0)) || usage_error "sbox users takes no arguments"
  local -a names=()
  mapfile -t names < <(_sbox_ftp_members | sort)
  if ((${#names[@]} == 0)); then
    printf '%s\n' "No FTP-only accounts. Create one with: sudo sbox adduser <name>"
    return 0
  fi
  printf '%-16s %-6s %-22s %-28s %s\n' USER UID HOME PERMS "LAST FTP LOGIN"
  local name entry uid home perms
  for name in "${names[@]}"; do
    entry=$(getent passwd "${name}") || continue
    IFS=: read -r _ _ uid _ _ home _ <<<"${entry}"
    perms=$(stat -c '%A %U:%G' -- "${home}" 2>/dev/null || printf 'missing')
    printf '%-16s %-6s %-22s %-28s %s\n' "${name}" "${uid}" "${home}" "${perms}" "$(_sbox_ftp_last_login "${name}")"
  done
}

# An old server's fix-up script, generalized: give everything in the home
# back to the account, directories 2770, files 660. Files the master moved or hardlinked
# in keep the master's owner and 644 otherwise. find -P and chown -R do not
# follow symlinks, so nothing outside the home changes. A hardlinked file is
# one inode: it changes for every name it has.
sbox_ftp_fixperms() {
  local name=""
  while (($#)); do
    case "$1" in
      --dry-run) export SBOX_DRY_RUN=1; shift ;;
      -*) usage_error "unknown option: $1" ;;
      *)
        [[ -z "${name}" ]] || usage_error "sbox fixperms takes one name"
        name=$1
        shift
        ;;
    esac
  done
  [[ -n "${name}" ]] || usage_error "sbox fixperms needs a name. See sbox fixperms --help"
  sbox_require_root "sbox fixperms"
  _sbox_ftp_assert_account "${name}"
  local home="${SBOX_FTP_HOME_BASE}/${name}"
  [[ -d "${home}" && ! -L "${home}" ]] || die "${home} is not a directory."
  log "Fixing ownership and modes in ${home}: ${name}:${name}, directories 2770, files 660."
  sbox_run chown -R --no-dereference "${name}:${name}" "${home}"
  sbox_run find -P "${home}" -type d -exec chmod 2770 {} +
  sbox_run find -P "${home}" -type f -exec chmod 660 {} +
  log "Done."
}
