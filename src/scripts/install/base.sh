#!/usr/bin/env bash
# install/base.sh — the base app. Every sbox-pack install runs it first.
#
# What it sets up, and who reads it:
#   - /usr/local/sbin/sbox-alert: records RAID, SMART and health alerts in
#     /var/lib/sbox-pack/alerts.json for the dashboard. No mail, no push.
#   - RAID, only when /proc/mdstat lists md arrays:
#     /etc/mdadm/mdadm.conf.d/sbox.conf (PROGRAM sbox-alert). Debian's
#     mdadm.conf is not touched; mdmonitor.service reads both on restart.
#   - SMART: /etc/smartd.conf (Debian's line in it, commented) with daily
#     short and weekly long self-tests and warnings to sbox-alert. When
#     smartctl finds no disks (a VM), smartd is disabled instead: it would
#     only fail there.
#   - sbox-health.timer: every minute sbox-health writes
#     /run/sbox-pack/health.json and keeps the health alerts in step.
#   - /etc/sbox-pack/alerts.conf: when disk space alerts start (installed
#     once, then the user's; sbox_alerts_conf).
#   - TCP congestion control BBR instead of cubic:
#     /etc/sysctl.d/60-sbox-tcp-bbr.conf (sysctl/ says why), set right away.
#   - socket buffers up to 16 MB (autotuning limits, for 1 and 10 Gbit/s
#     alike) and the queue discipline fq: /etc/sysctl.d/61-sbox-net-buffers.conf,
#     applied with sysctl --system; the default route's interface gets fq now.
#   - sbox-pack's ports inside the ephemeral range are reserved, so outgoing
#     connections never take them: /etc/sysctl.d/62-sbox-reserved-ports.conf,
#     set right away.
#   - virtual memory for hard disks (swappiness 0, dirty data written from
#     64 MiB on, at most 256 MiB): /etc/sysctl.d/63-sbox-vm.conf, set right
#     away.
#   - read-ahead of rotational disks and RAID arrays at most 256 KiB:
#     /etc/udev/rules.d/69-sbox-readahead.rules; udevd reads it at boot, and
#     disks that are up now are set right away.
#   - SSH: asks for the port and renders /etc/ssh/sshd_config.d/10-sbox.conf
#     (Port, AllowUsers <master>, DenyGroups ftponly, PermitRootLogin no,
#     X11Forwarding no) into /etc/sbox-pack/pending/. sbox_finish applies it
#     at the very end of the run, with an automatic revert.
#
# Unattended (SBOX_NONINTERACTIVE=1): SBOX_SSH_PORT is required;
# SBOX_SSH_CONFIRM=yes lets the SSH change be applied without a dialog.
#
# Usage: base.sh [--dry-run]
# Exit codes: 0 ok, 1 error, 2 usage.

set -Eeuo pipefail

SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"

case "${1:-}" in
  "") ;;
  --dry-run) export SBOX_DRY_RUN=1 ;;
  -h | --help)
    sed -n '2,/^# Exit codes/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
    exit 0
    ;;
  *) usage_error "unknown argument: $1" ;;
esac

sbox_require_root "the base app"
MASTER=$(master_user)

ask_ssh_port() {
  local current port listener
  current=$(sbox_ssh_current_port)
  if sbox_noninteractive; then
    [[ -n "${SBOX_SSH_PORT:-}" ]] || die "non-interactive mode needs SBOX_SSH_PORT (sshd listens on ${current} now)."
    port=${SBOX_SSH_PORT}
    sbox_ssh_port_valid "${port}" || die "SBOX_SSH_PORT=${port} is not a usable port (1-65535, not one of the ports other sbox-pack apps use)."
  else
    port=${SBOX_SSH_PORT:-${current}}
    while true; do
      ask port "SSH port. sshd listens on ${current} now. Another port keeps most scanners away; the firewall app opens whatever you choose." "${port}"
      if ! sbox_ssh_port_valid "${port}"; then
        sbox_msgbox "Port ${port} is not usable: use 1-65535, and not a port another sbox-pack app uses (21, 80, 443, 22000, 40000-40100, 42181, 50000-50020, 51000, 61963 and the local app ports)."
        continue
      fi
      break
    done
  fi
  listener=$(sbox_port_listener "${port}")
  if [[ -n "${listener}" && "${listener}" != sshd ]]; then
    die "port ${port} is already used by ${listener}."
  fi
  printf '%s\n' "${port}"
}

log "Base app: alerts, RAID and SMART monitoring, health timer, SSH settings."
pkg_install python3 openssh-server iproute2 smartmontools

# --- alerts ---------------------------------------------------------------
sbox_link_tool sbox-alert
if [[ ! -d "${SBOX_STATE}" ]]; then
  sbox_run install -d -m 0755 "${SBOX_STATE}"
fi

# --- RAID -----------------------------------------------------------------
if grep -Eq '^md[^ ]* : ' /proc/mdstat 2>/dev/null; then
  pkg_install mdadm
  sbox_install_file "${SBOX_ROOT}/mdadm/mdadm.conf.snippet" /etc/mdadm/mdadm.conf.d/sbox.conf 0644
  sbox_systemctl restart mdmonitor.service || warn "mdmonitor.service did not restart. A RAID0-only system has nothing to monitor, and mdadm --monitor exits there."
  log "RAID events now go to sbox-alert. Test it with: sudo mdadm --monitor --scan --oneshot --test"
else
  log "No md RAID arrays in /proc/mdstat, so RAID monitoring is not set up."
fi

# --- SMART ----------------------------------------------------------------
sbox_install_file "${SBOX_ROOT}/mdadm/smartd.conf" /etc/smartd.conf 0644
smart_disks=0
if ! sbox_dry_run; then
  smart_disks=$(smartctl --scan 2>/dev/null | grep -c '^/dev/') || smart_disks=0
fi
if ((smart_disks > 0)); then
  log "smartctl finds ${smart_disks} disk(s); restarting smartd with the new settings."
  sbox_systemctl enable smartmontools.service
  sbox_systemctl restart smartmontools.service
else
  log "smartctl finds no disks (a VM?). smartd is disabled, because it would only fail here."
  sbox_systemctl disable --now smartmontools.service
fi

# --- network --------------------------------------------------------------
sbox_tcp_bbr
sbox_net_buffers
sbox_reserved_ports
sbox_vm_tuning
sbox_hdd_readahead

# --- health timer ---------------------------------------------------------
sbox_install_file "${SBOX_ROOT}/systemd/sbox-health.service" /etc/systemd/system/sbox-health.service 0644
sbox_install_file "${SBOX_ROOT}/systemd/sbox-health.timer" /etc/systemd/system/sbox-health.timer 0644
sbox_systemctl daemon-reload
sbox_alerts_conf
sbox_systemctl enable --now sbox-health.timer

# --- SSH (applied last, by sbox_finish) -----------------------------------
port=$(ask_ssh_port)
staged="${SBOX_PENDING}/sshd-10-sbox.conf"
sbox_render_template "${SBOX_ROOT}/ssh/sshd_config.d/10-sbox.conf" "${staged}" 0644 \
  "SSH_PORT=${port}" "MASTER=${MASTER}"
if ! sbox_dry_run; then
  # The drop-in alone, as a whole config, must already be valid sshd syntax.
  err=$(sshd -t -f "${staged}" 2>&1) || die "the rendered sshd drop-in is not valid: ${err}"
fi

sbox_note "Base app done. The SSH settings (port ${port}, only ${MASTER}, no root login) are applied at the end of this run, with an automatic revert."
