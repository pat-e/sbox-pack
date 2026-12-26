# shellcheck shell=bash
# lib/backup.sh — `sbox backup` and `sbox restore`: the Docker apps' settings (~/docker/<app>,
# and ~/website) in one 7-Zip archive, to keep or to move to another server.
#
# Loaded by scripts/lib/common.sh (at its end), never sourced on its own: it
# defines functions and defaults only and uses the core helpers (log, die,
# sbox_compose, sbox_update_lock, ...) from common.sh and docker.sh.

# ---------------------------------------------------------------------------
# The archive. Paths are relative to the master user's home:
#   sbox-backup.txt   where and when it was made (KEY=VALUE, _sbox_backup_manifest)
#   docker/<app>/     one folder per app
#   website/          the site files of the website app
# Left out, because they belong to one server and not to an app: the Compose
# file and its .env (rendered by sbox-compose), SFTPGo's and qui's OpenID
# Connect settings and certificate bundles, rTorrent's copies of the web login.
# restore leaves them out again, whatever the archive holds, and writes this
# server's own afterwards. Downloads and media are never part of it, nor is
# ~/.config/rclone (a new server often has its own already).
#
# 7z, and everything else that touches the master user's home, runs as the
# master user: a symbolic link planted there cannot make root read or write
# anywhere else.
# ---------------------------------------------------------------------------

# Server-specific files, for 7z a and 7z x alike. An excluded folder goes
# with everything in it. rtorrent/downloads is a folder the image wants and
# sbox-pack does not use (docker/compose.d/rtorrent.yml): only its contents.
SBOX_BACKUP_EXCLUDE=(
  '-x!docker/docker-compose.yml'
  '-x!docker/docker-compose.override.yml'
  '-x!docker/.env'
  '-x!docker/sftpgo/oidc.env'
  '-x!docker/sftpgo/ca-bundle.pem'
  '-x!docker/qui/oidc.env'
  '-x!docker/qui/ca-bundle.pem'
  '-x!docker/rtorrent/passwd'
  '-x!docker/rtorrent/passwd/*'
  '-x!docker/rtorrent/downloads/*'
)

# State for the cleanup trap, which runs after the function that set it is gone.
SBOX_BACKUP_RESTART=() # containers to start again
SBOX_BACKUP_WORK=""    # scratch folder in the master's home
SBOX_BACKUP_NEW=""     # unfinished copy at an --output outside the home

_sbox_as_master() {
  runuser -u "$(master_user)" -- "$@"
}

_sbox_backup_status_refresh() {
  local tool
  tool="$(sbox_root)/scripts/sbox-docker-status"
  if [[ -x "${tool}" ]]; then
    "${tool}" >/dev/null 2>&1 || true
  fi
}

