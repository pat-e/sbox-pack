# shellcheck shell=bash
# lib/security.sh — Security: the sshd drop-in with its timed revert, the nftables firewall
# (table inet sbox) and fail2ban's jails.
#
# Loaded by scripts/lib/common.sh (at its end), never sourced on its own: it
# defines functions and defaults only and uses the core helpers (log, die,
# sbox_run, sbox_install_file, ...) from common.sh.

# ---------------------------------------------------------------------------
# SSH. The base app renders the sshd drop-in into SBOX_PENDING; sbox_finish
# applies it at the very end of an install run, so a dropped connection
# cannot cut the install short. A transient systemd timer
# (sbox-sshd-revert.timer) puts the previous state back after
# SBOX_SSH_REVERT_SECONDS unless the admin confirms that a new login works.
# Confirming is nothing more than stopping that timer.
# ---------------------------------------------------------------------------

SBOX_PENDING="${SBOX_PENDING:-/etc/sbox-pack/pending}"
SBOX_SSHD_DROPIN="${SBOX_SSHD_DROPIN:-/etc/ssh/sshd_config.d/10-sbox.conf}"
SBOX_SSH_REVERT_SECONDS="${SBOX_SSH_REVERT_SECONDS:-180}"
SBOX_SSH_REVERT_UNIT=sbox-sshd-revert
# What sbox_ssh_apply_pending did: none, unchanged, staged, kept, reverted.
SBOX_SSH_RESULT=none

# Ports other sbox-pack apps use by default (docs/apps/ports.md and local
# 127.0.0.1 app ports); sshd must not take one of them.
SBOX_RESERVED_PORTS="21 80 443 5800 5801 6789 8080 8088 8089 8096 8191 8333 8384 8989 9000 9091 9696 10334 10767 19754 22000 42181 51000 61963 65080"

sbox_ssh_current_port() {
  local port
  port=$(sshd -T 2>/dev/null | awk '$1 == "port" { print $2; exit }') || true
  printf '%s\n' "${port:-22}"
}

sbox_ssh_port_valid() {
  local port=$1 p
  [[ "${port}" =~ ^[1-9][0-9]{0,4}$ ]] || return 1
  ((port <= 65535)) || return 1
  for p in ${SBOX_RESERVED_PORTS}; do
    [[ "${port}" != "${p}" ]] || return 1
  done
  # vsftpd's passive range.
  ((port < 40000 || port > 40100)) || return 1
  # webircchat's Passive DCC range.
  ((port < 50000 || port > 50020)) || return 1
  return 0
}

