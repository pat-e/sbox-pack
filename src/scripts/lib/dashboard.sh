# shellcheck shell=bash
# lib/dashboard.sh — Dashboard (sbox-dash config and its sudoers whitelist), the
# ~/step_by_step_guide.txt writer and the ~/rollback_steps.txt writer.
#
# Loaded by scripts/lib/common.sh (at its end), never sourced on its own: it
# defines functions and defaults only and uses the core helpers (log, die,
# sbox_run, sbox_install_file, ...) from common.sh.

# ---------------------------------------------------------------------------
# ~/step_by_step_guide.txt: exact connection instructions for the installed
# apps (container names, ports, URL bases, commands to print API keys). Rewritten whole by every
# sbox_finish (install, sbox install/remove, sbox update), so it always fits
# the installed apps; ~/install_log.txt keeps the per-run notes. Like the
# notes, it never contains a secret, only the command that prints one.
# Values: docker/compose.d/<app>.yml (ports, *__URLBASE), docker/seed/
# (SABnzbd url_base, rTorrent's directory), nginx/apps/.
# ---------------------------------------------------------------------------
SBOX_GUIDE_NAME="step_by_step_guide.txt"

# The guide for the installed apps on stdout. $1 master user, $2 its home,
# $3 the web host.
sbox_guide_render() {
  local user=$1 home=$2 host=$3 n=0 a
  local -A has=()
  for a in prowlarr flaresolverr sonarr qbittorrent rtorrent sabnzbd nzbget qui; do
    if sbox_marker_installed "${a}"; then has[${a}]=1; fi
  done
  local clients=${has[qbittorrent]:-}${has[rtorrent]:-}${has[sabnzbd]:-}${has[nzbget]:-}
  _step() {
    local h
    n=$((n + 1))
    h="Step ${n}. $*"
    printf '\n%s\n%s\n' "${h}" "${h//?/-}"
  }
  # The download clients as Sonarr and Prowlarr ask for them. $1 the
  # category field's label, $2 the torrent category, $3 SABnzbd's
  # and NZBGet's.
  _clients() {
    local label
    label=$(printf '%-18s' "$1:")
    if [[ -n "${has[qbittorrent]:-}" ]]; then
      cat <<EOF

qBittorrent
  Host:             qbittorrent
  Port:             10767
  Use SSL:          off
  Username:         ${user}
  Password:         your password
  ${label}${2}
EOF
    fi
    if [[ -n "${has[rtorrent]:-}" ]]; then
      cat <<EOF

rTorrent
  Host:             rtorrent
  Port:             8000
  Use SSL:          off
  Url Path:         RPC2
  Username:         ${user}
  Password:         your password
  ${label}${2}
EOF
    fi
    if [[ -n "${has[sabnzbd]:-}" ]]; then
      cat <<EOF

SABnzbd (first finish SABnzbd's own wizard: your Usenet server)
  Host:             sabnzbd
  Port:             8080
  Use SSL:          off
  API Key:          SABnzbd's key. Print it with
                      sed -n 's/^api_key = //p' ~/docker/sabnzbd/sabnzbd.ini
                    (or in SABnzbd: Config > General > Security > API Key)
  Username:         (empty: SABnzbd has no login of its own, the web login
  Password:          protects it)
  ${label}${3} (sbox-pack created this category in SABnzbd;
                    if it is missing there: SABnzbd > Config > Categories,
                    type ${3} in the empty first field, Add)
EOF
    fi
    if [[ -n "${has[nzbget]:-}" ]]; then
      cat <<EOF

NZBGet (first add your Usenet server in NZBGet: Settings > News-Servers)
  Host:             nzbget
  Port:             6789
  Use SSL:          off
  Username:         (empty: delete what is filled in there; NZBGet has no
  Password:          login of its own, the web login protects it)
  ${label}${3} (sbox-pack created this category in NZBGet;
                    if it is missing there: sudo sbox logins nzbget)
EOF
    fi
  }
  cat <<EOF
sbox-pack: connecting your apps, step by step
=============================================
For the apps installed on ${host} (sbox-pack $(sbox_installed_tag)).
sbox-pack writes this file anew after every sbox install, sbox remove and
sbox update, so it always matches the installed apps. Keep your own notes in
another file. Per-run notes (addresses, first logins): ~/install_log.txt

Good to know
- Inside Docker the apps reach each other by container name (sonarr,
  prowlarr, qbittorrent, ...), not through https://${host}/.
  Type the addresses below exactly as written.
- Every app sees your files under the same path as you do (${home}/...),
  so Sonarr needs no "Remote Path Mappings".
- "Your login" means the user ${user} and its password (the web login).
- API keys are secrets, so this file only gives the command that prints
  one. Run it in an SSH session as ${user}.
- Categories (labels in ruTorrent): Sonarr's downloads get tv-sonarr
  (torrents) or sonarr (SABnzbd / NZBGet), Prowlarr's get prowlarr. That
  keeps them apart from what you download by hand.
EOF
  if sbox_marker_installed nginx; then
    local auth_policy
    auth_policy=$(sbox_authelia_policy)
    if [[ "${auth_policy}" == two_factor ]]; then
      _step "Web login & 2FA (Authelia) (already enabled)"
      cat <<EOF
Web apps on https://${host}/ are protected by Authelia (username + password
+ TOTP 2FA). Portal: https://${host}/authelia/
  Status:             sudo sbox authelia status
  Rotate/replace TOTP: sudo sbox authelia totp
  Turn TOTP off (1FA): sudo sbox authelia totp-off
EOF
    else
      _step "Web login & 2FA (Authelia): enable TOTP"
      cat <<EOF
Web apps on https://${host}/ are protected by Authelia (currently username +
password only). To add TOTP 2FA (e.g. Bitwarden / Authenticator app), run:
  sudo sbox authelia totp
