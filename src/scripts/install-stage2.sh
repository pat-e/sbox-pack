#!/usr/bin/env bash
# install-stage2.sh — stage 2 of an sbox-pack install. Only install.sh runs it.
#
# Stage 1 (install.sh) has already checked the machine and placed this tree:
# /opt/sbox-pack for a real run; the checkout or a verified staging copy for
# --dry-run. Unlike install.sh, this file is covered by the release's
# SHA256SUMS. It reads its mode from what stage 1 exported:
#   SBOX_STAGE1=1, SBOX_LOCAL, SBOX_DRY_RUN, SBOX_ANSWERS_FILE,
#   SBOX_IMPORT_FLAG, SBOX_PASSWORD_STDIN, SBOX_MASTER_PASSWORD_FILE
#
# Order:
#   1. the machine checks again, from common.sh
#   2. answers file, --import directory, password channel
#   3. non-interactive: check the master name and read the password now,
#      before bootstrap starts apt/dpkg children that could read stdin. The
#      password waits in a 0600 file under /run that the EXIT trap removes.
#   4. bootstrap.sh: base tools (curl, gnupg, whiptail, sudo, git), apt sources,
#      unattended-upgrades
#   5. interactive: the master name and password, then the app checklist
#      (whiptail exists now)
#   6. create the master user, link /usr/local/sbin/sbox, install the apps
#
# Exit codes: 0 ok, 1 error, 2 usage.

set -Eeuo pipefail

script_path=$(readlink -f "${BASH_SOURCE[0]}")
SBOX_ROOT=$(cd "$(dirname "${script_path}")/.." && pwd)
export SBOX_ROOT

# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"

usage() {
  cat <<'EOF'
Usage: install-stage2.sh

Internal: install.sh runs this after it has placed the sbox-pack tree.
Run install.sh instead; see install.sh --help.
EOF
}

on_exit() {
  local status=$?
  sbox_shred_password_file || true
  exit "${status}"
}

finalize_import() {
  if [[ -n "${SBOX_IMPORT_FLAG:-}" ]]; then
    SBOX_IMPORT=${SBOX_IMPORT_FLAG}
  fi
  [[ -n "${SBOX_IMPORT:-}" ]] || return 0
  [[ -d "${SBOX_IMPORT}" ]] || die "--import directory does not exist: ${SBOX_IMPORT}"
  SBOX_IMPORT=$(readlink -f -- "${SBOX_IMPORT}")
  export SBOX_IMPORT
  log "Import directory ${SBOX_IMPORT} is recorded. An app installer copies ${SBOX_IMPORT}/<app>/ when that app is installed."
}

default_tui_ids() {
  sbox_apps_load
  local id
  for id in "${SBOX_APP_ORDER[@]}"; do
    [[ "$(sbox_app_field "${id}" tui)" == yes ]] || continue
    [[ "$(sbox_app_field "${id}" default)" == on ]] || continue
    printf '%s\n' "${id}"
  done
}