# The process name listening on a TCP port, empty when the port is free.
sbox_port_listener() {
  local port=$1 line
  line=$(ss -Hltnp "sport = :${port}" 2>/dev/null | head -n 1) || true
  [[ -n "${line}" ]] || return 0
  if [[ "${line}" =~ users:\(\(\"([^\"]+)\" ]]; then
    printf '%s\n' "${BASH_REMATCH[1]}"
  else
    printf '%s\n' unknown
  fi
}

_sbox_ssh_restore() {
  local target=$1 prev=$2
  if [[ -f "${prev}" ]]; then
    install -m 0644 -o root -g root "${prev}" "${target}"
  else
    rm -f -- "${target}"
  fi
}

# True when sshd answers with its banner on 127.0.0.1:port.
_sbox_ssh_banner() {
  local port=$1 banner=""
  # shellcheck disable=SC2016 # $1 is expanded by the inner bash
  banner=$(timeout 5 bash -c 'exec 3<>"/dev/tcp/127.0.0.1/$1" && IFS= read -r -t 4 line <&3 && printf "%s" "${line}"' _ "${port}" 2>/dev/null) || true
  [[ "${banner}" == SSH-2.0-* ]]
}

sbox_ssh_apply_pending() {
  local staged="${SBOX_PENDING}/sshd-10-sbox.conf" target=${SBOX_SSHD_DROPIN}
  local prev="${SBOX_PENDING}/sshd-10-sbox.conf.previous"
  [[ -f "${staged}" ]] || return 0
  if [[ -f "${target}" ]] && cmp -s "${staged}" "${target}"; then
    log "The sshd drop-in ${target} is already current."
    sbox_run rm -f -- "${staged}"
    SBOX_SSH_RESULT=unchanged
    return 0
  fi
  local master port
  master=$(master_user)
  port=$(awk '$1 == "Port" { print $2; exit }' "${staged}")
  sbox_ssh_port_valid "${port}" || die "the staged sshd drop-in ${staged} has no valid Port (${port:-none})."
  if ! sbox_systemd_running; then
    warn "systemd is not running here, so the SSH change stays staged in ${staged}."
    SBOX_SSH_RESULT=staged
    return 0
  fi
  if sbox_noninteractive && [[ "${SBOX_SSH_CONFIRM:-}" != yes ]]; then
    warn "The SSH change is not applied unattended. It stays staged in ${staged}. Set SBOX_SSH_CONFIRM=yes to apply it after the local checks, or run sudo sbox install base --reinstall in a terminal."
    SBOX_SSH_RESULT=staged
    return 0
  fi
  if systemctl is-active --quiet ssh.socket; then
    die "ssh.socket is active: sshd is socket-activated, and its port is set in the socket unit, not in sshd_config. sbox-pack only changes ssh.service. Nothing was changed."
  fi
  systemctl is-active --quiet ssh.service || die "ssh.service is not running, so there is no sshd to reload. Nothing was changed."
  # Once root cannot log in, the master user is the way in.
  if [[ "$(passwd -S "${master}" 2>/dev/null | awk '{ print $2 }')" != P ]]; then
    die "${master} has no usable password, so it could not log in after the change. Nothing was changed."
  fi
  if sbox_dry_run; then
    log "Would install ${target} (port ${port}, AllowUsers ${master}, no root login), reload ssh.service, and restore the old settings after ${SBOX_SSH_REVERT_SECONDS} s unless a new login is confirmed."
    return 0
  fi

  if [[ -f "${target}" ]]; then
    sbox_keep_edits "${target}"
    cp -p -- "${target}" "${prev}"
  else
    rm -f -- "${prev}"
  fi
  install -D -m 0644 -o root -g root "${staged}" "${target}"
  local err effective
  if ! err=$(sshd -t 2>&1); then
    _sbox_ssh_restore "${target}" "${prev}"
    die "sshd rejected the new settings, so the old ones are back. sshd said: ${err}"
  fi
  effective=$(sshd -T -C "user=${master},host=localhost,addr=127.0.0.1" 2>&1) || effective=""
  if ! grep -qx "port ${port}" <<<"${effective}" || ! grep -qx "permitrootlogin no" <<<"${effective}" ||
    ! grep -qx "allowusers ${master}" <<<"${effective}"; then
    _sbox_ssh_restore "${target}" "${prev}"
    die "another file under /etc/ssh overrides the sbox-pack drop-in (sshd -T does not show port ${port}, AllowUsers ${master} and PermitRootLogin no). The old settings are back."
  fi

  # Arm the revert before sshd sees the change. It restores the previous
  # drop-in (or removes ours), forgets the staged copy and reloads sshd.
  local restore
  if [[ -f "${prev}" ]]; then
    restore="install -m 0644 -o root -g root '${prev}' '${target}'"
  else
    restore="rm -f '${target}'"
  fi
  systemctl stop "${SBOX_SSH_REVERT_UNIT}.timer" "${SBOX_SSH_REVERT_UNIT}.service" >/dev/null 2>&1 || true
  systemctl reset-failed "${SBOX_SSH_REVERT_UNIT}.timer" "${SBOX_SSH_REVERT_UNIT}.service" >/dev/null 2>&1 || true
  if ! systemd-run --quiet --unit="${SBOX_SSH_REVERT_UNIT}" \
    --description="sbox-pack: undo the SSH change unless it was confirmed" \
    --on-active="${SBOX_SSH_REVERT_SECONDS}s" --timer-property=AccuracySec=1s \
    /bin/sh -c "${restore}; rm -f '${staged}'; systemctl reload-or-restart ssh.service"; then
    _sbox_ssh_restore "${target}" "${prev}"
    die "could not arm the automatic revert (systemd-run failed), so the SSH change was not made."
  fi
  log "Reloading sshd: port ${port}, only ${master} may log in, no root login. Your current session stays open."
  if ! systemctl reload ssh.service; then
    systemctl stop "${SBOX_SSH_REVERT_UNIT}.timer" >/dev/null 2>&1 || true
    systemctl start "${SBOX_SSH_REVERT_UNIT}.service" || true
    die "reloading ssh.service failed; the old settings were put back."
  fi

  local tries=0
  until [[ "$(sbox_port_listener "${port}")" == sshd ]] && _sbox_ssh_banner "${port}"; do
    tries=$((tries + 1))
    if ((tries >= 10)); then
      systemctl stop "${SBOX_SSH_REVERT_UNIT}.timer" >/dev/null 2>&1 || true
      systemctl start "${SBOX_SSH_REVERT_UNIT}.service" || true
      die "sshd does not answer on port ${port} after the reload; the old settings were put back."
    fi
    sleep 1
  done

  local keep=0 ip="" host=""
  ip=$(sbox_primary_ipv4)
  host=$(sbox_conf_get SBOX_HOSTNAME 2>/dev/null || hostname -f 2>/dev/null || hostname)
  if sbox_noninteractive; then
    log "sshd answers on port ${port}. SBOX_SSH_CONFIRM=yes: keeping the change without a dialog."
    keep=1
  else
    if whiptail --title "sbox-pack: confirm SSH" --yes-button "Keep" --no-button "Undo" --yesno \
      "The new SSH settings are active: port ${port}, only ${master} may log in, root login is off.

Keep this session open. In a NEW terminal, log in:

  ssh -p ${port} ${master}@${ip:-${host}}

Choose Keep only if that login worked. Undo, or no answer within ${SBOX_SSH_REVERT_SECONDS} seconds, puts the previous settings back." 18 76; then
      keep=1
    fi
  fi

  if ((keep)); then
    if ! systemctl is-active --quiet "${SBOX_SSH_REVERT_UNIT}.timer"; then
      warn "The automatic revert already ran, so the previous SSH settings are back. Run sudo sbox install base --reinstall to try again."
      SBOX_SSH_RESULT=reverted
      return 0
    fi
    systemctl stop "${SBOX_SSH_REVERT_UNIT}.timer"
    rm -f -- "${staged}" "${prev}"
    sbox_conf_set SBOX_SSH_PORT "${port}"
    log "Kept the SSH settings. Log in with: ssh -p ${port} ${master}@${ip:-${host}}"
    SBOX_SSH_RESULT=kept
    sbox_file_record "${target}"
  else
    systemctl stop "${SBOX_SSH_REVERT_UNIT}.timer" >/dev/null 2>&1 || true
    systemctl start "${SBOX_SSH_REVERT_UNIT}.service" || true
    warn "Undone: the previous SSH settings are back. Run sudo sbox install base --reinstall to try again."
    SBOX_SSH_RESULT=reverted
  fi
}

# For the end-of-run summary in install-stage2.sh.
sbox_ssh_result() {
  printf '%s\n' "${SBOX_SSH_RESULT}"
}

sbox_firewall_result() {
  printf '%s\n' "${SBOX_FW_RESULT}"
}

# ---------------------------------------------------------------------------
# Firewall (nftables app). /etc/nftables.conf holds only "table inet sbox".
# sbox_firewall_refresh renders it from the installed apps and the SSH
# port(s) and applies it with a transient revert timer
# (sbox-nft-revert.timer). The first activation needs a confirmed new login,
# like the SSH change; later refreshes are checked automatically, because
# they never drop the port sshd listens on.
# ---------------------------------------------------------------------------

SBOX_NFT_CONF="${SBOX_NFT_CONF:-/etc/nftables.conf}"
SBOX_NFT_DROPIN="${SBOX_NFT_DROPIN:-/etc/systemd/system/nftables.service.d/10-sbox.conf}"
SBOX_NFT_FRAGMENTS="${SBOX_NFT_FRAGMENTS:-/etc/sbox-pack/nftables.d}"
SBOX_FW_REVERT_SECONDS="${SBOX_FW_REVERT_SECONDS:-120}"
SBOX_FW_REVERT_UNIT=sbox-nft-revert
SBOX_FW_RESULT=none

# "proto port" lines (port may be a range) for the host sockets to open.
sbox_firewall_ports() {
  local p staged="${SBOX_PENDING}/sshd-10-sbox.conf"
  {
    for p in "$(sbox_ssh_current_port)" "$(sbox_conf_get SBOX_SSH_PORT 2>/dev/null || true)"; do
      [[ -z "${p}" ]] || printf 'tcp %s\n' "${p}"
    done
    if [[ -f "${staged}" ]]; then
      awk '$1 == "Port" { print "tcp " $2 }' "${staged}"
    fi
    if sbox_marker_installed nginx; then
      printf '%s\n' "tcp 80" "tcp 443"
    fi
    if sbox_marker_installed vsftpd; then
      printf '%s\n' "tcp 21" "tcp 40000-40100"
    fi
    if sbox_marker_installed wireguard; then
      p=$(sbox_conf_get SBOX_WG_PORT 2>/dev/null || true)
      printf 'udp %s\n' "${p:-51000}"
    fi
  } | sort -u -t ' ' -k1,1 -k2,2n
}

# One nft rule per protocol, or a comment when nothing is open.
_sbox_fw_rule() {
  local proto=$1 list
  list=$(awk -v p="${proto}" '$1 == p { print $2 }' | paste -sd, - | sed 's/,/, /g')
  if [[ -n "${list}" ]]; then
    printf '%s dport { %s } accept\n' "${proto}" "${list}"
  else
    printf '# no %s ports\n' "${proto}"
  fi
}

# "name hash; ..." for the fragments in SBOX_NFT_FRAGMENTS, or "none".
_sbox_fw_fragments() {
  local f list=""
  shopt -s nullglob
  for f in "${SBOX_NFT_FRAGMENTS}"/*.nft; do
    list+="${list:+; }$(basename -- "${f}") $(sha256sum -- "${f}" | cut -c1-16)"
  done
  shopt -u nullglob
  printf '%s\n' "${list:-none}"
}

sbox_firewall_render() {
  local dest=$1 ports tcp udp
  ports=$(sbox_firewall_ports)
  tcp=$(_sbox_fw_rule tcp <<<"${ports}")
  udp=$(_sbox_fw_rule udp <<<"${ports}")
  sbox_render_template "${SBOX_ROOT}/nftables/nftables.conf" "${dest}" 0644 \
    "TCP_RULE=${tcp}" "UDP_RULE=${udp}" "FRAGMENTS=$(_sbox_fw_fragments)"
}

_sbox_fw_loaded() {
  nft list table inet sbox >/dev/null 2>&1
}

# Render, check and apply. Called by the nftables app and by sbox_finish.
sbox_firewall_refresh() {
  sbox_marker_installed nftables || [[ "${SBOX_FW_INSTALLING:-0}" == 1 ]] || return 0
  local staged="${SBOX_PENDING}/nftables.conf" err
  if ! sbox_dry_run; then
    [[ -d "${SBOX_NFT_FRAGMENTS}" ]] || install -d -m 0755 "${SBOX_NFT_FRAGMENTS}"
  fi
  sbox_firewall_render "${staged}"
  if sbox_dry_run; then
    log "Would check and load the firewall rules (open: $(sbox_firewall_ports | paste -sd' ' -))."
    return 0
  fi
  err=$(nft -c -f "${staged}" 2>&1) || die "the rendered firewall rules do not load: ${err}"
  if [[ -f "${SBOX_NFT_CONF}" ]] && cmp -s "${staged}" "${SBOX_NFT_CONF}" && _sbox_fw_loaded; then
    rm -f -- "${staged}"
    log "Firewall rules unchanged."
    SBOX_FW_RESULT=unchanged
    return 0
  fi
  if ! sbox_systemd_running; then
    warn "systemd is not running here, so the firewall rules stay staged in ${staged}."
    SBOX_FW_RESULT=staged
    return 0
  fi
  local first=1
  if _sbox_fw_loaded && grep -q '^table inet sbox' "${SBOX_NFT_CONF}" 2>/dev/null; then
    first=0
  fi
  if ((first)) && sbox_noninteractive && [[ "${SBOX_FW_CONFIRM:-}" != yes ]]; then
    warn "The firewall is not switched on unattended. Its rules stay staged in ${staged}. Set SBOX_FW_CONFIRM=yes, or run sudo sbox install nftables --reinstall in a terminal."
    SBOX_FW_RESULT=staged
    return 0
  fi

  # Keep the current file for the revert. Loading it again is only safe
  # when it is ours: Debian's default starts with "flush ruleset".
  local prev="${SBOX_PENDING}/nftables.conf.previous" reload_prev restore was_enabled=1
  sbox_keep_edits "${SBOX_NFT_CONF}"
  if [[ -f "${SBOX_NFT_CONF}" ]]; then
    cp -p -- "${SBOX_NFT_CONF}" "${prev}"
    restore="install -m 0644 -o root -g root '${prev}' '${SBOX_NFT_CONF}'"
  else
    rm -f -- "${prev}"
    restore="rm -f '${SBOX_NFT_CONF}'"
  fi
  if [[ -f "${prev}" ]] && grep -q '^table inet sbox' "${prev}" && ! grep -Eq '^[[:space:]]*flush[[:space:]]+ruleset' "${prev}"; then
    reload_prev="nft -f '${SBOX_NFT_CONF}'"
  else
    reload_prev="nft delete table inet sbox"
  fi
  systemctl is-enabled --quiet nftables.service || was_enabled=0
  if ((was_enabled == 0)); then
    restore="${restore}; systemctl disable --quiet nftables.service"
  fi

  sbox_install_file "${SBOX_ROOT}/nftables/nftables.service.d-sbox.conf" "${SBOX_NFT_DROPIN}" 0644
  systemctl daemon-reload
  systemctl enable --quiet nftables.service
  install -m 0644 -o root -g root "${staged}" "${SBOX_NFT_CONF}"

  systemctl stop "${SBOX_FW_REVERT_UNIT}.timer" "${SBOX_FW_REVERT_UNIT}.service" >/dev/null 2>&1 || true
  systemctl reset-failed "${SBOX_FW_REVERT_UNIT}.timer" "${SBOX_FW_REVERT_UNIT}.service" >/dev/null 2>&1 || true
  if ! systemd-run --quiet --unit="${SBOX_FW_REVERT_UNIT}" \
    --description="sbox-pack: undo the firewall change unless it was confirmed" \
    --on-active="${SBOX_FW_REVERT_SECONDS}s" --timer-property=AccuracySec=1s \
    /bin/sh -c "${restore}; ${reload_prev}; rm -f '${staged}'"; then
    /bin/sh -c "${restore}" || true
    die "could not arm the automatic revert (systemd-run failed), so the firewall was not changed."
  fi
  if ! err=$(nft -f "${SBOX_NFT_CONF}" 2>&1); then
    systemctl stop "${SBOX_FW_REVERT_UNIT}.timer" >/dev/null 2>&1 || true
    systemctl start "${SBOX_FW_REVERT_UNIT}.service" || true
    die "loading the firewall rules failed, the previous state is back: ${err}"
  fi
  local ssh_port
  ssh_port=$(sbox_ssh_current_port)
  if ! nft list chain inet sbox input 2>/dev/null | grep -Eq "tcp dport (\\{[^}]*\\b${ssh_port}\\b[^}]*\\}|${ssh_port}) accept"; then
    systemctl stop "${SBOX_FW_REVERT_UNIT}.timer" >/dev/null 2>&1 || true
    systemctl start "${SBOX_FW_REVERT_UNIT}.service" || true
    die "the loaded firewall does not open the SSH port ${ssh_port}; the previous state is back."
  fi

  local keep=1
  if ((first)) && ! sbox_noninteractive; then
    local master ip
    master=$(master_user)
    ip=$(sbox_primary_ipv4)
    if ! whiptail --title "sbox-pack: confirm firewall" --yes-button "Keep" --no-button "Undo" --yesno \
      "The firewall is on: everything is dropped except $(sbox_firewall_ports | paste -sd' ' - | sed 's/tcp /tcp:/g; s/udp /udp:/g').

Keep this session open. In a NEW terminal, log in:

  ssh -p ${ssh_port} ${master}@${ip:-<this server>}

Choose Keep only if that worked. Undo, or no answer within ${SBOX_FW_REVERT_SECONDS} seconds, switches the firewall off again." 18 76; then
      keep=0
    fi
  fi
  if ((keep)); then
    if ! systemctl is-active --quiet "${SBOX_FW_REVERT_UNIT}.timer"; then
      warn "The automatic revert already ran, so the previous firewall state is back. Run sudo sbox install nftables --reinstall to try again."
      SBOX_FW_RESULT=reverted
      return 0
    fi
    systemctl stop "${SBOX_FW_REVERT_UNIT}.timer"
    rm -f -- "${staged}" "${prev}"
    log "Firewall rules loaded: open $(sbox_firewall_ports | paste -sd' ' -)."
    SBOX_FW_RESULT=kept
    sbox_file_record "${SBOX_NFT_CONF}"
  else
    systemctl stop "${SBOX_FW_REVERT_UNIT}.timer" >/dev/null 2>&1 || true
    systemctl start "${SBOX_FW_REVERT_UNIT}.service" || true
    warn "Undone: the previous firewall state is back."
    SBOX_FW_RESULT=reverted
  fi
}

# ---------------------------------------------------------------------------
# fail2ban (fail2ban app). jail.d/sbox.local enables a jail only for an
# installed app, because fail2ban refuses to start on a missing log file.
# sbox_finish re-renders it after every install run.
# ---------------------------------------------------------------------------

SBOX_F2B_JAIL="${SBOX_F2B_JAIL:-/etc/fail2ban/jail.d/sbox.local}"

# The SSH port(s) fail2ban should watch, comma-separated.
sbox_ssh_ports_csv() {
  sbox_firewall_ports | awk '$1 == "tcp"' | while read -r _ port; do
    case "${port}" in
      80 | 443 | 21 | 40000-40100 | *-*) ;;
      *) printf '%s\n' "${port}" ;;
    esac
  done | sort -un | paste -sd, -
}

sbox_fail2ban_refresh() {
  sbox_marker_installed fail2ban || [[ "${SBOX_F2B_INSTALLING:-0}" == 1 ]] || return 0
  local nginx=false vsftpd=false err
  if sbox_marker_installed nginx; then
    nginx=true
  fi
  if sbox_marker_installed vsftpd; then
    vsftpd=true
  fi
  local before=""
  [[ -f "${SBOX_F2B_JAIL}" ]] && before=$(<"${SBOX_F2B_JAIL}")
  if [[ "${nginx}" == true && ! -f /etc/fail2ban/filter.d/authelia.conf && -f "${SBOX_ROOT}/fail2ban/filter.d/authelia.conf" ]]; then
    sbox_install_file "${SBOX_ROOT}/fail2ban/filter.d/authelia.conf" /etc/fail2ban/filter.d/authelia.conf 0644
  fi
  # The [sbox-blacklist] jail needs its filter and action (servers that updated have neither yet).
  if [[ ! -f /etc/fail2ban/filter.d/sbox-blacklist.conf && -f "${SBOX_ROOT}/fail2ban/filter.d/sbox-blacklist.conf" ]]; then
    sbox_install_file "${SBOX_ROOT}/fail2ban/filter.d/sbox-blacklist.conf" /etc/fail2ban/filter.d/sbox-blacklist.conf 0644
  fi
  if [[ ! -f /etc/fail2ban/action.d/sbox-blacklist.conf && -f "${SBOX_ROOT}/fail2ban/action.d/sbox-blacklist.conf" ]]; then
    sbox_install_file "${SBOX_ROOT}/fail2ban/action.d/sbox-blacklist.conf" /etc/fail2ban/action.d/sbox-blacklist.conf 0644
  fi
  sbox_render_template "${SBOX_ROOT}/fail2ban/jail.d/sbox.local" "${SBOX_F2B_JAIL}" 0644 \
    "SSH_PORTS=$(sbox_ssh_ports_csv)" "NGINX=${nginx}" "VSFTPD=${vsftpd}"
  if sbox_dry_run; then
    return 0
  fi
  if [[ -f "${SBOX_F2B_JAIL}" && "$(<"${SBOX_F2B_JAIL}")" == "${before}" ]] && [[ -n "${before}" ]]; then
    return 0
  fi
  err=$(fail2ban-client -t 2>&1) || die "fail2ban-client -t rejects the jails: ${err}"
  if sbox_systemd_running && systemctl is-active --quiet fail2ban.service; then
    systemctl reload fail2ban.service
    log "fail2ban reloaded (jails for: sshd$([[ "${nginx}" == true ]] && printf ', nginx')$([[ "${vsftpd}" == true ]] && printf ', vsftpd'), recidive, sbox-blacklist)."
    # The permanent blacklist file is the truth for the [sbox-blacklist] jail: ban what the
    # jail lost (fail2ban's database, a restart) and keep nothing that was removed.
    if [[ -f "${SBOX_ROOT}/scripts/sbox-f2b" && -f /etc/fail2ban/sbox-blacklist.list ]]; then
      python3 "${SBOX_ROOT}/scripts/sbox-f2b" blacklist sync || warn "fail2ban blacklist sync failed"
    fi
  fi
}