You can choose Terminal (QR code + key in SSH) or Browser enrollment, and
turn TOTP off again at any time with: sudo sbox authelia totp-off
EOF
    fi
  fi
  # The apps that sign in through Authelia (OpenID Connect): name, button.
  local oidc_app="" oidc_button=""
  if sbox_marker_installed sftpgo; then
    oidc_app=SFTPGo oidc_button='"Sign in with OpenID"'
  fi
  if sbox_marker_installed qui; then
    oidc_app="${oidc_app:+${oidc_app} and }qui"
    oidc_button="${oidc_button:+${oidc_button} and }\"OpenID Connect\""
  fi
  if [[ -n "${oidc_app}" ]] && ! sbox_letsencrypt_installed "${host}"; then
    _step "${oidc_app}: switch the sign-in to a real certificate"
    cat <<EOF
Signing in to ${oidc_app} goes through Authelia (${oidc_button}).
That works now with this server's temporary self-signed certificate, but it
is meant for a real one. Once ${host} (or another public host name)
points to this server, run:
  sudo sbox install letsencrypt
It gets the certificate and switches ${oidc_app}, Authelia and nginx to
the new host name by itself; this step then disappears from the guide.
EOF
  fi
  if [[ -n "${has[prowlarr]:-}" ]]; then
    _step "Prowlarr: add your indexers"
    cat <<EOF
Open https://${host}/prowlarr/ > Indexers > Add Indexer.
Search for the indexer, fill in what it asks for (your account details at
that site), then Test and Save.
EOF
  fi
  if [[ -n "${has[prowlarr]:-}" && -n "${has[flaresolverr]:-}" ]]; then
    _step "Prowlarr: FlareSolverr (only for indexers behind Cloudflare)"
    cat <<EOF
In Prowlarr: Settings > Indexers > "+" under Indexer Proxies > FlareSolverr
  Name:             FlareSolverr
  Tags:             flaresolverr
  Host:             http://flaresolverr:8191/
  Request Timeout:  60 (the default)
Test, Save. Prowlarr uses FlareSolverr only for indexers with the same tag:
Indexers > click the indexer > Tags: flaresolverr > Save. Leave the tag off
indexers that work without it (FlareSolverr makes searches slower).
EOF
  fi
  if [[ -n "${has[prowlarr]:-}" && -n "${has[sonarr]:-}" ]]; then
    _step "Prowlarr: hand the indexers to Sonarr"
    cat <<EOF
In Prowlarr: Settings > Apps > "+" under Applications > Sonarr
  Name:             Sonarr
  Sync Level:       Full Sync
  Tags:             (empty: every indexer goes to Sonarr)
  Prowlarr Server:  http://prowlarr:9696/prowlarr
  Sonarr Server:    http://sonarr:8989/sonarr
  API Key:          Sonarr's key. Print it with
                      sed -n 's:.*<ApiKey>\\(.*\\)</ApiKey>.*:\\1:p' ~/docker/sonarr/config.xml
                    (or in Sonarr: Settings > General > Security > API Key)
Test, Save, then "Sync App Indexers" at the top of the page. Sonarr's
Settings > Indexers then lists them as "<name> (Prowlarr)". Change indexers
in Prowlarr only: with Full Sync it overwrites changes made in Sonarr.
EOF
  fi
  if [[ -n "${has[sonarr]:-}" && -n "${clients}" ]]; then
    _step "Sonarr: download clients"
    printf '%s\n' 'In Sonarr: Settings > Download Clients > "+" > pick the client, fill in,' \
      'Test, Save. Fields not listed here keep their defaults.'
    _clients Category tv-sonarr sonarr
  fi
  if [[ -n "${has[prowlarr]:-}" && -n "${clients}" ]]; then
    _step "Prowlarr: download clients (optional)"
    printf '%s\n' 'Only needed to grab a release straight from Prowlarr'"'"'s own search' \
      '(Sonarr uses its own download clients). In Prowlarr: Settings > Download' \
      'Clients > "+" > pick the client, fill in, Test, Save.'
    _clients "Default Category" prowlarr prowlarr
  fi
  if [[ -n "${has[sonarr]:-}" ]]; then
    _step "Sonarr: root folder (already done)"
    cat <<EOF