# Start what was stopped. The list is emptied only after that worked, so the
# trap tries once more when it did not.
_sbox_backup_start_again() {
  ((${#SBOX_BACKUP_RESTART[@]})) || return 0
  sbox_compose start "${SBOX_BACKUP_RESTART[@]}" || return 1
  SBOX_BACKUP_RESTART=()
  _sbox_backup_status_refresh
}

# Remove the scratch folder. A restore keeps an app's old folder in it as
# old-docker-<app> (old-website) while it puts the new one in place: when the
# target is missing, the swap was cut short and the old folder goes back. An
# old folder still there after that is kept and named, never deleted here.
_sbox_backup_work_remove() {
  [[ -n "${SBOX_BACKUP_WORK}" ]] || return 0
  local left
  # shellcheck disable=SC2016 # expanded by the inner sh as the master user
  left=$(_sbox_as_master sh -c '
    work=$1 home=$2
    [ -d "$work" ] || exit 0
    for old in "$work"/old-*; do
      [ -e "$old" ] || continue
      name=${old##*/old-}
      case "$name" in
        docker-*) target="$home/docker/${name#docker-}" ;;
        *) target="$home/$name" ;;
      esac
      if [ ! -e "$target" ] && [ ! -L "$target" ]; then
        mv -T -- "$old" "$target" || true
      fi
      [ ! -e "$old" ] || printf "%s\n" "$old"
    done >"$work/left"
    if [ -s "$work/left" ]; then
      cat "$work/left"
    else
      chmod -R u+rwX -- "$work" 2>/dev/null || true
      rm -rf -- "${work:?}"
    fi
  ' sh "${SBOX_BACKUP_WORK}" "$(sbox_master_home)") || warn "Could not remove ${SBOX_BACKUP_WORK} completely. Delete it by hand."
  SBOX_BACKUP_WORK=""
  if [[ -n "${left}" ]]; then
    warn "Old files are still in ${left//$'\n'/, }. Delete them once you do not need them."
  fi
}

# EXIT trap of both commands. Signals are ignored from here on (a second
# Ctrl-C, a dropped SSH connection), and every step runs even when the one
# before it failed: the apps must come back.
_sbox_backup_cleanup() {
  trap '' INT TERM HUP PIPE
  if [[ -n "${SBOX_BACKUP_NEW}" ]]; then
    rm -f -- "${SBOX_BACKUP_NEW}" || true
  fi
  _sbox_backup_work_remove || true
  _sbox_backup_start_again ||
    warn "Could not start ${SBOX_BACKUP_RESTART[*]} again. Start them from the dashboard, or in ~/docker: docker compose start ${SBOX_BACKUP_RESTART[*]}" || true
}

_sbox_backup_trap() {
  trap _sbox_backup_cleanup EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  trap 'exit 129' HUP
}

# The checks both commands start with. $1 = the command, for the message.
_sbox_backup_preflight() {
  sbox_require_root "$1"
  sbox_assert_supported_os
  sbox_marker_installed docker || die "the docker app is not installed. Install it first: sudo sbox install docker"
  local dir
  dir=$(sbox_docker_dir)
  [[ -d "${dir}" ]] || die "${dir} does not exist. Install the docker app first: sudo sbox install docker"
}

# True for a Docker app of the registry (not the docker app itself).
_sbox_backup_is_docker_app() {
  [[ "$1" != docker ]] || return 1
  sbox_app_known "$1" || return 1
  [[ "$(sbox_app_field "$1" type)" == docker ]]
}

# Which of the apps $2... have a running container -> array $1. One docker
# call; Docker still prints the containers it found when one is missing.
_sbox_backup_running() {
  local -n _run=$1
  shift
  local name state
  local -A is_running=()
  _run=()
  (($#)) || return 0
  while IFS='|' read -r name state; do
    [[ "${state}" != true ]] || is_running["${name#/}"]=1
  done < <(docker inspect --type container -f '{{.Name}}|{{.State.Running}}' "$@" 2>/dev/null || true)
  for name in "$@"; do
    [[ -z "${is_running[${name}]:-}" ]] || _run+=("${name}")
  done
}

# The words of $2... that are not in the list $1 (space-separated).
_sbox_backup_without() {
  local list=" $1 " word out=""
  shift
  for word in "$@"; do
    [[ "${list}" == *" ${word} "* ]] || out+="${out:+ }${word}"
  done
  printf '%s' "${out}"
}

# ---------------------------------------------------------------------------
# sbox backup
# ---------------------------------------------------------------------------

_sbox_backup_manifest() {
  local website_root=$1 host tag
  shift
  host=$(sbox_conf_get SBOX_WEB_HOST || sbox_conf_get SBOX_HOSTNAME || true)
  tag=$(sbox_installed_tag)
  printf '%s\n' "format=1" "created=$(date -u +%Y-%m-%dT%H:%M:%SZ)" "hostname=${host}" \
    "master=$(master_user)" "sbox_version=${tag:-unknown}" "apps=$*" "website_root=${website_root}"
}

# sbox_backup OUTPUT [app...]. OUTPUT empty = ~/backup/backup-sbox.7z.
sbox_backup() {
  local output=$1 app user home dir parent in_home=no website_root=no work stopped
  shift
  local -a apps=() paths=() running=()
  local -A seen=()
  _sbox_backup_preflight "sbox backup"
  user=$(master_user)
  home=$(sbox_master_home)
  dir=$(sbox_docker_dir)

  if (($#)); then
    for app in "$@"; do
      [[ -z "${seen[${app}]:-}" ]] || continue
      seen["${app}"]=1
      sbox_app_known "${app}" || usage_error "unknown app: ${app}"
      _sbox_backup_is_docker_app "${app}" || die "${app} is not a Docker app: sbox backup saves the Docker apps' folders only."
      sbox_marker_installed "${app}" || die "${app} is not installed."
      [[ ! -L "${dir}/${app}" ]] || die "refusing ${dir}/${app}: it is a symlink"
      [[ -d "${dir}/${app}" ]] || die "${app} has no folder ${dir}/${app}: nothing to back up."
      apps+=("${app}")
    done
  else
    while IFS= read -r app; do
      _sbox_backup_is_docker_app "${app}" || continue
      if [[ -L "${dir}/${app}" ]]; then
        warn "${dir}/${app} is a symlink: ${app} is not in this backup."
      elif [[ -d "${dir}/${app}" ]]; then
        apps+=("${app}")
      fi
    done < <(sbox_markers_list)
    ((${#apps[@]})) || die "no installed Docker app has a folder in ${dir}: nothing to back up."
  fi
  for app in "${apps[@]}"; do
    paths+=("docker/${app}")
    if [[ "${app}" == website ]]; then
      if [[ -L "${home}/website" ]]; then
        warn "${home}/website is a symlink: the site files are not in this backup."
      elif [[ -d "${home}/website" ]]; then
        paths+=(website)
        website_root=yes
      fi
    fi
  done

  output=${output:-${home}/backup/backup-sbox.7z}
  [[ ! -L "${output}" ]] || die "refusing ${output}: it is a symlink"
  [[ "${output}" != */ && ! -d "${output}" ]] || die "${output} is a directory. Give a file name, for example ${output%/}/backup-sbox.7z"
  [[ ! -e "${output}" || -f "${output}" ]] || die "${output} is not a regular file."
  parent=$(realpath -m -- "$(dirname -- "${output}")")
  output="${parent%/}/$(basename -- "${output}")"
  case "${parent}/" in
    "$(realpath -- "${home}")"/*) in_home=yes ;;
  esac

  _sbox_backup_running running "${apps[@]}"
  stopped=$(_sbox_backup_without "${running[*]}" "${apps[@]}")
  if sbox_dry_run; then
    log "Would back up: ${apps[*]}."
    [[ "${website_root}" == no ]] || log "Would include the site files in ${home}/website."
    log "Would stop while saving and start again: ${running[*]:-none (no container is running)}."
    [[ -z "${stopped}" ]] || log "Not running, would stay stopped: ${stopped}."
    log "Would write ${output}$([[ ! -e "${output}" ]] || printf ' (replacing the one there)')."
    return 0
  fi

  sbox_update_lock
  command -v 7z >/dev/null 2>&1 || pkg_install 7zip
  # Again, now that nothing else (a dashboard button) can start or stop one.
  _sbox_backup_running running "${apps[@]}"
  stopped=$(_sbox_backup_without "${running[*]}" "${apps[@]}")

  # Whatever can go wrong with the paths does so before an app is stopped.
  _sbox_backup_trap
  # shellcheck disable=SC2016 # expanded by the inner sh as the master user
  work=$(_sbox_as_master sh -c '
    set -eu
    umask 077
    mkdir -p -- "$1/backup"
    chmod 0700 -- "$1/backup"
    mktemp -d "$1/backup/.backup-sbox.XXXXXX"
  ' sh "${home}") || die "could not create a folder in ${home}/backup."
  SBOX_BACKUP_WORK=${work}
  if [[ "${in_home}" == yes ]]; then
    # shellcheck disable=SC2016 # expanded by the inner sh as the master user
    _sbox_as_master sh -c 'umask 077; mkdir -p -- "$1" && test -w "$1"' sh "${parent}" || die "${user} cannot write to ${parent}."
  else
    mkdir -p -- "${parent}" || die "cannot create ${parent}."
    SBOX_BACKUP_NEW=$(mktemp "${parent%/}/.backup-sbox.XXXXXX") || die "cannot write to ${parent}."
  fi
  # shellcheck disable=SC2016 # expanded by the inner sh as the master user
  _sbox_backup_manifest "${website_root}" "${apps[@]}" |
    _sbox_as_master sh -c 'umask 077; cat >"$1"' sh "${work}/sbox-backup.txt"

  if ((${#running[@]})); then
    SBOX_BACKUP_RESTART=("${running[@]}")
    log "Stopping the running containers while their files are saved: ${running[*]}."
    sbox_compose stop "${running[@]}"
  fi
  log "Saving ${paths[*]}..."
  # -snl stores a symbolic link as a link: rTorrent's image makes some that
  # point to paths inside the container and dangle on the host, which 7z would
  # otherwise fail on. The manifest has an absolute path, which 7z stores as
  # its bare name. Jellyfin rebuilds its cache and transcodes.
  # shellcheck disable=SC2016 # expanded by the inner sh as the master user
  _sbox_as_master sh -c '
    set -eu
    umask 077
    cd "$1"
    shift
    exec 7z a -t7z -snl -mx=1 -bd -bso0 -bsp0 "$@"
  ' sh "${home}" "${SBOX_BACKUP_EXCLUDE[@]}" \
    '-x!docker/jellyfin/cache' '-x!docker/jellyfin/transcodes' '-xr!logs' '-xr!*.log' \
    -- "${work}/archive.7z" "${work}/sbox-backup.txt" "${paths[@]}" ||
    die "7z could not save every file (see above). No backup was written; an older ${output} is untouched."

  # The apps need not wait for a slow copy to another disk.
  _sbox_backup_start_again || die "the containers could not be started again."

  # The finished file is renamed into place. On another filesystem the copy
  # lands next to the target first, so the target is never half-written.
  if [[ "${in_home}" == yes ]]; then
    # shellcheck disable=SC2016 # expanded by the inner sh as the master user
    _sbox_as_master sh -c '
      set -eu
      umask 077
      new=$(mktemp "$2/.backup-sbox.XXXXXX")
      trap "rm -f -- \"\$new\"" EXIT
      trap "exit 1" INT TERM HUP
      mv -f -T -- "$1" "$new"
      chmod 0600 -- "$new"
      mv -f -T -- "$new" "$3"
    ' sh "${work}/archive.7z" "${parent}" "${output}" || die "could not write ${output}."
  else
    _sbox_as_master cat -- "${work}/archive.7z" >"${SBOX_BACKUP_NEW}" || die "could not write to ${parent}."
    chmod 0600 "${SBOX_BACKUP_NEW}"
    mv -f -T -- "${SBOX_BACKUP_NEW}" "${output}"
    SBOX_BACKUP_NEW=""
  fi
  _sbox_backup_work_remove

  log "Backup written: ${output} ($(du -h -- "${output}" | cut -f1))."
  log "  apps: ${apps[*]}"
  if [[ "${website_root}" == yes ]]; then
    log "  site files: ${home}/website"
  fi
  log "  containers started again: ${running[*]:-none}"
  [[ -z "${stopped}" ]] || log "  left stopped, as before: ${stopped}"
  log "It holds the apps' settings with their keys and passwords: keep it private."
  log "On another server with these apps installed: sudo sbox restore $(basename -- "${output}")"
}

# ---------------------------------------------------------------------------
# sbox restore
# ---------------------------------------------------------------------------

# Reads `7z l -slt` and prints what the archive holds, one "app <name>",
# "root website" or "manifest" per line; or refuses it (exit 1, reason on
# stderr) when an entry could land outside the folders restore replaces.
# Symbolic links themselves are fine (they are common in app folders), but
# not entries below one: 7z would write through the link.
# shellcheck disable=SC2016 # Python, not shell
_SBOX_BACKUP_INSPECT_PY='
import re, sys

SKIP = re.compile(r"docker/(\.env|docker-compose[^/]*\.ya?ml)")
APP = re.compile(r"[a-z][a-z0-9-]*")

def refuse(path, why):
    sys.exit(f"refusing the archive: {why}: {ascii(path)}")

entries, started = [], False
for raw in sys.stdin.buffer:
    line = raw.decode("utf-8", "surrogateescape").rstrip("\n")
    if not started:
        started = line == "----------"
    elif line.startswith("Path = "):
        entries.append([line[7:], ""])
    elif line.startswith("Attributes = ") and entries:
        entries[-1][1] = line[13:]
if not entries:
    sys.exit("the archive is empty or cannot be read")

seen, links, apps, website, manifest = set(), set(), set(), False, False
for path, attr in entries:
    if any(ord(c) < 32 or ord(c) == 127 for c in path):
        refuse(path, "control character in a path")
    if path.startswith(("/", "\\")) or re.match(r"[A-Za-z]:", path):
        refuse(path, "absolute path")
    if ".." in re.split(r"[/\\]", path):
        refuse(path, "path with ..")
    parts = path.split("/")
    if "" in parts or "." in parts:
        refuse(path, "malformed path")
    if path in seen:
        refuse(path, "path listed twice")
    seen.add(path)
    # "D drwxr-xr-x", "A lrwxrwxrwx": flags, then the Unix mode if there is one.
    flags, _, mode = attr.partition(" ")
    is_link = mode.startswith("l") or "L" in flags
    is_dir = "D" in flags and not is_link
    if is_link:
        links.add(path)
    if path == "sbox-backup.txt" and not is_dir and not is_link:
        manifest = True
    elif SKIP.fullmatch(path) and not is_dir:
        continue
    elif parts[0] == "website" or (parts[0] == "docker" and (len(parts) == 1 or APP.fullmatch(parts[1]))):
        top = 2 if parts[0] == "docker" else 1
        if len(parts) <= top and not is_dir:
            refuse(path, "not a folder")
        if parts[0] == "website":
            website = True
        elif len(parts) > 1:
            apps.add(parts[1])
    else:
        refuse(path, "unexpected path")
for path in seen:
    parts = path.split("/")
    for n in range(1, len(parts)):
        if "/".join(parts[:n]) in links:
            refuse(path, "path below a symbolic link")
for app in sorted(apps):
    print("app", app)
if website:
    print("root website")
if manifest:
    print("manifest")
'

# 7z turns an absolute link target into one below the folder it extracts to
# (/data/x -> <folder>/data/x). Those links are meant for the inside of a
# container: put the stored target back.
_SBOX_BACKUP_LINKS_PY='
import os, sys

root = sys.argv[1]
prefixes = {root.rstrip("/") + "/", os.path.realpath(root) + "/"}
for base, dirs, files in os.walk(root):
    for name in dirs + files:
        path = os.path.join(base, name)
        if not os.path.islink(path):
            continue
        target = os.readlink(path)
        for prefix in prefixes:
            if target.startswith(prefix):
                os.unlink(path)
                os.symlink(target[len(prefix) - 1:], path)
                break
'

# 7z $2 (its command) on the archive, as the master user, or with $1 = yes as
# root, when only root can read it (listing only). -p-: an encrypted archive
# is an error instead of a password prompt.
_sbox_restore_7z() {
  local as_root=$1 command=$2
  shift 2
  if [[ "${as_root}" == yes ]]; then
    7z "${command}" -t7z -p- "$@" </dev/null
  else
    _sbox_as_master 7z "${command}" -t7z -p- "$@" </dev/null
  fi
}

# Entries (dot files too) in directory $1; 0 when it does not exist.
_sbox_restore_count() {
  if [[ -d "$1" ]]; then
    find "$1" -mindepth 1 -maxdepth 1 -printf x | wc -c
  else
    printf '0\n'
  fi
}

# Where the archive comes from, for the reader; a warning when its master
# user has another name. $1 = the manifest.
_sbox_restore_source_info() {
  local key val host="" created="" master="" user format=1
  while IFS='=' read -r key val; do
    case "${key}" in
      format) format=${val} ;;
      hostname) host=${val} ;;
      created) created=${val} ;;
      master) master=${val} ;;
    esac
  done <<<"$1"
  [[ "${format}" == 1 ]] || die "this backup has format ${format}, made by a newer sbox-pack. Update this server first: sudo sbox update"
  log "Backup of ${host:-an unnamed server}, made ${created:-at an unknown time}, master user ${master:-unknown}."
  user=$(master_user)
  if [[ -n "${master}" && "${master}" != "${user}" ]]; then
    warn "This backup is from master user ${master}; here it is ${user}. Some apps store paths such as /home/${master}/...: check the folders in their settings after the restore."
  fi
}

# Put folder $1 (extracted) in the place of $2, as the master user. The old
# one waits in $3 and comes back when the new one cannot be moved in. $4 =
# mode for the new folder ("" = as in the archive); the rest are entries of
# the old folder that stay: this server's own files.
# Signals are ignored for the moment in which the folder is missing.
_sbox_restore_swap() {
  # shellcheck disable=SC2016 # expanded by the inner sh as the master user
  _sbox_as_master sh -c '
    set -eu
    trap "" INT TERM HUP
    src=$1 target=$2 old=$3 mode=$4
    shift 4
    if [ -e "$target" ]; then
      mv -T -- "$target" "$old"
    fi
    if ! mv -T -- "$src" "$target"; then
      if [ -e "$old" ]; then
        rm -rf -- "${target:?}"
        mv -T -- "$old" "$target"
      fi
      exit 1
    fi
    [ -z "$mode" ] || chmod -- "$mode" "$target"
    for keep; do
      if [ -e "$old/$keep" ] && [ ! -L "$old/$keep" ]; then
        rm -rf -- "${target:?}/${keep:?}"
        mv -T -- "$old/$keep" "$target/$keep"
      fi
    done
    if [ -e "$old" ]; then
      chmod -R u+rwX -- "$old" 2>/dev/null || true
      rm -rf -- "${old:?}" || true
    fi
  ' sh "$@"
}

# This server's own settings in a restored app: the files the archive leaves
# out, and qBittorrent's login bypass, which names the Docker gateway. Files
# only; starts and re-creates no container.
_sbox_restore_app_fixup() {
  local conf gw
  case "$1" in
    sftpgo) sbox_sftpgo_oidc_refresh ;;
    qui) sbox_qui_oidc_refresh ;;
    rtorrent) sbox_rtorrent_passwd_refresh ;;
    qbittorrent)
      conf="$(sbox_docker_dir)/qbittorrent/qBittorrent/qBittorrent.conf"
      [[ -f "${conf}" && ! -L "${conf}" ]] || return 0
      gw=$(sbox_docker_gateway) || return 1
      _sbox_applogin qbittorrent-bypass "${conf}" "${gw}/32"
      ;;
  esac
}

_sbox_restore_fixup_label() {
  case "$1" in
    sftpgo) printf 'SFTPGo sign-in for this host (oidc.env, ca-bundle.pem)' ;;
    qui) printf 'qui sign-in for this host (oidc.env, ca-bundle.pem)' ;;
    rtorrent) printf 'rTorrent login files of this master user (passwd/)' ;;
    qbittorrent) printf 'qBittorrent web login bypass for this Docker network' ;;
  esac
}

# The command that does an app's step above again, once it runs.
_sbox_restore_fixup_command() {
  case "$1" in
    rtorrent) printf 'sudo sbox install rtorrent --reinstall' ;;
    *) printf 'sudo sbox logins %s' "$1" ;;
  esac
}

# sbox_restore ARCHIVE YES [app...]. YES = 1: overwrite without asking.
# Returns 1 when everything was restored but a server-specific setting could
# not be refreshed.
sbox_restore() {
  local archive=$1 yes=$2 user home dir as_root=no found line app target n total answer where work rc label
  shift 2
  local website_root=no manifest=no
  local -a in_archive=() candidates=() approved=() would_ask=() not_installed=() declined=()
  local -a targets=() paths=() running=() restored=() fixed=() fix_failed=() keep=() links=()
  local -A seen=() has_docker=()
  _sbox_backup_preflight "sbox restore"
  user=$(master_user)
  home=$(sbox_master_home)
  dir=$(sbox_docker_dir)
  [[ -e "${archive}" ]] || die "${archive} does not exist."
  [[ -f "${archive}" && -r "${archive}" ]] || die "${archive} is not a readable file."
  archive=$(realpath -- "${archive}")

  sbox_dry_run || sbox_update_lock
  if ! command -v 7z >/dev/null 2>&1; then
    ! sbox_dry_run || die "7z is needed to look into the archive. Install it first: sudo apt-get install 7zip"
    pkg_install 7zip
  fi
  _sbox_as_master test -r "${archive}" || as_root=yes

  found=$(_sbox_restore_7z "${as_root}" l -slt -- "${archive}" | python3 -I -c "${_SBOX_BACKUP_INSPECT_PY}") ||
    die "${archive} cannot be restored (see above). Nothing was changed."
  while IFS= read -r line; do
    case "${line}" in
      "app "*)
        in_archive+=("${line#app }")
        has_docker["${line#app }"]=1
        ;;
      "root website") website_root=yes ;;
      manifest) manifest=yes ;;
    esac
  done <<<"${found}"
  if [[ "${website_root}" == yes && -z "${has_docker[website]:-}" ]]; then
    in_archive+=(website)
  fi
  if [[ "${manifest}" == yes ]]; then
    _sbox_restore_source_info "$(_sbox_restore_7z "${as_root}" x -so -bd -bsp0 -- "${archive}" sbox-backup.txt |
      head -c 4096 | LC_ALL=C tr -cd '[:print:]\n' || true)"
  fi
  log "Apps in the archive: ${in_archive[*]:-none}."

  if (($#)); then
    for app in "$@"; do
      [[ -z "${seen[${app}]:-}" ]] || continue
      seen["${app}"]=1
      [[ " ${in_archive[*]} " == *" ${app} "* ]] || die "${app} is not in ${archive}. Nothing was changed."
      candidates+=("${app}")
    done
  else
    candidates=("${in_archive[@]}")
  fi

  # Decide per app. Only apps in the archive are ever looked at.
  for app in "${candidates[@]}"; do
    if ! _sbox_backup_is_docker_app "${app}"; then
      log "Skipping ${app}: not a Docker app of this sbox-pack."
      not_installed+=("${app}")
      continue
    fi
    if ! sbox_marker_installed "${app}"; then
      log "Skipping ${app}: not installed on this server (install it first with: sudo sbox install ${app})."
      not_installed+=("${app}")
      continue
    fi
    targets=()
    [[ -z "${has_docker[${app}]:-}" ]] || targets+=("${dir}/${app}")
    if [[ "${app}" == website && "${website_root}" == yes ]]; then
      targets+=("${home}/website")
    fi
    total=0 where=""
    for target in "${targets[@]}"; do
      [[ ! -L "${target}" ]] || die "refusing ${target}: it is a symlink. Nothing was changed. To restore only other apps, name them after the archive."
      [[ ! -e "${target}" || -d "${target}" ]] || die "${target} is not a directory. Nothing was changed."
      [[ "${archive}" != "$(realpath -m -- "${target}")"/* ]] || die "the archive is inside ${target}, which would be replaced. Move it elsewhere first."
      n=$(_sbox_restore_count "${target}")
      if ((n > 0)); then
        where+="${where:+ and }~${target#"${home}"} (${n} items)"
        total=$((total + n))
      fi
    done
    if ((total == 0)); then
      approved+=("${app}")
    elif [[ "${yes}" == 1 ]]; then
      if sbox_dry_run; then
        log "Would overwrite ${where} (--yes)."
      else
        log "Overwriting ${where} (--yes)."
      fi
      approved+=("${app}")
    elif sbox_dry_run; then
      log "${where}: not empty, would ask before overwriting (or overwrite with --yes)."
      would_ask+=("${app}")
    elif sbox_noninteractive; then
      warn "Skipping ${app}: ${where} is not empty (pass --yes to overwrite)."
      declined+=("${app}")
    else
      answer=""
      printf 'Overwrite %s with backup? [y/N]: ' "${where}" >&2
      read -r answer || true
      [[ -t 0 ]] || printf '\n' >&2
      case "${answer}" in
        y | Y | yes | YES) approved+=("${app}") ;;
        *)
          log "Skipping ${app}: left as it is."
          declined+=("${app}")
          ;;
      esac
    fi
  done

  if sbox_dry_run; then
    _sbox_backup_running running "${approved[@]}" "${would_ask[@]}"
    log "Would restore: ${approved[*]:-none}."
    [[ ${#would_ask[@]} -eq 0 ]] || log "Would ask first: ${would_ask[*]}."
    [[ ${#not_installed[@]} -eq 0 ]] || log "Would skip (not installed): ${not_installed[*]}."
    log "Would stop and start again (of the apps restored): ${running[*]:-none (no container is running)}."
    for app in "${approved[@]}" "${would_ask[@]}"; do
      label=$(_sbox_restore_fixup_label "${app}")
      [[ -z "${label}" ]] || log "Would refresh after restoring ${app}: ${label}."
    done
    return 0
  fi
  if ((${#approved[@]} == 0)); then
    log "Nothing to restore."
    return 0
  fi

  # 7-Zip 25 refuses links that leave the folder unless told -snld20; the
  # check above already rules out writing through a link. 7-Zip 24 (the first
  # Debian 13 images) does not know the switch and drops such links.
  if ! 7z i -snld20 >/dev/null 2>&1; then
    pkg_install 7zip
  fi
  if 7z i -snld20 >/dev/null 2>&1; then
    links=(-snld20)
  fi

  for app in "${approved[@]}"; do
    [[ -z "${has_docker[${app}]:-}" ]] || paths+=("docker/${app}")
    if [[ "${app}" == website && "${website_root}" == yes ]]; then
      paths+=(website)
    fi
  done
  _sbox_backup_trap
  work=$(_sbox_as_master mktemp -d "${dir}/.sbox-restore.XXXXXX") || die "${user} could not create a folder in ${dir}."
  SBOX_BACKUP_WORK=${work}
  _sbox_as_master mkdir -m 0700 -- "${work}/extract"
  if [[ "${as_root}" == yes ]]; then
    # Root opens the archive, the master user writes the copy.
    # shellcheck disable=SC2016 # expanded by the inner sh as the master user
    _sbox_as_master sh -c 'umask 077; cat >"$1"' sh "${work}/archive.7z" <"${archive}" || die "could not copy ${archive} to ${dir}."
    archive="${work}/archive.7z"
  fi

  _sbox_backup_running running "${approved[@]}"
  if ((${#running[@]})); then
    SBOX_BACKUP_RESTART=("${running[@]}")
    log "Stopping the running containers of these apps: ${running[*]}."
    sbox_compose stop "${running[@]}"
  fi
  log "Extracting ${paths[*]}..."
  _sbox_restore_7z no x -snl "${links[@]}" -y -bd -bso0 -bsp0 "-o${work}/extract" "${SBOX_BACKUP_EXCLUDE[@]}" \
    -- "${archive}" "${paths[@]}" ||
    die "7z could not extract the archive (see above). No app was changed."
  _sbox_as_master python3 -I -c "${_SBOX_BACKUP_LINKS_PY}" "${work}/extract" || die "could not restore the symbolic links. No app was changed."
  for target in "${paths[@]}"; do
    [[ -d "${work}/extract/${target}" && ! -L "${work}/extract/${target}" ]] ||
      die "${target} in the archive is not a folder. No app was changed."
  done

  for app in "${approved[@]}"; do
    keep=()
    case "${app}" in
      sftpgo | qui) keep=(oidc.env ca-bundle.pem) ;;
      rtorrent) keep=(passwd downloads) ;;
    esac
    if [[ -n "${has_docker[${app}]:-}" ]]; then
      _sbox_restore_swap "${work}/extract/docker/${app}" "${dir}/${app}" "${work}/old-docker-${app}" 0750 "${keep[@]}" ||
        die "could not replace ${dir}/${app}. Restored before that: ${restored[*]:-none}."
    fi
    if [[ "${app}" == website && "${website_root}" == yes ]]; then
      _sbox_restore_swap "${work}/extract/website" "${home}/website" "${work}/old-website" "" ||
        die "could not replace ${home}/website. Restored before that: ${restored[*]:-none}."
    fi
    restored+=("${app}")
    log "Restored ${app}."
    label=$(_sbox_restore_fixup_label "${app}")
    [[ -n "${label}" ]] || continue
    # In a subshell, so that a die in there does not keep the other apps from
    # being restored; not as an `if` condition, which would switch set -e off.
    set +e
    (
      set -e
      _sbox_restore_app_fixup "${app}"
    ) >&2
    rc=$?
    set -e
    if ((rc == 0)); then
      fixed+=("${label}")
    else
      warn "Not refreshed: ${label}. Once ${app} is running: $(_sbox_restore_fixup_command "${app}")"
      fix_failed+=("${app}")
    fi
  done

  _sbox_backup_start_again || die "the containers could not be started again."
  _sbox_backup_work_remove

  log "Restore done."
  log "  restored: ${restored[*]}"
  [[ ${#declined[@]} -eq 0 ]] || log "  left as they were: ${declined[*]}"
  [[ ${#not_installed[@]} -eq 0 ]] || log "  skipped, not installed here: ${not_installed[*]}"
  for label in "${fixed[@]}"; do
    log "  refreshed for this server: ${label}"
  done
  log "  containers started again: ${running[*]:-none}"
  answer=$(_sbox_backup_without "${running[*]}" "${restored[@]}")
  if [[ -n "${answer}" ]]; then
    log "  left stopped, as before: ${answer} (start them from the dashboard, or in ~/docker: docker compose start ${answer})"
  fi
  if ((${#fix_failed[@]})); then
    for app in "${fix_failed[@]}"; do
      log "  still to do, once ${app} is running: $(_sbox_restore_fixup_command "${app}")"
    done
    return 1
  fi
}