choose_apps() {
  local -a chosen=()
  if sbox_noninteractive; then
    [[ -v SBOX_APPS ]] || die "non-interactive mode needs SBOX_APPS. Set it empty for no optional apps, or to a comma- or space-separated list."
    sbox_capture_lines chosen sbox_split_apps "${SBOX_APPS}"
  elif sbox_dry_run; then
    log "Would open the checklist. Jellyfin stays off unless it is ticked."
    sbox_capture_lines chosen default_tui_ids
  else
    sbox_capture_lines chosen ask_checklist first
  fi
  if ((${#chosen[@]} > 0)); then
    printf '%s\n' "${chosen[@]}"
  fi
}

# The answer goes into the variable named by $1. A rejected name is
# explained in a message box, because a line on stderr would be drawn over
# by the next dialog at once.
#
# An existing login account (the Debian installer always creates one) can be
# taken over after a yes/no notice; the first such account (uid 1000) is
# offered as the default.
prompt_master_name() {
  local -n _name=$1
  local candidate="" problem first
  first=$(getent passwd 1000 | cut -d: -f1 || true)
  if [[ -n "${first}" && -z "$(sbox_master_adopt_problem "${first}")" ]]; then
    candidate=${first}
  fi
  while true; do
    ask candidate "Master user name: your SSH login, in group sudo (sudo asks for its password). Lowercase, starting with a letter. An existing login user (e.g. the one from the Debian installer) can be used." "${candidate}"
    problem=""
    if ! sbox_username_valid "${candidate}"; then
      problem="That name is not valid. Start with a lowercase letter, then use lowercase letters, digits, _ or -, at most 32 characters."
    elif sbox_username_reserved "${candidate}"; then
      problem="The name ${candidate} is reserved."
    elif getent passwd "${candidate}" >/dev/null 2>&1; then
      problem=$(sbox_master_adopt_problem "${candidate}")
      if [[ -z "${problem}" ]]; then
        if ask_yesno "User ${candidate} already exists. Use it as the master user?

Its home, files and SSH keys stay as they are. It joins group sudo (sudo asks for its password) and becomes the only SSH login. The password you enter next becomes its login password and the web login; type its current password to keep it." 16; then
          _name=${candidate}
          return 0
        fi
        continue
      fi
    elif getent group "${candidate}" >/dev/null 2>&1; then
      problem="Group ${candidate} already exists. Remove that empty group if an earlier attempt stopped halfway."
    fi
    if [[ -z "${problem}" ]]; then
      _name=${candidate}
      return 0
    fi
    sbox_msgbox "${problem}"
  done
}

# Read the master password once and park it under /run for the app
# installers (the nginx app writes it into htpasswd). The local copy is
# cleared right away; ask_password returns the parked copy from then on.
# pw is handed to the helpers by name (a nameref), so shellcheck cannot
# see it being used.
# shellcheck disable=SC2034
hold_master_password() {
  local pw=""
  ask_password pw
  sbox_hold_password pw
  pw=""
}

# shellcheck disable=SC2034 # pw is passed by name, see above
create_master() {
  local user=$1 pw=""
  ask_password pw
  sbox_create_master_user "${user}" pw
  pw=""
}

summary() {
  local user=$1
  shift
  local -a skipped=("$@")
  local app skipped_base=0
  log "Master user: ${user}"
  log "Log file: ${SBOX_LOG}"
  case "$(sbox_firewall_result)" in
    kept) sbox_note "Firewall: on (open: $(sbox_firewall_ports | paste -sd' ' -))." ;;
    staged) sbox_note "Firewall: rules staged, not loaded yet (${SBOX_PENDING}/nftables.conf)." ;;
    reverted) sbox_note "Firewall: switched off again (the change was undone)." ;;
  esac
  case "$(sbox_ssh_result)" in
    kept) sbox_note "SSH: only ${user} may log in now, on port $(sbox_conf_get SBOX_SSH_PORT || true); root login is off. sudo asks for the password." ;;
    staged) sbox_note "SSH was not changed yet; the new settings are staged in ${SBOX_PENDING}. Log in as ${user}; sudo asks for the password." ;;
    reverted) sbox_note "SSH is back to its previous settings (the change was undone). Log in as ${user}; sudo asks for the password." ;;
    unchanged) sbox_note "SSH already matched the configured settings (port $(sbox_conf_get SBOX_SSH_PORT || true)); nothing changed." ;;
    *) sbox_note "SSH was not changed. Log in as ${user} with the provider image's sshd; sudo asks for the password." ;;
  esac
  for app in "${skipped[@]+"${skipped[@]}"}"; do
    if [[ "${app}" == base ]]; then
      skipped_base=1
    fi
  done
  if [[ "${skipped_base}" == 1 ]]; then
    log "The base app is not in this tree yet, so the sshd drop-in, RAID alerts and the health timer were not installed."
  fi
  if ((${#skipped[@]} > 0)); then
    log "No install script yet for:"
    for app in "${skipped[@]}"; do
      log "  ${app}"
    done
    log "Nothing was marked installed for those apps. When the script is in the tree, run: sudo sbox install <app>"
  fi
  sbox_note "Manage this machine with: sudo sbox (sbox list, sbox install <app>, sbox update)."
  local notes
  if ! sbox_dry_run && notes=$(sbox_notes_file) && [[ -f "${notes}" ]]; then
    log "The important lines above are also saved in ${notes}."
  fi
  if [[ "${SBOX_LOCAL:-0}" == 1 ]]; then
    log "A later sudo ./install.sh --local only refreshes the scripts. It does not create the user again."
  fi
}

# Offer a reboot at the end so every service starts with its final settings
# (and any new kernel, plus the docker group taking effect). Asked directly on
# the terminal so the summary above stays visible. Unattended: SBOX_REBOOT=yes.
offer_reboot() {
  local user=$1 answer="" port
  if sbox_dry_run; then
    log "Would ask: Reboot now? [Y/n]"
    return 0
  fi
  if sbox_noninteractive; then
    if [[ "${SBOX_REBOOT:-no}" != yes ]]; then
      log "Not rebooting (SBOX_REBOOT=yes in the answers file would). A reboot is a good idea: sudo reboot"
      return 0
    fi
  else
    [[ -t 0 ]] || return 0
    read -r -p "Last question: reboot now? [Y/n] " answer || answer=n
    if [[ -n "${answer}" && "${answer}" != [yY]* ]]; then
      log "Not rebooting. Later: sudo reboot"
      return 0
    fi
  fi
  if ! sbox_systemd_running; then
    log "systemd is not running here; not rebooting."
    return 0
  fi
  port=$(sbox_conf_get SBOX_SSH_PORT 2>/dev/null || true)
  log "Rebooting now. Log in again in a minute or two as ${user}${port:+ (SSH port ${port})}; the notes are in ~${user}/${SBOX_NOTES_NAME}."
  systemctl reboot
}

main() {
  case "${1:-}" in
    -h | --help)
      usage
      exit 0
      ;;
    "") ;;
    *) usage_error "install-stage2.sh takes no arguments. Run install.sh." ;;
  esac
  [[ "${SBOX_STAGE1:-0}" == 1 ]] || usage_error "run install.sh, not install-stage2.sh directly."
  sbox_require_root "install-stage2.sh"
  trap on_exit EXIT

  sbox_assert_supported_os
  sbox_assert_amd64
  sbox_assert_clean_machine
  sbox_assert_network
  if [[ -n "${SBOX_ANSWERS_FILE:-}" ]]; then
    export SBOX_NONINTERACTIVE=1
    sbox_load_answers "${SBOX_ANSWERS_FILE}"
  fi
  finalize_import
  sbox_password_reject_env
  if ! sbox_noninteractive && ! sbox_dry_run && [[ ! -t 0 ]]; then
    die "No terminal is available for the dialogs. For an unattended run use --answers FILE with SBOX_MASTER_PASSWORD_FILE or --password-stdin."
  fi
  sbox_prepare_log
  log "sbox-pack install. Tree ${SBOX_ROOT}. Version $(sbox_installed_tag)."

  # A master user from an earlier, interrupted run is reused, not recreated.
  local existing="" user=""
  if [[ -f "${SBOX_CONF}" ]]; then
    existing=$(sbox_conf_get SBOX_MASTER || true)
  fi
  if [[ -n "${existing}" ]]; then
    if [[ -n "${SBOX_MASTER:-}" && "${SBOX_MASTER}" != "${existing}" ]]; then
      die "This install already has master user ${existing}. Refusing to create ${SBOX_MASTER}."
    fi
    user=${existing}
  elif sbox_noninteractive; then
    [[ -n "${SBOX_MASTER:-}" ]] || die "non-interactive mode needs SBOX_MASTER."
    sbox_validate_master_name "${SBOX_MASTER}"
    user=${SBOX_MASTER}
    if ! sbox_dry_run; then
      hold_master_password
    fi
  fi

  if sbox_dry_run; then
    bash "${SBOX_ROOT}/scripts/bootstrap.sh" --dry-run
  else
    bash "${SBOX_ROOT}/scripts/bootstrap.sh"
  fi

  if [[ -z "${user}" ]]; then
    if sbox_dry_run; then
      user="(asked in the dialog)"
      log "Would ask for the master user name and password (typed twice, at least ${SBOX_PASSWORD_MIN} characters). --dry-run does not read a password."
    else
      prompt_master_name user
      hold_master_password
    fi
  fi

  local -a selected=() resolved=() skipped=()
  local app
  sbox_capture_lines selected choose_apps
  sbox_capture_lines resolved sbox_apps_resolve "${selected[@]+"${selected[@]}"}"
  for app in "${resolved[@]+"${resolved[@]}"}"; do
    if ! sbox_app_available "${app}"; then
      skipped+=("${app}")
    fi
  done
  if sbox_dry_run; then
    log "Install order:"
    for app in "${resolved[@]+"${resolved[@]}"}"; do
      log "  ${app}"
    done
  fi

  if [[ -n "${existing}" ]]; then
    log "Master user ${user} is already configured. Not creating it again."
  elif sbox_dry_run; then
    if sbox_noninteractive && getent passwd "${user}" >/dev/null 2>&1; then
      log "Would use the existing user ${user} as master user. --dry-run does not read a password."
    elif sbox_noninteractive; then
      log "Would create master user ${user}. --dry-run does not read a password."
    fi
  else
    create_master "${user}"
  fi
  if ! sbox_dry_run; then
    sbox_notes_begin "first install"
  fi

  # Link before the app scripts, so a later app failure still leaves `sbox`
  # usable. SBOX_SKIP_MISSING turns an app without an install script into a
  # skip; the explicit `sbox install` command does not set it.
  sbox_link_manager
  export SBOX_SKIP_MISSING=1
  sbox_install_apps "${selected[@]+"${selected[@]}"}"
  unset SBOX_SKIP_MISSING
  sbox_finish
  summary "${user}" "${skipped[@]+"${skipped[@]}"}"
  bash "${SBOX_ROOT}/scripts/sbox" list
  if [[ "${SBOX_START_TS:-}" =~ ^[0-9]+$ ]] && ! sbox_dry_run; then
    log "sbox-pack install: done in $(sbox_duration $(($(date +%s) - SBOX_START_TS)))."
  fi
  offer_reboot "${user}"
}

main "$@"