sbox-pack added ${home}/tv as Sonarr's root folder (Settings > Media
Management > Root Folders). Add a series and pick it; Sonarr moves finished
episodes there.
EOF
    _step "Sonarr: skip releases with program files (optional)"
    cat <<'EOF'
In Sonarr: Settings > Profiles > "+" under Release Profiles
  Name:             Bad extensions
  Must Not Contain: /\.(exe|iso|img|scr|lnk|com|bat|cmd|zipx)$/i
                    (press Enter after it, so it becomes a tag)
Save. Sonarr then rejects releases whose name ends in one of these
extensions: a TV episode never does, malware often pretends to.
EOF
  fi
  if [[ -n "${has[rtorrent]:-}" ]]; then
    _step "ruTorrent: browser add-on (Torrent to Web)"
    cat <<EOF
An add-only second door (https://${host}/rtorrent-add) is enabled for
browser add-ons that cannot complete Authelia 2FA. It uses a dedicated
random app token (never your master password) and can only add torrents:
  Credentials:  ~/${SBOX_RT_DOOR_FILE} (mode 0600, readable only by ${user})
  Status:       sudo sbox rtorrent add-door status
  New token:    sudo sbox rtorrent add-door rotate
  Disable:      sudo sbox rtorrent add-door off
EOF
  fi
  if [[ -n "${has[qui]:-}" && -n "${has[qbittorrent]:-}" ]]; then
    _step "qui: connect qBittorrent"
    cat <<EOF
qui logs in to qBittorrent with qBittorrent's API key (a new password then
does not affect it). Make the key once: https://${host}/qbittorrent/ >
Tools > Options > WebUI > API Key > the Generate icon. Print it with
  sed -n 's/^APIKey=//p' ~/docker/qbittorrent/qBittorrent/qBittorrent.conf
(Generating it again replaces the key: then put the new one into qui.)
Open https://${host}/qui/ > OpenID Connect (your web login) > add an instance
  Name:             qBittorrent
  URL:              http://qbittorrent:10767
  Authentication:   API key
  API key:          the key (starts with qbt_)
EOF
  fi
  if ((n == 0)); then
    printf '\n%s\n' "Nothing to connect: none of the installed apps needs another one."
  fi
  unset -f _step _clients
}

# Writes the guide to the master's home, as the master user (like the notes:
# a planted link cannot make root write elsewhere), 0600, in one move.
sbox_guide_write() {
  local user home f new=0
  if [[ "$(id -u)" -ne 0 ]] || sbox_dry_run; then
    return 0
  fi
  user=$(sbox_conf_get SBOX_MASTER 2>/dev/null) || return 0
  sbox_username_valid "${user}" || return 0
  home=$(getent passwd "${user}" | cut -d: -f6)
  [[ -n "${home}" && -d "${home}" ]] || return 0
  f="${home}/${SBOX_GUIDE_NAME}"
  [[ -e "${f}" ]] || new=1
  # $1 is expanded by that inner sh, not here.
  # shellcheck disable=SC2016
  if sbox_guide_render "${user}" "${home}" "$(sbox_web_host)" |
    runuser -u "${user}" -- sh -c 'umask 077; cat >"$1.tmp" && mv -f "$1.tmp" "$1"' sh "${f}" 2>/dev/null; then
    if ((new)); then
      sbox_note "How to connect the apps to each other, with the exact values: ~/${SBOX_GUIDE_NAME} (kept up to date by sbox-pack)."
    fi
  else
    warn "could not write ~/${SBOX_GUIDE_NAME}"
  fi
}

# ---------------------------------------------------------------------------
# ~/rollback_steps.txt: rewritten on every sbox-pack version upgrade to hold
# the exact commands needed to return to the single previous version
# (/opt/sbox-pack.prev), including any manual steps to undo migrations that
# ran during that update.
# ---------------------------------------------------------------------------

SBOX_ROLLBACK_NAME="rollback_steps.txt"

# Called by a migration script during `sbox update` to record server-tailored
# rollback instructions (reads body from stdin, $1 is a short section title).
sbox_rollback_add() {
  local title=$1
  if [[ -z "${SBOX_ROLLBACK_EXTRA:-}" ]]; then
    # Drain stdin so a piped caller under `set -o pipefail` never gets SIGPIPE.
    cat >/dev/null
    return 0
  fi
  {
    printf '\n%s\n%s\n' "${title}" "${title//?/-}"
    cat
  } >>"${SBOX_ROLLBACK_EXTRA}"
}

# Render ~/rollback_steps.txt to stdout.
# $1 from_tag, $2 to_tag, $3 master user, $4 web host,
# $5 optional file listing migrations that ran, $6 optional file of extra steps.
sbox_rollback_render() {
  local from_tag=$1 to_tag=$2 user=$3 host=$4 mig_file=${5:-} extra_file=${6:-}
  local h m
  h="sbox-pack: rollback steps (${to_tag} -> ${from_tag})"
  printf '%s\n%s\n' "${h}" "${h//?/=}"
  cat <<EOF
Host:    ${host}
Updated: $(date '+%Y-%m-%d %H:%M %Z')
Current: ${to_tag}
Target:  ${from_tag} (kept in /opt/sbox-pack.prev)

This file is rewritten after every sbox-pack version upgrade and covers
rolling back ONLY the most recent update (${to_tag} -> ${from_tag}).
Same-version package/container updates leave this file untouched.

Step 1. Switch /opt/sbox-pack back to ${from_tag}
--------------------------------------------------
  sudo sbox rollback

This swaps /opt/sbox-pack with /opt/sbox-pack.prev (${from_tag}) and updates
the /usr/local/sbin/sbox symlinks.
EOF
  if [[ -n "${mig_file}" && -s "${mig_file}" ]]; then
    printf '\nStep 2. Migrations that ran during this update\n'
    printf '%s\n' '----------------------------------------------'
    printf 'The following migration(s) ran when updating to %s:\n' "${to_tag}"
    while IFS= read -r m; do
      [[ -n "${m}" ]] && printf '  - %s\n' "${m}"
    done <"${mig_file}"
    if [[ -n "${extra_file}" && -s "${extra_file}" ]]; then
      printf '\nsudo sbox rollback does not automatically undo config migrations.\n'
      printf 'Run the steps below AFTER Step 1 to restore %s behavior:\n' "${from_tag}"
      cat "${extra_file}"
    else
      printf '\nNo manual migration undo steps are required for this update.\n'
      printf 'If you want these migrations to run again on a future re-upgrade, remove\n'
      printf 'their markers under /var/lib/sbox-pack/migrations/.\n'
    fi
  else
    printf '\nStep 2. Migrations\n'
    printf '%s\n' '------------------'
    printf 'No config migrations ran during this update; Step 1 is sufficient for\n'
    printf 'sbox-pack itself.\n'
  fi
  cat <<EOF

Step 3. Packages & Docker containers (optional)
-----------------------------------------------
sudo sbox rollback does not downgrade Debian packages or Docker images.
- If a Docker app misbehaves after an image update, its pre-update config
  backup is in ~/backup/docker/<app>-before-update.7z (owned by ${user}),
  and you can pin an older image tag in ~/docker/docker-compose.override.yml.
EOF
}

# Write ~/rollback_steps.txt as the master user (0600, atomic), matching
# sbox_guide_write so a symlink in the home directory cannot redirect root.
sbox_rollback_write() {
  local from_tag=$1 to_tag=$2 mig_file=${3:-} extra_file=${4:-} user home f
  if [[ "$(id -u)" -ne 0 ]] || sbox_dry_run; then
    return 0
  fi
  user=$(sbox_conf_get SBOX_MASTER 2>/dev/null) || return 0
  sbox_username_valid "${user}" || return 0
  home=$(getent passwd "${user}" | cut -d: -f6)
  [[ -n "${home}" && -d "${home}" ]] || return 0
  f="${home}/${SBOX_ROLLBACK_NAME}"
  # shellcheck disable=SC2016
  if sbox_rollback_render "${from_tag}" "${to_tag}" "${user}" "$(sbox_web_host)" "${mig_file}" "${extra_file}" |
    runuser -u "${user}" -- sh -c 'umask 077; cat >"$1.tmp" && mv -f "$1.tmp" "$1"' sh "${f}" 2>/dev/null; then
    sbox_note "Rollback steps to return to ${from_tag}: ~/${SBOX_ROLLBACK_NAME}"
  else
    warn "could not write ~/${SBOX_ROLLBACK_NAME}"
  fi
}

# ---------------------------------------------------------------------------
# ~/recommendations.txt: settings sbox-pack leaves to the user, because the
# files belong to them (an app's config) or because applying them interrupts
# the server (emptying swap). sbox_finish checks the live server on every run
# and rewrites the file, or removes it once nothing is left.
# ---------------------------------------------------------------------------

SBOX_RECOMMENDATIONS_NAME="recommendations.txt"
# Its first line; only a file starting with it is ever removed.
SBOX_RECOMMENDATIONS_TITLE="sbox-pack: recommended manual adjustments"
SBOX_PROC_MEMINFO="${SBOX_PROC_MEMINFO:-/proc/meminfo}"

# Every value an .rtorrent.rc assigns to a key, in file order (the last one is
# in effect). Comments, spaces around "=" and quotes are dropped.
_sbox_rtorrent_rc_values() {
  awk -v key="$2" '
    /^[[:space:]]*#/ { next }
    {
      sub(/#.*/, "")
      eq = index($0, "=")
      if (!eq) next
      k = substr($0, 1, eq - 1)
      v = substr($0, eq + 1)
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", k)
      gsub(/^[[:space:]"]+|[[:space:]";]+$/, "", v)
      if (k == key) print v
    }
  ' "$1"
}

# The recommendation for $1 (an .rtorrent.rc), without its number; nothing
# when the file needs no change.
_sbox_recommend_rtorrent() {
  local rc=$1 value mib word obsolete_crypto=0
  local -a points=()

  value=$(_sbox_rtorrent_rc_values "${rc}" system.file.allocate.set | tail -n 1)
  case "${value,,}" in
    1 | yes | true) ;;
    *)
      points+=("Set: system.file.allocate.set = 1
     A torrent's full size is reserved when it starts (fallocate, instant):
     less fragmentation on hard disks, and no stalls while space is allocated
     piece by piece.")
      ;;
  esac

  # Only a number with an M or G unit is judged (and shown); anything else
  # stays as the user wrote it.
  value=$(_sbox_rtorrent_rc_values "${rc}" pieces.memory.max.set | tail -n 1)
  if [[ "${value,,}" =~ ^([0-9]{1,9})[[:space:]]*([mg])(b|ib)?$ ]]; then
    mib=$((10#${BASH_REMATCH[1]}))
    if [[ "${BASH_REMATCH[2]}" == g ]]; then
      mib=$((mib * 1024))
    fi
    if ((mib > 1024)); then
      points+=("Set: pieces.memory.max.set = 1024M   (now: ${value})
     The most rTorrent maps into memory for pieces (mmap). A lower ceiling
     leaves more room for the other containers.")
    fi
  fi

  if [[ -n "$(_sbox_rtorrent_rc_values "${rc}" trackers.use_udp.set)" ]]; then
    points+=("Comment out (put # in front): trackers.use_udp.set
     rTorrent 0.16 removed it and always uses UDP trackers.")
  fi

  while IFS= read -r word; do
    case "${word,,}" in
      allow_incoming | try_outgoing | enable_retry | require_rc4 | prefer_plaintext) obsolete_crypto=1 ;;
    esac
  done < <(_sbox_rtorrent_rc_values "${rc}" protocol.encryption.set | tr ',' '\n' | tr -d '[:blank:]\r')
  if ((obsolete_crypto)); then
    points+=("Set: protocol.encryption.set = handshake_prefer,stream_allow
     The old keywords (allow_incoming, try_outgoing, ...) are deprecated in
     rTorrent 0.16.")
  fi

  ((${#points[@]})) || return 0
  printf 'rTorrent: ~/docker/rtorrent/data/rtorrent/.rtorrent.rc\n'
  printf '   - %s\n' "${points[@]}"
  printf '   Then: cd ~/docker && docker compose restart rtorrent\n'
}

# The recommendation for $2 (a qBittorrent.conf of master user $1, whose home
# is $3), without its number; nothing when the file needs no change. The same
# hardware profile as a new install's settings (applogin.py, read only). As
# root it runs as the master, so a link in their home cannot make root read
# another file.
_sbox_recommend_qbittorrent() {
  local user=$1 conf=$2 home=$3
  local -a run=(python3 -I "$(sbox_root)/scripts/lib/applogin.py" qbittorrent-recommend "${conf}"
    --mem-mib "$(sbox_mem_total_mib)"
    --storage "$(sbox_path_storage_type "${home}/torrents/qbittorrent")"
    --link-mbps "$(sbox_link_speed_mbps)")
  if [[ "$(id -u)" -eq 0 ]]; then
    runuser -u "${user}" -- "${run[@]}"
  else
    "${run[@]}"
  fi
}

# Swap that is still in use although the VM tuning is installed: a lower
# swappiness does not bring pages back by itself. Up to 256 MiB is not named.
_sbox_recommend_swap() {
  local total free avail used
  [[ -f "${SBOX_VM_CONF}" && -r "${SBOX_PROC_MEMINFO}" ]] || return 0
  total=$(awk '$1 == "SwapTotal:" { print $2 }' "${SBOX_PROC_MEMINFO}")
  free=$(awk '$1 == "SwapFree:" { print $2 }' "${SBOX_PROC_MEMINFO}")
  avail=$(awk '$1 == "MemAvailable:" { print $2 }' "${SBOX_PROC_MEMINFO}")
  [[ "${total}" =~ ^[0-9]+$ && "${free}" =~ ^[0-9]+$ && "${avail}" =~ ^[0-9]+$ ]] || return 0
  used=$((total - free))
  ((used > 262144)) || return 0
  printf 'Swap: %s MiB is still in use, although vm.swappiness = 0 is configured\n' "$((used / 1024))"
  printf '   (%s). What was swapped out earlier stays there until it is needed.\n' "${SBOX_VM_CONF}"
  if ((avail > used + 262144)); then
    printf '   There is enough free RAM to take it back now, once:\n'
    printf '   sudo swapoff -a && sudo swapon -a     (or reboot)\n'
  else
    printf '   Reboot when convenient: there is not enough free RAM to empty the swap\n'
    printf '   while the server runs.\n'
  fi
}

# $1 master user, $2 their home, $3 web host. Prints the whole file, or
# nothing when there is nothing to recommend. Only reads.
sbox_recommendations_render() {
  local user=$1 home=$2 host=$3 rc conf item h n=0
  local -a items=()
  rc="${home}/docker/rtorrent/data/rtorrent/.rtorrent.rc"
  if sbox_marker_installed rtorrent && [[ -f "${rc}" && -r "${rc}" ]]; then
    item=$(_sbox_recommend_rtorrent "${rc}")
    [[ -z "${item}" ]] || items+=("${item}")
  fi
  conf="${home}/docker/qbittorrent/qBittorrent/qBittorrent.conf"
  if sbox_marker_installed qbittorrent && [[ -f "${conf}" && -r "${conf}" ]]; then
    # A failed check must not look like "nothing to do": the caller keeps the
    # old file then.
    item=$(_sbox_recommend_qbittorrent "${user}" "${conf}" "${home}") || return 1
    [[ -z "${item}" ]] || items+=("${item}")
  fi
  item=$(_sbox_recommend_swap)
  [[ -z "${item}" ]] || items+=("${item}")
  ((${#items[@]})) || return 0

  h=${SBOX_RECOMMENDATIONS_TITLE}
  printf '%s\n%s\n' "${h}" "${h//?/=}"
  cat <<EOF
Host:    ${host}
Updated: $(date '+%Y-%m-%d %H:%M %Z')

sbox-pack never edits your app configs in place, so these are left to you.
Apply them later if you like, or delete this file. The next sudo sbox update
checks again: it rewrites this file while something remains, and removes it
once everything is in place.
EOF
  for item in "${items[@]}"; do
    n=$((n + 1))
    printf '\n%s. %s\n' "${n}" "${item}"
  done
}

# Writes or removes ~/recommendations.txt, as the master user (like the guide:
# a planted link cannot make root touch anything else), 0600, in one move.
sbox_recommendations_write() {
  local user home f out first=""
  if [[ "$(id -u)" -ne 0 ]] || sbox_dry_run; then
    return 0
  fi
  user=$(sbox_conf_get SBOX_MASTER 2>/dev/null) || return 0
  sbox_username_valid "${user}" || return 0
  home=$(getent passwd "${user}" | cut -d: -f6)
  [[ -n "${home}" && -d "${home}" ]] || return 0
  f="${home}/${SBOX_RECOMMENDATIONS_NAME}"
  if ! out=$(sbox_recommendations_render "${user}" "${home}" "$(sbox_web_host)"); then
    warn "could not check for recommendations; ~/${SBOX_RECOMMENDATIONS_NAME} is left as it is"
    return 0
  fi
  if [[ -n "${out}" ]]; then
    # $1 is expanded by that inner sh, not here.
    # shellcheck disable=SC2016
    if printf '%s\n' "${out}" |
      runuser -u "${user}" -- sh -c 'umask 077; cat >"$1.tmp" && mv -f "$1.tmp" "$1"' sh "${f}" 2>/dev/null; then
      sbox_note "Optional manual adjustments for this server: ~/${SBOX_RECOMMENDATIONS_NAME}"
    else
      warn "could not write ~/${SBOX_RECOMMENDATIONS_NAME}"
    fi
  elif [[ -e "${f}" || -L "${f}" ]]; then
    # The name is a common one: a file sbox-pack did not write stays.
    first=$(runuser -u "${user}" -- head -n 1 -- "${f}" 2>/dev/null) || first=""
    if [[ "${first}" == "${SBOX_RECOMMENDATIONS_TITLE}" ]]; then
      runuser -u "${user}" -- rm -f -- "${f}" 2>/dev/null || true
    fi
  fi
}

# ---------------------------------------------------------------------------
# Dashboard (dashboard app). /etc/sbox-dash/config.toml and
# /etc/sudoers.d/sbox-dash are generated from the installed apps, so the
# service buttons (and the sudo rule behind them) cover exactly the units
# that exist. sbox_finish re-renders both after every install/remove run.
# ---------------------------------------------------------------------------

SBOX_DASH_CONFIG="${SBOX_DASH_CONFIG:-/etc/sbox-dash/config.toml}"
SBOX_DASH_SUDOERS="${SBOX_DASH_SUDOERS:-/etc/sudoers.d/sbox-dash}"

# "unit|label|action action ..." for every whitelisted unit of an installed app.
sbox_dash_units() {
  local full="start stop restart enable disable"
  if sbox_marker_installed nginx; then
    printf '%s\n' "nginx.service|nginx|reload restart"
    printf '%s\n' "authelia.service|Authelia|restart"
  fi
  if sbox_marker_installed vsftpd; then
    printf '%s\n' "vsftpd.service|vsftpd (FTP)|${full}"
  fi
  if sbox_marker_installed fail2ban; then
    printf '%s\n' "fail2ban.service|fail2ban|${full}"
  fi
  if sbox_marker_installed wireguard; then
    printf '%s\n' "wg-quick@wg1000.service|WireGuard|${full}"
  fi
  printf '%s\n' "vnstat.service|vnStat|${full}"
}

# The dashboard's "Apps" links (like Swizzin's panel menu): one per installed
# app with a web UI, sorted by label. path|label|container; the path is the
# app's nginx location, the container name (empty for native apps) lets the
# dashboard show a running/stopped dot from docker-status.json.
sbox_dash_links() {
  local app path label container
  while IFS='|' read -r app path label container; do
    if sbox_marker_installed "${app}"; then
      printf '%s|%s|%s\n' "${path}" "${label}" "${container}"
    fi
  done <<'EOF' | sort -f -t'|' -k2,2
sftpgo|/sftpgo/|SFTPGo|sftpgo
filezilla|/ftp/|FileZilla|filezilla
jdownloader|/jdown/|JDownloader|jdownloader
jellyfin|/jellyfin/|Jellyfin|jellyfin
nzbget|/nzbget/|NZBGet|nzbget
openspeedtest|/speedtest/|OpenSpeedTest|
prowlarr|/prowlarr/|Prowlarr|prowlarr
qbittorrent|/qbittorrent/|qBittorrent|qbittorrent
qui|/qui/|qui|qui
rtorrent|/rutorrent/|ruTorrent|rtorrent
sabnzbd|/sabnzbd/|SABnzbd|sabnzbd
sonarr|/sonarr/|Sonarr|sonarr
syncthing|/syncthing/|Syncthing|syncthing
webircchat|/irc/|webircchat|webircchat
website|/|Website|website
EOF
}

# The dashboard's container buttons (Containers page): every installed
# Docker app (service and container are named after the app), start, stop
# and restart. The dashboard runs them through sudo as
# "systemctl start sbox-container@<action>-<app>.service"; that root oneshot
# (scripts/sbox-container) checks the app again.
SBOX_CONTAINER_ACTIONS="start stop restart"
sbox_dash_containers() {
  local app
  if ! sbox_marker_installed dashboard && [[ "${SBOX_DASH_INSTALLING:-0}" != 1 ]]; then
    return 0
  fi
  sbox_apps_load
  while IFS= read -r app; do
    sbox_app_known "${app}" || die "unknown app: ${app}"
    [[ "${app}" != docker && "${SBOX_APP_TYPE[${app}]}" == docker ]] || continue
    printf '%s\n' "${app}"
  done < <(sbox_markers_list)
}

sbox_dash_render_config() {
  local dest=$1 unit label actions a list path container
  local web web_alias allowed
  web=$(sbox_web_host)
  web_alias=$(sbox_web_alias "${web}")
  allowed="\"${web}\"${web_alias:+, \"${web_alias}\"}"
  {
    printf '%s\n' "# /etc/sbox-dash/config.toml, generated by sbox-pack (sbox_dash_refresh in" \
      "# scripts/lib/common.sh) from the installed apps after every install/remove." \
      "# Do not edit: the next run rewrites it. Format: dashboard/config.example.toml." \
      "" "[server]" 'listen = "127.0.0.1"' "port = 8333" 'base_path = "/panel"' \
      "allowed_hosts = [${allowed}]" "" "[paths]" \
      'page = "/opt/sbox-pack/dashboard/static/index.html"' "" "[network]" 'interface = ""' "" "[timers]" \
      'names = ["certbot.timer", "sbox-health.timer", "sbox-docker-status.timer", "apt-daily-upgrade.timer"]'
    while IFS='|' read -r unit label actions; do
      list=""
      for a in ${actions}; do
        list+="${list:+, }\"${a}\""
      done
      printf '\n[[units]]\nname = "%s"\nlabel = "%s"\nactions = [%s]\n' "${unit}" "${label}" "${list}"
    done < <(sbox_dash_units)
    while IFS='|' read -r path label container; do
      printf '\n[[links]]\nlabel = "%s"\npath = "%s"\ncontainer = "%s"\n' "${label}" "${path}" "${container}"
    done < <(sbox_dash_links)
    while IFS= read -r container; do
      list=""
      for a in ${SBOX_CONTAINER_ACTIONS}; do
        list+="${list:+, }\"${a}\""
      done
      printf '\n[[containers]]\nname = "%s"\nactions = [%s]\n' "${container}" "${list}"
    done < <(sbox_dash_containers)
  } >"${dest}"
}

# The sudo rule: one fully spelled-out command line per unit and action.
sbox_dash_render_sudoers() {
  local dest=$1 unit label actions a cmds=()
  while IFS='|' read -r unit label actions; do
    for a in ${actions}; do
      case "${a}" in
        enable | disable) cmds+=("/usr/bin/systemctl ${a} --now ${unit}") ;;
        *) cmds+=("/usr/bin/systemctl ${a} ${unit}") ;;
      esac
    done
  done < <(sbox_dash_units)
  local app
  while IFS= read -r app; do
    for a in ${SBOX_CONTAINER_ACTIONS}; do
      cmds+=("/usr/bin/systemctl start sbox-container@${a}-${app}.service")
    done
  done < <(sbox_dash_containers)
  {
    printf '%s\n' "# /etc/sudoers.d/sbox-dash, generated by sbox-pack (sbox_dash_refresh) from the" \
      "# installed apps. The dashboard user may run exactly these command lines as" \
      "# root, without a password; nothing else. No wildcards: sudo matches the" \
      "# whole line, arguments included. This is the only NOPASSWD rule sbox-pack" \
      "# writes. Validated with visudo -cf before it is installed (0440)." \
      "" "Cmnd_Alias SBOX_DASH = \\"
    local i last=$((${#cmds[@]} - 1))
    for i in "${!cmds[@]}"; do
      if ((i < last)); then
        printf '    %s, \\\n' "${cmds[$i]}"
      else
        printf '    %s\n' "${cmds[$i]}"
      fi
    done
    printf '\n%s\n' "sboxdash ALL=(root) NOPASSWD: SBOX_DASH"
  } >"${dest}"
}

# The dashboard's nginx files: /panel behind Authelia (snippets/auth.conf) and
# /panel -> /panel/. Any retired Basic Auth login form files are removed.
sbox_dash_nginx_install() {
  local root f
  root=$(sbox_root)
  sbox_run rm -f /etc/nginx/apps/panel-login.conf /etc/nginx/apps/panel-logout.conf /etc/nginx/conf.d/sbox-panel.conf
  for f in panel.conf panel-redirect.conf; do
    sbox_install_file "${root}/nginx/apps/${f}" "/etc/nginx/apps/${f}" 0644
  done
  sbox_nginx_reload
}

sbox_dash_refresh() {
  sbox_marker_installed dashboard || [[ "${SBOX_DASH_INSTALLING:-0}" == 1 ]] || return 0
  sbox_apps_load
  if sbox_dry_run; then
    log "Would render ${SBOX_DASH_CONFIG} and ${SBOX_DASH_SUDOERS} for: $(sbox_dash_units | cut -d'|' -f1 | paste -sd' ' -)."
    return 0
  fi
  local tmp changed=0 err unit="${SBOX_SYSTEMD_UNITS:-/etc/systemd/system}/sbox-container@.service"
  # The container buttons' unit; here rather than in install/dashboard.sh so
  # that sbox update brings it to dashboards installed before it existed.
  if ! cmp -s "$(sbox_root)/systemd/sbox-container@.service" "${unit}"; then
    sbox_install_file "$(sbox_root)/systemd/sbox-container@.service" "${unit}" 0644
    sbox_systemctl daemon-reload
    # Failed button runs from before the unit had CollectMode= stay loaded
    # until they are reset. The pattern only matches loaded units; none is fine.
    if sbox_systemd_running; then
      systemctl reset-failed 'sbox-container@*.service' >/dev/null 2>&1 || true
    fi
  fi
  tmp=$(mktemp -d)
  sbox_dash_render_config "${tmp}/config.toml"
  sbox_dash_render_sudoers "${tmp}/sudoers"
  err=$(visudo -cf "${tmp}/sudoers" 2>&1) || { rm -rf -- "${tmp}"; die "the generated sudoers rule does not validate: ${err}"; }
  if ! cmp -s "${tmp}/config.toml" "${SBOX_DASH_CONFIG}"; then
    install -d -m 0755 "$(dirname "${SBOX_DASH_CONFIG}")"
    install -m 0644 -o root -g root "${tmp}/config.toml" "${SBOX_DASH_CONFIG}"
    changed=1
  fi
  if ! cmp -s "${tmp}/sudoers" "${SBOX_DASH_SUDOERS}"; then
    install -m 0440 -o root -g root "${tmp}/sudoers" "${SBOX_DASH_SUDOERS}"
    changed=1
  fi
  rm -rf -- "${tmp}"
  if ((changed)); then
    log "Dashboard whitelist: $(sbox_dash_units | cut -d'|' -f1 | paste -sd' ' -). App links: $(sbox_dash_links | cut -d'|' -f1 | paste -sd' ' -). Container buttons: $(sbox_dash_containers | paste -sd' ' -)."
    if sbox_systemd_running && systemctl is-active --quiet sbox-dash.service; then
      systemctl restart sbox-dash.service
    fi
  fi
}

