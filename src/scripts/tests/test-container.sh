#!/usr/bin/env bash
# test-container.sh — run install.sh in throwaway debian:13 containers.
#
# Default (offline once the image is cached, a few seconds): dry runs of the
# interactive and the non-interactive path, and the refusals (another OS,
# another panel, a password in the answers file, --password-stdin without
# --answers, an unpinned tag install, stage 2 run directly), each with its
# exit status. Nothing is installed inside the container. This is the test
# that runs install.sh as root under set -e, the way a server runs it.
#
# --full: additionally one real non-interactive --local install with the
# password on stdin. It downloads packages from the Debian mirror and the
# eza/PowerShell repositories inside the container (a few minutes), then
# checks: the master user and its sudo group; sudo asks for its password and
# no NOPASSWD rule exists; the password works for the account but appears
# nowhere in the log, /etc/sbox-pack or /opt/sbox-pack; the parked copy under
# /run is gone; apt trusts the two extra repositories; `sbox list` works for
# a normal user; a second run only refreshes the scripts. Then a real
# WireGuard tunnel between two containers (skipped without the host's
# wireguard module).
#
# Only public files (what git would publish) are mounted, read-only.
# SBOX_TEST_IMAGE overrides the image (default debian:13).
#
# Exit codes: 0 ok, 1 a test failed, 2 usage, 77 skipped (no usable Docker).

set -Eeuo pipefail

script_path=$(readlink -f "${BASH_SOURCE[0]}")
# The repository's top (this file is src/scripts/tests/test-container.sh). The test
# mounts the public files as /src, src/ included; install.sh --local copies
# src/<path> to /opt/sbox-pack/<path>, as a release has it.
ROOT=$(cd "$(dirname "${script_path}")/../../.." && pwd)
IMAGE=${SBOX_TEST_IMAGE:-debian:13}

FULL=0
case "${1:-}" in
  "") ;;
  --full) FULL=1 ;;
  -h | --help)
    sed -n '2,26p' "${script_path}"
    exit 0
    ;;
  *)
    printf 'usage: test-container.sh [--full]\n' >&2
    exit 2
    ;;
esac

skip() {
  printf '  %s\n' "$*" >&2
  exit 77
}

command -v docker >/dev/null 2>&1 || skip "docker is not installed"
docker info >/dev/null 2>&1 || skip "the Docker daemon is not reachable"
if ! docker image inspect "${IMAGE}" >/dev/null 2>&1; then
  docker pull -q "${IMAGE}" >/dev/null 2>&1 || skip "cannot pull ${IMAGE}"
fi

work=$(mktemp -d)
trap 'rm -rf "${work}"' EXIT
src="${work}/src"
mkdir -p "${src}"
if command -v git >/dev/null 2>&1 && git -C "${ROOT}" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  (
    cd "${ROOT}"
    git ls-files -z --cached --others --exclude-standard |
      while IFS= read -r -d '' f; do
        [[ -f "${f}" ]] && printf '%s\0' "${f}"
      done |
      tar --null -T - -cf -
  ) | tar -xf - -C "${src}"
else
  tar -C "${ROOT}" --exclude=./.git --exclude=./private --exclude=./readme_bot.md -cf - . | tar -xf - -C "${src}"
fi
[[ ! -e "${src}/readme_bot.md" && ! -e "${src}/private" ]] || {
  printf 'FAIL: private files in the container copy\n' >&2
  exit 1
}

# NET_ADMIN applies to the container's own network namespace: nft there
# cannot touch this machine's firewall.
run_in_container() {
  docker run --rm -i --network "$1" --cap-add NET_ADMIN -v "${src}:/src:ro" "${IMAGE}" bash -s
}

# --- offline: dry runs and refusals -------------------------------------
run_in_container none <<'INNER'
set -u
fail() { printf 'FAIL: %s\n' "$*"; exit 1; }
ok() { printf 'ok: %s\n' "$*"; }
# run CMD...: status in $st, stdout in /tmp/out, stderr in /tmp/err
run() { "$@" >/tmp/out 2>/tmp/err; st=$?; }
order() { awk '/^Install order:$/ { f = 1; next } f && /^  / { print $1; next } f { exit }' /tmp/err | paste -sd ' '; }

run bash /src/install.sh --local --dry-run </dev/null
[ "$st" -eq 0 ] || { cat /tmp/err; fail "interactive dry run: status $st"; }
grep -q 'Would ask for the master user name' /tmp/err || fail "interactive dry run did not plan the master prompt"
[ "$(order)" = "base nginx nftables fail2ban docker rtorrent vsftpd wireguard dashboard openspeedtest cli-tools rclone sonarr prowlarr sabnzbd qbittorrent qui syncthing flaresolverr sftpgo filezilla jdownloader webircchat" ] || fail "default install order: $(order)"
grep -q 'master: (not configured)' /tmp/out || fail "sbox list did not run at the end"
grep -q 'Would ask: Reboot now' /tmp/err || fail "the dry run does not plan the reboot question"
ok "interactive dry run (webircchat on, nzbget, jellyfin and website off by default)"

printf '%s\n' 'SBOX_MASTER="seed"' 'SBOX_APPS="nginx sonarr"' >/tmp/answers
run bash /src/install.sh --local --dry-run --answers /tmp/answers </dev/null
[ "$st" -eq 0 ] || { cat /tmp/err; fail "non-interactive dry run: status $st"; }
grep -q 'Would create master user seed' /tmp/err || fail "non-interactive dry run did not plan user seed"
[ "$(order)" = "base nginx docker sonarr" ] || fail "non-interactive install order: $(order)"
ok "non-interactive dry run with quoted answers"

printf '%s\n' 'SBOX_MASTER="seed"' 'SBOX_APPS="nginx webircchat"' >/tmp/answers
run bash /src/install.sh --local --dry-run --answers /tmp/answers </dev/null
[ "$st" -eq 0 ] || { cat /tmp/err; fail "webircchat dry run: status $st"; }
[ "$(order)" = "base nginx docker webircchat" ] || fail "webircchat install order: $(order)"
ok "selecting webircchat pulls in Docker"

# An existing login user (the Debian installer always creates one) can be
# taken over; a system or nologin account cannot.
useradd --create-home --shell /bin/bash firstuser
useradd --create-home --shell /usr/sbin/nologin nologinuser
printf '%s\n' 'SBOX_MASTER=firstuser' 'SBOX_APPS=' >/tmp/adopt-answers
run bash /src/install.sh --local --dry-run --answers /tmp/adopt-answers </dev/null
[ "$st" -eq 0 ] && grep -q 'Would use the existing user firstuser' /tmp/err || { cat /tmp/err; fail "existing login user as master: status $st"; }
printf '%s\n' 'SBOX_MASTER=nologinuser' 'SBOX_APPS=' >/tmp/adopt-answers
run bash /src/install.sh --local --dry-run --answers /tmp/adopt-answers </dev/null
[ "$st" -eq 1 ] && grep -q 'has no login shell' /tmp/err || { cat /tmp/err; fail "nologin user as master: status $st"; }
printf '%s\n' 'SBOX_MASTER=daemon' 'SBOX_APPS=' >/tmp/adopt-answers
run bash /src/install.sh --local --dry-run --answers /tmp/adopt-answers </dev/null
[ "$st" -eq 1 ] || fail "system account as master: status $st"
userdel -r firstuser 2>/dev/null; userdel -r nologinuser 2>/dev/null
ok "existing login user offered as master; nologin and system accounts refused"

printf '%s\n' 'SBOX_MASTER=seed' 'SBOX_MASTER_PASSWORD=nope' >/tmp/bad-answers
run bash /src/install.sh --local --dry-run --answers /tmp/bad-answers
[ "$st" -eq 1 ] && grep -q 'must not contain SBOX_MASTER_PASSWORD' /tmp/err || fail "a password in the answers file: status $st"
run bash /src/install.sh --local --password-stdin </dev/null
[ "$st" -eq 2 ] || fail "--password-stdin without --answers: status $st"
# main's install.sh hands over to a release tag. Offline here, so it stops
# before anything is written (installing git, or asking the git server,
# fails); a branch name is refused before any download.
run bash /src/install.sh </dev/null
[ "$st" -eq 1 ] && grep -qE 'apt-get update failed|apt-get could not install git|git could not list the release tags' /tmp/err || { cat /tmp/err; fail "unpinned install offline: status $st"; }
[ ! -e /opt/sbox-pack ] && [ ! -e /var/cache/sbox-pack ] && [ ! -e /etc/sbox-pack ] || fail "unpinned install offline left files behind"
SBOX_REF=main run bash /src/install.sh </dev/null
[ "$st" -eq 1 ] && grep -q 'not a release tag' /tmp/err || { cat /tmp/err; fail "SBOX_REF=main: status $st"; }
SBOX_STAGE1=0 run bash /src/src/scripts/install-stage2.sh
[ "$st" -eq 2 ] || fail "stage 2 run directly: status $st"
ok "refusals: answers password, stdin without answers, unpinned install offline, branch ref, stage 2"

cp /etc/os-release /tmp/os-release.real
printf '%s\n' 'ID=ubuntu' 'VERSION_ID="24.04"' >/etc/os-release
run bash /src/install.sh --local --dry-run
cp /tmp/os-release.real /etc/os-release
[ "$st" -eq 1 ] && grep -q 'installs only on a fresh Debian 13' /tmp/err || fail "another OS: status $st"
mkdir /etc/swizzin
run bash /src/install.sh --local --dry-run
rmdir /etc/swizzin
[ "$st" -eq 1 ] && grep -q 'found an existing installer' /tmp/err || fail "another panel: status $st"
[ ! -e /opt/sbox-pack ] || fail "a refused run wrote /opt/sbox-pack"
ok "refusals: another OS, another panel; nothing written"
INNER

[[ "${FULL}" == 1 ]] || exit 0

# --- full: one real install -----------------------------------------------
printf 'full install in %s (downloads packages)\n' "${IMAGE}"
run_in_container bridge <<'INNER'
set -u
fail() { printf 'FAIL: %s\n' "$*"; exit 1; }
ok() { printf 'ok: %s\n' "$*"; }
# A container's /proc/meminfo shows the host's swap; ~/recommendations.txt
# must not depend on the machine that runs this test.
export SBOX_PROC_MEMINFO=/dev/null

# A random test password, only ever in this shell, a 0600 file and stdin.
pw=$(head -c 24 /dev/urandom | base64 | tr -d '/+=' | head -c 20)
umask 077
printf '%s\n' "${pw}" >/root/pw
umask 022
printf '%s\n' 'SBOX_MASTER=seed' 'SBOX_HOSTNAME=sbox.example.test' 'SBOX_APPS=nginx,nftables,fail2ban,docker,vsftpd,wireguard,cli-tools,rclone,openspeedtest,dashboard' 'SBOX_WG_ENDPOINT=198.51.100.7' 'SBOX_SSH_PORT=2222' 'SBOX_F2B_IGNORE=192.0.2.10 198.51.100.0/28' 'SBOX_TZ=Europe/Berlin' >/root/answers

bash /src/install.sh --local --answers /root/answers --password-stdin </root/pw >/tmp/out 2>/tmp/err
st=$?
[ "$st" -eq 0 ] || { tail -n 30 /tmp/err; fail "install: status $st"; }
grep -q 'Not rebooting (SBOX_REBOOT=yes' /tmp/err || fail "an unattended install without SBOX_REBOOT must not reboot"
grep -Eq '^sbox-pack install: done in [0-9]+ (s|min [0-9]{2} s|h [0-9]{2} min)\.$' /tmp/err || fail "no runtime line after the install"
ok "install finished (runtime shown; no reboot without SBOX_REBOOT=yes)"

[ "$(id -u seed)" = 1000 ] || fail "seed is not uid 1000"
id -nG seed | tr ' ' '\n' | grep -qx sudo || fail "seed is not in group sudo"
sudo -l -U seed | grep -q '(ALL : ALL) ALL' || fail "seed has no sudo rule"
if sudo -l -U seed | grep -q NOPASSWD; then fail "seed has a NOPASSWD rule"; fi
# The only NOPASSWD rule is the dashboard's (checked in detail below).
if grep -rls NOPASSWD /etc/sudoers /etc/sudoers.d | grep -vqx /etc/sudoers.d/sbox-dash; then fail "a NOPASSWD rule exists besides sbox-dash"; fi
hash=$(getent shadow seed | cut -d: -f2)
PW="${pw}" HASH="${hash}" perl -e 'exit(crypt($ENV{PW}, $ENV{HASH}) eq $ENV{HASH} ? 0 : 1)' || fail "the password does not work for seed"
ok "master user: uid 1000, sudo with password, password set"

if grep -rqsF -f /root/pw /var/log/sbox-pack /etc/sbox-pack /opt/sbox-pack /tmp/out /tmp/err; then fail "the password was written somewhere"; fi
if ls -d /run/sbox-pack-pw.* >/dev/null 2>&1; then fail "the parked password is still under /run"; fi
grep -qx 'SBOX_MASTER=seed' /etc/sbox-pack/sbox.conf || fail "sbox.conf has no master"
notes=/home/seed/install_log.txt
[ "$(stat -c '%a %U' $notes)" = "600 seed" ] || fail "notes file: $(stat -c '%a %U' $notes 2>&1)"
for want in '== .* · first install (local) ==' 'Web login (every app behind nginx): seed' 'dashboard app done: https://' 'Manage this machine with: sudo sbox'; do
  grep -q -- "$want" $notes || { cat $notes; fail "notes lack: $want"; }
done
if grep -qF -f /root/pw $notes; then fail "the password is in the notes"; fi
ok "notes: ~/install_log.txt (0600 seed) has the web login, app addresses and next steps, no password"
ok "password: nowhere in logs, config or tree; parked copy removed"

# Taking over an existing account, as with the Debian installer's first
# user: home and files stay, sudo with password, the new password works.
useradd --create-home --shell /bin/bash firstuser
printf 'mine\n' >/home/firstuser/keep
chown firstuser: /home/firstuser/keep
SBOX_CONF=/tmp/adopt.conf PW="${pw}" bash -c '
  set -Eeuo pipefail
  source /opt/sbox-pack/scripts/lib/common.sh
  pw=${PW}
  sbox_create_master_user firstuser pw
' >/tmp/adopt.out 2>&1 || { cat /tmp/adopt.out; fail "taking over firstuser"; }
grep -q 'Using the existing user firstuser' /tmp/adopt.out || fail "no notice when taking over firstuser"
id -nG firstuser | tr ' ' '\n' | grep -qx sudo || fail "firstuser is not in group sudo"
[ "$(cat /home/firstuser/keep)" = mine ] || fail "firstuser's files changed"
hash=$(getent shadow firstuser | cut -d: -f2)
PW="${pw}" HASH="${hash}" perl -e 'exit(crypt($ENV{PW}, $ENV{HASH}) eq $ENV{HASH} ? 0 : 1)' || fail "the master password does not work for firstuser"
grep -qx 'SBOX_MASTER=firstuser' /tmp/adopt.conf || fail "the conf has no master firstuser"
if grep -qF -f /root/pw /tmp/adopt.out /tmp/adopt.conf; then fail "the password was written while taking over firstuser"; fi
userdel -r firstuser 2>/dev/null
ok "existing login user taken over as master: files kept, sudo with password, password set"

[ "$(stat -c %a /opt/sbox-pack)" = 755 ] || fail "/opt/sbox-pack is $(stat -c %a /opt/sbox-pack)"
su seed -s /bin/bash -c 'sbox list' >/tmp/list 2>&1 || { cat /tmp/list; fail "sbox list as seed"; }
grep -q 'master: seed' /tmp/list || fail "sbox list does not show the master"
ok "sbox list works without sudo"

command -v whiptail >/dev/null && command -v sudo >/dev/null && command -v curl >/dev/null || fail "base tools missing"
apt-cache policy eza | grep -q 'deb.gierens.de' || fail "apt does not see the eza repository"
apt-cache policy powershell | grep -q 'packages.microsoft.com' || fail "apt does not see the PowerShell repository"
dpkg -s unattended-upgrades >/dev/null 2>&1 || fail "unattended-upgrades is not installed"
grep -q 'Unattended-Upgrade "1"' /etc/apt/apt.conf.d/20auto-upgrades || fail "20auto-upgrades not installed"
dpkg -s needrestart >/dev/null 2>&1 || fail "needrestart is not installed"
[ -f /etc/needrestart/conf.d/50-autorestart.conf ] || fail "50-autorestart.conf not installed"
# needrestart.conf evaluates conf.d/*.conf itself; our file must add to
# Debian's override_rc (docker stays excluded), not replace it.
perl -e 'our %nrconf; do "/etc/needrestart/needrestart.conf"; die "load: $@" if $@;
  exit(($nrconf{restart} eq "a" && $nrconf{kernelhints} == -1 && $nrconf{ucodehints} == -1
    && defined $nrconf{override_rc}{qr(^docker)} && $nrconf{override_rc}{qr(^docker)} == 0
    && defined $nrconf{override_rc}{qr(^containerd)} && $nrconf{override_rc}{qr(^containerd)} == 0
    && defined $nrconf{override_rc}{qr(^dbus)}) ? 0 : 1)' || fail "needrestart's settings with 50-autorestart.conf are wrong"
ok "bootstrap: base tools, eza and PowerShell sources trusted, unattended-upgrades, needrestart restarts daemons automatically"

# base app: no systemd here, so the SSH change must stay staged; Debian 13's
# own sshd then checks the rendered drop-in as it would be used.
[ -f /var/lib/sbox-pack/installed/base ] || fail "base is not marked installed"
[ "$(readlink /usr/local/sbin/sbox-alert)" = /opt/sbox-pack/scripts/sbox-alert ] && [ -x /usr/local/sbin/sbox-alert ] || fail "sbox-alert is not a link into /opt/sbox-pack: $(ls -l /usr/local/sbin/sbox-alert)"
if grep -q ' /usr/local/sbin/sbox-alert$' /var/lib/sbox-pack/files.sha256; then fail "the sbox-alert link is recorded as an installed file"; fi
[ -f /etc/systemd/system/sbox-health.timer ] && [ -f /etc/systemd/system/sbox-health.service ] || fail "health units missing"
grep -q -- '-M exec /usr/local/sbin/sbox-alert' /etc/smartd.conf || fail "smartd.conf not installed"
grep -q '^#DEVICESCAN -d removable -n standby -m root' /etc/smartd.conf || fail "smartd.conf lacks Debian's line, commented"
[ ! -e /etc/mdadm/mdadm.conf.d/sbox.conf ] || fail "mdadm config written without RAID arrays"
staged=/etc/sbox-pack/pending/sshd-10-sbox.conf
[ -f "$staged" ] || fail "the sshd drop-in was not staged"
[ ! -e /etc/ssh/sshd_config.d/10-sbox.conf ] || fail "the sshd drop-in was applied without systemd"
grep -q 'stays staged' /tmp/err || fail "no message about the staged SSH change"
cp "$staged" /etc/ssh/sshd_config.d/10-sbox.conf
printf '%s\n' 'PasswordAuthentication yes' 'PermitRootLogin yes' 'Port 22' >/etc/ssh/sshd_config.d/50-cloud-init.conf
sshd -t || fail "sshd rejects the rendered drop-in"
eff=$(sshd -T -C user=seed,host=localhost,addr=127.0.0.1)
for want in 'port 2222' 'allowusers seed' 'denygroups ftponly' 'permitrootlogin no' 'x11forwarding no'; do
  printf '%s\n' "$eff" | grep -qx "$want" || fail "sshd -T lacks '$want' (a 50-cloud-init.conf must not win)"
done
rm -f /etc/ssh/sshd_config.d/10-sbox.conf /etc/ssh/sshd_config.d/50-cloud-init.conf
grep -qx 'net.ipv4.tcp_congestion_control = bbr' /etc/sysctl.d/60-sbox-tcp-bbr.conf || fail "the BBR sysctl file is missing"
grep -qx 'net.core.default_qdisc = fq' /etc/sysctl.d/61-sbox-net-buffers.conf && grep -qx 'net.ipv4.tcp_rmem = 4096 131072 16777216' /etc/sysctl.d/61-sbox-net-buffers.conf &&
  grep -qx 'net.core.netdev_max_backlog = 16384' /etc/sysctl.d/61-sbox-net-buffers.conf &&
  ! grep -q '^net.ipv4.tcp_mem' /etc/sysctl.d/61-sbox-net-buffers.conf || fail "the socket buffer sysctl file"
grep -q 'TCP congestion control' /tmp/err || fail "no message about TCP congestion control"
grep -qx 'net.ipv4.ip_local_reserved_ports = 40000-40100,42181,50000-50020,51000' /etc/sysctl.d/62-sbox-reserved-ports.conf || fail "the reserved ports sysctl file"
grep -qx 'vm.swappiness = 0' /etc/sysctl.d/63-sbox-vm.conf && grep -qx 'vm.dirty_bytes = 268435456' /etc/sysctl.d/63-sbox-vm.conf || fail "the VM sysctl file"
cmp -s /opt/sbox-pack/udev/69-sbox-readahead.rules /etc/udev/rules.d/69-sbox-readahead.rules || fail "the read-ahead udev rule"
[ ! -e /home/seed/recommendations.txt ] || fail "a fresh install has ~/recommendations.txt: $(cat /home/seed/recommendations.txt)"
ok "base: alerts, smartd.conf, health units, BBR, socket buffer, reserved ports and VM sysctl files, read-ahead rule; SSH drop-in staged and valid for Debian's sshd, winning over 50-cloud-init.conf"

/opt/sbox-pack/scripts/sbox-health || fail "sbox-health failed"
python3 -c 'import json; d = json.load(open("/run/sbox-pack/health.json")); assert d["version"] == 1 and d["disks"], d' || fail "health.json is not a snapshot"
[ "$(stat -c %a /run/sbox-pack/health.json)" = 644 ] || fail "health.json is not 0644"
/usr/local/sbin/sbox-alert list >/dev/null || fail "sbox-alert list"
ok "sbox-health writes health.json and syncs alerts"

# nginx app: one site, self-signed placeholder, basic auth, deploy hook.
host=$(. /etc/sbox-pack/sbox.conf; printf '%s' "${SBOX_WEB_HOST:-${SBOX_HOSTNAME}}")
[ -f /var/lib/sbox-pack/installed/nginx ] || fail "nginx is not marked installed"
nginx -t 2>/dev/null || fail "nginx -t fails"
[ ! -e /etc/nginx/sites-enabled/default ] || fail "Debian's default site is still enabled"
[ -L /etc/nginx/sites-enabled/sbox.conf ] || fail "the sbox site is not enabled"
[ -s /run/nginx.pid ] && kill -0 "$(cat /run/nginx.pid)" 2>/dev/null || nginx || fail "nginx does not start"
code=$(curl -s -o /dev/null -w '%{http_code} %{redirect_url}' http://127.0.0.1/sonarr/)
[ "$code" = "301 https://127.0.0.1/sonarr/" ] || fail "port 80 does not redirect: $code"
printf 'tok123\n' >/var/www/acme/.well-known/acme-challenge/tok123 2>/dev/null || { mkdir -p /var/www/acme/.well-known/acme-challenge && printf 'tok123\n' >/var/www/acme/.well-known/acme-challenge/tok123; }
[ "$(curl -s http://127.0.0.1/.well-known/acme-challenge/tok123)" = tok123 ] || fail "the ACME challenge is not served on port 80"
[ "$(curl -sk -o /dev/null -w '%{http_code}' https://127.0.0.1/)" = 404 ] || fail "https / is not a 404"
openssl s_client -connect 127.0.0.1:443 -servername "$host" </dev/null 2>/dev/null | grep -q 'Protocol *: TLSv1.3' || fail "no TLS 1.3"
ok "nginx: redirect, ACME challenge, TLS 1.3 with the placeholder, nothing at /"

# Unclaimed paths return 404 by default (no /srv/www created); migration 0030
# removes an empty /srv/www and keeps a non-empty one untouched.
[ ! -e /srv/www ] || fail "/srv/www should not be created on a fresh install"
for p in / /missing /sub/ /.git/config /.env; do
  got=$(curl -sk -o /dev/null -w '%{http_code}' "https://127.0.0.1${p}")
  [ "$got" = 404 ] || fail "https ${p} is $got, not 404"
done
mkdir -p /srv/www
bash /src/src/scripts/migrations/0030-website-container.sh >/dev/null 2>&1 || fail "migration 0030 failed on empty /srv/www"
[ ! -e /srv/www ] || fail "migration 0030 did not remove empty /srv/www"
mkdir -p /srv/www && printf keep >/srv/www/index.html
bash /src/src/scripts/migrations/0030-website-container.sh >/dev/null 2>&1 || fail "migration 0030 failed on non-empty /srv/www"
[ "$(cat /srv/www/index.html)" = keep ] || fail "migration 0030 touched non-empty /srv/www"
rm -rf /srv/www
ok "root path: 404 by default, no /srv/www created; migration 0030 removes empty /srv/www and keeps non-empty"

ht=/etc/htpasswd.d/htpasswd.seed
[ "$(stat -c '%a %U %G' $ht)" = "640 root www-data" ] || fail "htpasswd is $(stat -c '%a %U %G' $ht)"
htpasswd -v -i "$ht" seed </root/pw >/dev/null 2>&1 || fail "the web password is not the login password"
if grep -qF -f /root/pw "$ht"; then fail "htpasswd holds the password in clear"; fi

# Authelia (bare-metal, installed by nginx): GPG key, config, users_database.yml,
# and live auth_request via nginx (no systemd in container, so start it directly).
gpg --show-keys --with-colons /etc/apt/keyrings/authelia.gpg 2>/dev/null | grep -q '^fpr:::::::::192085915BD608A458AC58DCE461FA1531286EEA:' || fail "authelia.gpg is not Authelia's security key"
[ "$(stat -c '%a %U %G' /etc/authelia/configuration.yml)" = "440 authelia authelia" ] || fail "authelia configuration.yml perms: $(stat -c '%a %U %G' /etc/authelia/configuration.yml)"
[ "$(stat -c '%a %U %G' /etc/authelia/users_database.yml)" = "640 authelia authelia" ] || fail "authelia users_database.yml perms: $(stat -c '%a %U %G' /etc/authelia/users_database.yml)"
[ "$(stat -c '%a %U %G' /etc/sbox-pack/authelia-secrets.conf)" = "600 root root" ] || fail "authelia-secrets.conf perms"
grep -qF "password: '\$argon2id\$" /etc/authelia/users_database.yml || fail "users_database.yml does not hold an Argon2id hash"
if grep -qF -f /root/pw /etc/authelia/users_database.yml /etc/authelia/configuration.yml /etc/sbox-pack/authelia-secrets.conf; then fail "master password in clear in Authelia files"; fi
sbox authelia check-config >/dev/null 2>&1 || fail "sbox authelia check-config"
sbox authelia status | grep -q 'Policy:.*one_factor' || fail "sbox authelia status: $(sbox authelia status)"
# Test CLI TOTP enrollment and totp-off before starting live 1FA tests.
SBOX_NONINTERACTIVE=1 sbox authelia totp --method cli --no-verify >/tmp/totp.out 2>&1 || { cat /tmp/totp.out; fail "sbox authelia totp"; }
grep -q 'Authenticator Key (Bitwarden TOTP secret):' /tmp/totp.out || fail "totp output lacked Base32 secret"
sbox authelia status | grep -q 'Policy:.*two_factor' && sbox authelia status | grep -q 'TOTP enrolled: yes' || fail "totp did not activate two_factor"
sbox authelia totp-off --yes >/tmp/totp-off.out 2>&1 || { cat /tmp/totp-off.out; fail "sbox authelia totp-off"; }
sbox authelia status | grep -q 'Policy:.*one_factor' && sbox authelia status | grep -q 'TOTP enrolled: no' || fail "totp-off did not restore one_factor"
rm -f /tmp/totp.out /tmp/totp-off.out

runuser -u authelia -- authelia --config /etc/authelia/configuration.yml >/tmp/authelia.log 2>&1 &
AUTHELIA_PID=$!
for i in $(seq 50); do curl -s -o /dev/null http://127.0.0.1:9091/authelia/api/health && break; sleep 0.2; done
curl -fsS http://127.0.0.1:9091/authelia/api/health >/dev/null || { cat /tmp/authelia.log; fail "authelia did not start"; }
acurl() { curl -sk --resolve "$host:443:127.0.0.1" "$@"; }

# A file, not `return 200`: return runs before auth_request and would bypass it.
mkdir -p /tmp/t && printf 'ok\n' >/tmp/t/index.html && chmod -R a+rX /tmp/t
printf '%s\n' 'location /t/ {' '    include snippets/auth.conf;' '    alias /tmp/t/;' '}' >/etc/nginx/apps/zz-test.conf
nginx -s reload && sleep 1
got=$(acurl -o /dev/null -w '%{http_code} %{redirect_url}' "https://$host/t/")
case "$got" in "302 https://$host/authelia/"*) ;; *) fail "authelia auth is not required (got: $got)" ;; esac
wrong=$(acurl -o /dev/null -w '%{http_code}' -X POST -H 'Content-Type: application/json' \
  -d '{"username":"seed","password":"wrong-password"}' "https://$host/authelia/api/firstfactor")
[ "$wrong" = 401 ] || fail "authelia accepted a wrong password (code $wrong)"
right=$(acurl -c /root/authelia.cookies -o /dev/null -w '%{http_code}' -X POST -H 'Content-Type: application/json' \
  -d "{\"username\":\"seed\",\"password\":\"$(cat /root/pw)\"}" "https://$host/authelia/api/firstfactor")
[ "$right" = 200 ] || fail "authelia refused the master login (code $right)"
[ "$(acurl -b /root/authelia.cookies "https://$host/t/")" = ok ] || fail "authenticated Authelia session refused on /t/"
rm -f /etc/nginx/apps/zz-test.conf; nginx -s reload
ok "authelia: bare-metal APT repo, Argon2id users_database.yml, TOTP cli/totp-off, live auth_request redirect & session cookie"

# Authelia as an OpenID Connect provider (SFTPGo's and qui's sign-in): the secrets and
# the signing key exist with the right modes, each client secret's digest is
# the one Authelia validates, the plain secrets are only in the secrets file,
# and the discovery document answers on the cookie host through nginx.
sec=/etc/sbox-pack/authelia-secrets.conf
for k in AUTHELIA_SESSION_SECRET AUTHELIA_STORAGE_KEY AUTHELIA_JWT_SECRET AUTHELIA_OIDC_HMAC_SECRET AUTHELIA_SFTPGO_CLIENT_SECRET AUTHELIA_SFTPGO_CLIENT_SECRET_HASH AUTHELIA_QUI_CLIENT_SECRET AUTHELIA_QUI_CLIENT_SECRET_HASH; do
  [ "$(grep -c "^$k=." $sec)" = 1 ] || fail "$sec: $k missing or twice"
done
[ "$(stat -c '%a %U %G' /etc/authelia/oidc-jwks.pem)" = "440 authelia authelia" ] || fail "oidc-jwks.pem perms: $(stat -c '%a %U %G' /etc/authelia/oidc-jwks.pem)"
openssl rsa -in /etc/authelia/oidc-jwks.pem -noout -check -text 2>/dev/null | grep -q 'Private-Key: (2048 bit' || fail "oidc-jwks.pem is not an RSA 2048 key"
for a in SFTPGO QUI; do
  cs=$(sed -n "s/^AUTHELIA_${a}_CLIENT_SECRET=//p" $sec)
  ch=$(sed -n "s/^AUTHELIA_${a}_CLIENT_SECRET_HASH=//p" $sec)
  case "$ch" in '$pbkdf2-sha512$310000$'*) ;; *) fail "$a client secret digest: $ch" ;; esac
  authelia crypto hash validate --password "$cs" "$ch" >/dev/null 2>&1 || fail "authelia does not validate the $a client secret digest"
  if grep -qF -e "$cs" /etc/authelia/configuration.yml; then fail "the plain $a client secret is in configuration.yml"; fi
  grep -qF -e "$ch" /etc/authelia/configuration.yml || fail "configuration.yml lacks the $a client secret digest"
done
[ "$(grep -c '^AUTHELIA_.*_CLIENT_SECRET=' $sec)" = 2 ] && [ -z "$(sed -n 's/^AUTHELIA_.*_CLIENT_SECRET=//p' $sec | sort | uniq -d)" ] || fail "SFTPGo and qui share a client secret"
runuser -u authelia -- authelia validate-config --config /etc/authelia/configuration.yml >/dev/null 2>&1 || fail "authelia validate-config with the OIDC block"
# Authelia's cookie host: the web host, with ".local" added to a name without a dot.
case "$host" in *.*) chost=$host ;; *) chost=$host.local ;; esac
ocurl() { curl -sk --resolve "$chost:443:127.0.0.1" "$@"; }
oidc=$(ocurl "https://$chost/authelia/.well-known/openid-configuration") || fail "OIDC discovery: curl"
python3 -I -c '
import json, sys
d = json.load(sys.stdin)
for k in ("issuer", "authorization_endpoint", "token_endpoint", "jwks_uri"):
    assert isinstance(d.get(k), str) and d[k].startswith("https://" + sys.argv[1] + "/authelia"), (k, d.get(k))
assert "code" in d["response_types_supported"] and "client_secret_basic" in d["token_endpoint_auth_methods_supported"]
assert "S256" in d["code_challenge_methods_supported"]  # qui uses PKCE only when this is offered
' "$chost" <<<"$oidc" || fail "OIDC discovery document: ${oidc:0:300}"
ocurl "https://$chost/authelia/jwks.json" | python3 -I -c 'import json, sys; k = json.load(sys.stdin)["keys"]; assert k and k[0]["kid"] == "sbox" and k[0]["alg"] == "RS256"' || fail "OIDC jwks.json"
# Authelia's policy switch also covers the OIDC clients' authorization_policy.
for a in sftpgo qui; do
  grep -A12 "client_id: \"$a\"" /etc/authelia/configuration.yml | grep -qx '        authorization_policy: "one_factor"' || fail "$a client policy is not one_factor"
done
grep -A12 'client_id: "qui"' /etc/authelia/configuration.yml | grep -qx "          - \"https://$chost/qui/api/auth/oidc/callback\"" || fail "qui client redirect URI"
ok "authelia OpenID Connect: secrets, signing key, digest validates, discovery + jwks"

# Migration 0035 on a server from before OpenID Connect: the old three
# secrets stay as they are, the new ones and the key are made, the config is
# rendered anew and valid. The files are put back afterwards, so the running
# Authelia and its sessions below are not disturbed.
cp -a $sec /root/sec.keep; cp -a /etc/authelia/oidc-jwks.pem /root/jwks.keep; cp -a /etc/authelia/configuration.yml /root/auconf.keep
old3=$(grep -E '^AUTHELIA_(SESSION_SECRET|STORAGE_KEY|JWT_SECRET)=' $sec)
sed -i -E '/^AUTHELIA_(OIDC|SFTPGO|QUI)/d' $sec; rm -f /etc/authelia/oidc-jwks.pem
bash /opt/sbox-pack/scripts/migrations/0035-sftpgo-oidc.sh >/tmp/mig35.out 2>&1 || { tail -n 20 /tmp/mig35.out; fail "migration 0035"; }
[ "$(grep -E '^AUTHELIA_(SESSION_SECRET|STORAGE_KEY|JWT_SECRET)=' $sec)" = "$old3" ] || fail "migration 0035 changed the old secrets"
[ "$(grep -c '^AUTHELIA_' $sec)" = 8 ] && [ "$(stat -c '%a' $sec)" = 600 ] && [ -f /etc/authelia/oidc-jwks.pem ] || fail "migration 0035: secrets/key not made"
runuser -u authelia -- authelia validate-config --config /etc/authelia/configuration.yml >/dev/null 2>&1 || fail "validate-config after migration 0035"
bash /opt/sbox-pack/scripts/migrations/0035-sftpgo-oidc.sh >/tmp/mig35.out 2>&1 || fail "migration 0035 again"
[ "$(grep -c '^AUTHELIA_' $sec)" = 8 ] || fail "migration 0035 is not idempotent"
cs2=$(sed -n 's/^AUTHELIA_SFTPGO_CLIENT_SECRET=//p' $sec)
bash /opt/sbox-pack/scripts/migrations/0035-sftpgo-oidc.sh >/dev/null 2>&1
[ "$(sed -n 's/^AUTHELIA_SFTPGO_CLIENT_SECRET=//p' $sec)" = "$cs2" ] || fail "migration 0035 replaced the client secret"
# Migration 0049 on a server with SFTPGo's client but not qui's (qui itself is
# not installed here; test-applogin.sh has it running): only qui's secret and
# digest are new, the config gets the client, a re-run changes no secret.
mig49() { bash /opt/sbox-pack/scripts/migrations/0049-qui-oidc.sh >/tmp/mig49.out 2>&1 || { tail -n 20 /tmp/mig49.out; fail "migration 0049"; }; }
sed -i '/^AUTHELIA_QUI/d' $sec
old6=$(cat $sec)
sed -i 's/client_id: "qui"/client_id: "gone"/' /etc/authelia/configuration.yml
mig49
[ "$(grep -v '^AUTHELIA_QUI' $sec)" = "$old6" ] && [ "$(grep -c '^AUTHELIA_QUI_CLIENT_SECRET\(_HASH\)\?=.' $sec)" = 2 ] && [ "$(stat -c '%a' $sec)" = 600 ] || fail "migration 0049: secrets"
grep -q 'client_id: "qui"' /etc/authelia/configuration.yml && runuser -u authelia -- authelia validate-config --config /etc/authelia/configuration.yml >/dev/null 2>&1 || fail "migration 0049: Authelia's configuration"
grep -q 'OpenID Connect client for qui (used when you install qui' /tmp/mig49.out || { cat /tmp/mig49.out; fail "migration 0049 without qui: no note"; }
[ ! -e /etc/nginx/apps/qui.conf ] || fail "migration 0049 installed qui.conf without qui"
sum49=$(sha256sum $sec); mig49
[ "$(sha256sum $sec)" = "$sum49" ] || fail "migration 0049 is not idempotent"
rm -f /tmp/mig49.out
install -m 0600 -o root -g root /root/sec.keep $sec; install -m 0440 -o authelia -g authelia /root/jwks.keep /etc/authelia/oidc-jwks.pem
install -m 0440 -o authelia -g authelia /root/auconf.keep /etc/authelia/configuration.yml
rm -f /root/sec.keep /root/jwks.keep /root/auconf.keep /tmp/mig35.out
ok "migration 0035: old secrets kept, OIDC secrets and key made once, config valid, idempotent; migration 0049: only qui's client added, idempotent"

# Migration 0050 on a server with Authelia's default buffers, then a secondary
# web hostname: Authelia's and nginx's own checks accept both configurations.
au=/etc/authelia/configuration.yml
avalid() { runuser -u authelia -- authelia validate-config --config $au >/dev/null 2>&1; }
buffers() { grep -qx '    read: 16384' $au && grep -qx '    write: 16384' $au; }
buffers || fail "configuration.yml lacks the 16384-byte buffers"
cp -a $au /root/auconf.keep
sed -i -E '/^  buffers:$/,+2d' $au
if buffers; then fail "test setup: the buffers are still there"; fi
bash /opt/sbox-pack/scripts/migrations/0050-authelia-buffers.sh </dev/null >/tmp/mig50.out 2>&1 || { tail -n 20 /tmp/mig50.out; fail "migration 0050"; }
buffers && avalid || fail "migration 0050 did not restore the buffers in a valid configuration"
sbox hostname alias cdn.example.com >/tmp/alias.out 2>&1 || { tail -n 20 /tmp/alias.out; fail "sbox hostname alias"; }
grep -qx '    - domain: "cdn.example.com"' $au && avalid || fail "authelia validate-config with a secondary web hostname"
grep -qx "    server_name $host cdn.example.com;" /etc/nginx/sites-available/sbox.conf && nginx -t 2>/dev/null || fail "nginx with a secondary web hostname"
grep -qx "allowed_hosts = \[\"$host\", \"cdn.example.com\"\]" /etc/sbox-dash/config.toml || fail "dashboard allowed_hosts with a secondary web hostname"
sbox hostname alias --clear >/tmp/alias.out 2>&1 || { tail -n 20 /tmp/alias.out; fail "sbox hostname alias --clear"; }
if grep -rqF cdn.example.com $au /etc/nginx/sites-available/sbox.conf /etc/sbox-dash/config.toml /etc/sbox-pack/sbox.conf; then fail "sbox hostname alias --clear left the name behind"; fi
avalid && nginx -t 2>/dev/null || fail "configurations after sbox hostname alias --clear"
cmp -s $au /root/auconf.keep || fail "configuration.yml after --clear differs from before the alias"
rm -f /root/auconf.keep /tmp/mig50.out /tmp/alias.out
ok "migration 0050: 16 KB Authelia buffers; secondary web hostname set and cleared, valid for Authelia and nginx"

# Every app location in the repo, loaded together (as with every app
# installed): nginx -t, then each one's auth as its comment states it.
# Nothing listens behind them, so a location without auth answers 502 (or its
# redirect), one with auth 302 to /authelia/.
mkdir -p /tmp/apps.bak && cp -a /etc/nginx/apps/. /tmp/apps.bak/
cp /src/src/nginx/apps/*.conf /etc/nginx/apps/
# The http-level maps and zones some locations use (rtorrent.conf's CSRF map).
cp /src/src/nginx/conf.d/*.conf /etc/nginx/conf.d/
nginx -t 2>/tmp/nginx-t || { cat /tmp/nginx-t; fail "nginx -t rejects the app locations"; }
nginx -s reload && sleep 1
for f in /src/src/nginx/apps/*.conf; do
  path=$(awk '$1 == "location" { print (($2 == "=" || $2 == "^~") ? $3 : $2); exit }' "$f")
  case "$path" in */) req="${path}x" ;; *) req="$path" ;; esac
  # A regex location names the request to try in a "# Test request:" line.
  t=$(awk '/^# Test request: / { print $4; exit }' "$f")
  [ -z "$t" ] || req=$t
  code=$(acurl -o /dev/null -w '%{http_code} %{redirect_url}' "https://$host${req}")
  want=$(awk '/^# Test answer: / { print $4; exit }' "$f")
  if [ -n "$want" ]; then
    [ "${code%% *}" = "$want" ] || fail "$(basename "$f"): $req answers $code, want $want"
  elif grep -Eqi '^#.*authenticated: yes' "$f"; then
    case "$code" in
      "302 https://$host/authelia/"*) ;;
      *) fail "$(basename "$f"): $req answers $code without a login, want 302 to /authelia/" ;;
    esac
  else
    case "$code" in
      "302 https://$host/authelia/"*) fail "$(basename "$f"): $req redirects to Authelia, but its comment says it has no auth" ;;
    esac
  fi
done
# A backend that echoes the Authorization header it gets: auth.conf must
# drop it, so no app sees any Authorization header.
python3 -c '
import http.server
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = ("auth=" + self.headers.get("Authorization", "")).encode()
        self.send_response(200); self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
    def log_message(self, *a): pass
http.server.HTTPServer(("127.0.0.1", 8989), H).serve_forever()' &
echo_pid=$!
sleep 1
got=$(acurl -b /root/authelia.cookies -H 'Authorization: Basic dGVzdDp0ZXN0' "https://$host/sonarr/")
kill "$echo_pid"
[ "$got" = "auth=" ] || fail "the backend got the Authorization header: $got"
# rtorrent.conf: behind Authelia (Authorization stripped), cross-site POSTs
# refused at nginx (the image switches ruTorrent's own CSRF check off).
python3 -c '
import http.server
class H(http.server.BaseHTTPRequestHandler):
    def reply(self):
        n = len(self.headers.get_all("Authorization") or [])
        body = f"count={n}".encode()
        self.send_response(200); self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
    do_GET = do_POST = reply
    def log_message(self, *a): pass
http.server.HTTPServer(("127.0.0.1", 8080), H).serve_forever()' &
echo_pid=$!
sleep 1
got=$(acurl -b /root/authelia.cookies -H 'Authorization: Basic dGVzdDp0ZXN0' "https://$host/rutorrent/")
[ "$got" = "count=0" ] || { kill "$echo_pid"; fail "rtorrent.conf: the container got: $got"; }
code=$(acurl -b /root/authelia.cookies -o /dev/null -w '%{http_code}' -H 'Origin: https://evil.example' --data x=1 "https://$host/rutorrent/x")
[ "$code" = 403 ] || { kill "$echo_pid"; fail "rtorrent.conf: a cross-site POST answered $code"; }
code=$(acurl -b /root/authelia.cookies -o /dev/null -w '%{http_code}' -H "Origin: https://$host" --data x=1 "https://$host/rutorrent/x")
[ "$code" = 200 ] || { kill "$echo_pid"; fail "rtorrent.conf: a same-site POST answered $code"; }
code=$(acurl -o /dev/null -w '%{http_code}' -H 'Origin: moz-extension://0b1c2d3e-4f50-6172-8394-a5b6c7d8e9f0' --data x=1 "https://$host/rutorrent/php/addtorrent.php")
[ "$code" = 302 ] || { kill "$echo_pid"; fail "rtorrent.conf: an unauthenticated POST answered $code, want 302"; }
code=$(acurl -b /root/authelia.cookies -o /dev/null -w '%{http_code}' -F torrent_file=@/etc/hostname "https://$host/rutorrent/php/addtorrent.php")
[ "$code" = 200 ] || { kill "$echo_pid"; fail "rtorrent.conf: a POST without Origin and Referer answered $code"; }
code=$(acurl -b /root/authelia.cookies -o /dev/null -w '%{http_code}' -H 'Origin: null' --data x=1 "https://$host/rutorrent/x")
[ "$code" = 403 ] || { kill "$echo_pid"; fail "rtorrent.conf: a POST with Origin null answered $code"; }
code=$(acurl -b /root/authelia.cookies -o /dev/null -w '%{http_code}' -H 'Origin: https://moz-extension.evil.example' --data x=1 "https://$host/rutorrent/x")
kill "$echo_pid"
[ "$code" = 403 ] || fail "rtorrent.conf: a look-alike Origin answered $code"
# SFTPGo: WebClient (sftpgo.conf) behind Authelia; static assets
# (sftpgo-static.conf) and public shares (sftpgo-shares.conf) bypass auth.
# Share directory listings (/dirs) and login (/login) are rate-limited; browse
# and direct file downloads (/browse) are unbuffered and not rate-limited.
# Write and Read/Write shares upload by POST, streamed without a size cap;
# /dirs and /login stay capped at 64 KB, PUT/PATCH/DELETE remain 403.
# No location may forward an Authorization header upstream.
python3 -c '
import http.server
class H(http.server.BaseHTTPRequestHandler):
    def reply(self):
        length = int(self.headers.get("Content-Length") or 0)
        if length: self.rfile.read(length)
        body = (self.command + " auth=" + self.headers.get("Authorization", "")).encode()
        self.send_response(200); self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
    do_GET = do_HEAD = do_POST = do_PUT = do_PATCH = do_DELETE = reply
    def log_message(self, *a): pass
http.server.ThreadingHTTPServer(("127.0.0.1", 8089), H).serve_forever()' &
echo_pid=$!
sleep 1
sgfail() { kill "$echo_pid"; fail "$@"; }
sg="https://$host/sftpgo"
for p in / /web/client/login /web/client/files /web/client/shares /web/admin/login /web/client/pubshares; do
  code=$(acurl -o /dev/null -w '%{http_code}' "${sg}${p}")
  [ "$code" = 302 ] || sgfail "sftpgo: ${p} answers ${code} without Authelia login, want 302"
done
[ "$(acurl -b /root/authelia.cookies -H 'Authorization: Basic dGVzdDp0ZXN0' "${sg}/web/client/files")" = "GET auth=" ] || sgfail "sftpgo: WebClient with Authelia session"
for p in /static/favicon.png /web/client/pubshares/abc123/browse /web/client/pubshares/abc123/dirs "/web/client/pubshares/abc123/browse?path=%2Fclip.mkv"; do
  got=$(acurl "${sg}${p}")
  [ "$got" = "GET auth=" ] || sgfail "sftpgo: ${p} without a login: ${got}"
  got=$(acurl -H 'Authorization: Basic dGVzdDp0ZXN0' "${sg}${p}")
  [ "$got" = "GET auth=" ] || sgfail "sftpgo: ${p} passed the Authorization header on: ${got}"
done
[ "$(acurl -X POST --data 'password=x' "${sg}/web/client/pubshares/abc123/login")" = "POST auth=" ] || sgfail "sftpgo: password unlock POST on share"
head -c 100000 /dev/zero >/tmp/sgbig
[ "$(acurl -X POST --data-binary @/tmp/sgbig "${sg}/web/client/pubshares/abc123")" = "POST auth=" ] || sgfail "sftpgo: 100 KB upload POST on a share"
code=$(acurl -o /dev/null -w '%{http_code}' -X POST --data-binary @/tmp/sgbig "${sg}/web/client/pubshares/abc123/login")
[ "$code" = 413 ] || sgfail "sftpgo: 100 KB POST on /login answers ${code}, want 413"
rm -f /tmp/sgbig
for m in PUT PATCH DELETE; do
  for p in /web/client/pubshares/abc123/browse /web/client/pubshares/abc123/dirs /static/favicon.png; do
    code=$(acurl -o /dev/null -w '%{http_code}' -X "$m" --data x "${sg}${p}")
    [ "$code" = 403 ] || sgfail "sftpgo: ${m} ${p} answers ${code}, want 403"
  done
done
code=$(acurl -o /dev/null -w '%{http_code}' -X POST --data x "${sg}/static/favicon.png")
[ "$code" = 403 ] || sgfail "sftpgo: POST /static/favicon.png answers ${code}, want 403"
# Share directory listings are rate-limited; direct file downloads are not.
codes=$(seq 120 | xargs -P 50 -I{} curl -sk --resolve "$host:443:127.0.0.1" -o /dev/null -w '%{http_code}\n' "${sg}/web/client/pubshares/abc123/dirs" | sort | uniq -c | tr -s ' \n' ' ')
case "$codes" in *" 429"*) ;; *) sgfail "sftpgo: share listings are not rate-limited ($codes)" ;; esac
codes=$(seq 120 | xargs -P 50 -I{} curl -sk --resolve "$host:443:127.0.0.1" -o /dev/null -w '%{http_code}\n' "${sg}/web/client/pubshares/abc123/browse?path=%2Fclip.mkv" | sort | uniq -c | tr -s ' \n' ' ')
[ "$codes" = " 120 200 " ] || sgfail "sftpgo: share file downloads are rate-limited ($codes)"
kill "$echo_pid"
sgloc=$(nginx -T 2>/dev/null | awk '/location \/sftpgo\/web\/client\/pubshares\/ \{/,/^    }/')
grep -q 'proxy_buffering off;' <<<"${sgloc}" || fail "sftpgo: share downloads are buffered"
grep -q 'proxy_request_buffering off;' <<<"${sgloc}" || fail "sftpgo: share uploads are buffered"

# sabnzbd.conf: SABnzbd builds some links from Host 127.0.0.1:65080
# (the wizard's last link); nginx turns them, and such redirects, into /.
python3 -c '
import http.server
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path.endswith("/go"):
            self.send_response(302); self.send_header("Location", "http://127.0.0.1:65080/sabnzbd/"); self.send_header("Content-Length", "0"); self.end_headers(); return
        body = b"<a href=\"http://127.0.0.1:65080/sabnzbd\">go</a> <a href=\"http://127.0.0.1:65080/sabnzbd/config/folders\">f</a>"
        self.send_response(200); self.send_header("Content-Type", "text/html"); self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
    def log_message(self, *a): pass
http.server.HTTPServer(("127.0.0.1", 65080), H).serve_forever()' &
echo_pid=$!
sleep 1
page=$(acurl -b /root/authelia.cookies "https://$host/sabnzbd/wizard/two")
loc=$(acurl -b /root/authelia.cookies -o /dev/null -w '%{redirect_url}' "https://$host/sabnzbd/go")
kill "$echo_pid"
[ "$page" = '<a href="/sabnzbd">go</a> <a href="/sabnzbd/config/folders">f</a>' ] || fail "sabnzbd.conf did not rewrite the links: $page"
[ "$loc" = "https://$host/sabnzbd/" ] || fail "sabnzbd.conf did not rewrite the redirect: $loc"
# nginx/templates/sabnzbd-5.2.conf, installed as sabnzbd.conf for SABnzbd
# 5.2.0+: Starlette's redirects and links say https://127.0.0.1:65080/ (307
# for the missing trailing slash); nginx turns http and https ones into /,
# and drops a Forwarded header (5.2.0 answers 403 to one).
cp /src/src/nginx/templates/sabnzbd-5.2.conf /etc/nginx/apps/sabnzbd.conf
nginx -t 2>/tmp/nginx-t || { cat /tmp/nginx-t; fail "nginx -t rejects nginx/templates/sabnzbd-5.2.conf"; }
nginx -s reload && sleep 1
python3 -c '
import http.server
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == "/sabnzbd":
            self.send_response(307); self.send_header("Location", "https://127.0.0.1:65080/sabnzbd/"); self.send_header("Content-Length", "0"); self.end_headers(); return
        if self.path.endswith("/go"):
            self.send_response(302); self.send_header("Location", "http://127.0.0.1:65080/sabnzbd/"); self.send_header("Content-Length", "0"); self.end_headers(); return
        if self.path.endswith("/fwd"):
            body = ("fwd=" + self.headers.get("Forwarded", "") + " xff=" + self.headers.get("X-Forwarded-For", "")).encode()
            self.send_response(200); self.send_header("Content-Type", "text/plain"); self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body); return
        body = b"<a href=\"https://127.0.0.1:65080/sabnzbd/\">go</a> <a href=\"http://127.0.0.1:65080/sabnzbd/config/folders\">f</a>"
        self.send_response(200); self.send_header("Content-Type", "text/html"); self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
    def log_message(self, *a): pass
http.server.HTTPServer(("127.0.0.1", 65080), H).serve_forever()' &
echo_pid=$!
sleep 1
page=$(acurl -b /root/authelia.cookies "https://$host/sabnzbd/wizard/two")
slash=$(acurl -b /root/authelia.cookies -o /dev/null -w '%{http_code} %{redirect_url}' "https://$host/sabnzbd")
loc=$(acurl -b /root/authelia.cookies -o /dev/null -w '%{redirect_url}' "https://$host/sabnzbd/go")
fwd=$(acurl -b /root/authelia.cookies -H 'Forwarded: for="8.8.8.8"' -H 'X-Forwarded-For: 8.8.8.8' "https://$host/sabnzbd/fwd")
kill "$echo_pid"
[ "$page" = '<a href="/sabnzbd/">go</a> <a href="/sabnzbd/config/folders">f</a>' ] || fail "sabnzbd-5.2.conf did not rewrite the links: $page"
[ "$slash" = "307 https://$host/sabnzbd/" ] || fail "sabnzbd-5.2.conf did not rewrite the https redirect: $slash"
[ "$loc" = "https://$host/sabnzbd/" ] || fail "sabnzbd-5.2.conf did not rewrite the http redirect: $loc"
[ "$fwd" = "fwd= xff=" ] || fail "sabnzbd-5.2.conf passed a Forwarded or X-Forwarded-For header on: $fwd"
# nzbget.conf: NZBGet serves only at /, so nginx strips /nzbget/; the
# page's relative paths need the trailing slash, which the redirect adds.
python3 -c '
import http.server
class H(http.server.BaseHTTPRequestHandler):
    def reply(self):
        n = int(self.headers.get("Content-Length") or 0)
        self.rfile.read(n)
        body = (self.command + " " + self.path + " auth=" + self.headers.get("Authorization", "") + " len=" + str(n)).encode()
        self.send_response(200); self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
    do_GET = do_POST = reply
    def log_message(self, *a): pass
http.server.HTTPServer(("127.0.0.1", 6789), H).serve_forever()' &
echo_pid=$!
sleep 1
head -c 3000000 /dev/zero >/tmp/nzbbig
slash=$(acurl -o /dev/null -w '%{http_code} %{redirect_url}' "https://$host/nzbget")
anon=$(acurl -o /dev/null -w '%{http_code} %{redirect_url}' "https://$host/nzbget/jsonrpc/version")
root=$(acurl -b /root/authelia.cookies -H 'Authorization: Basic dGVzdDp0ZXN0' "https://$host/nzbget/")
sub=$(acurl -b /root/authelia.cookies "https://$host/nzbget/jsonrpc/history?hidden=1")
up=$(acurl -b /root/authelia.cookies --data-binary @/tmp/nzbbig "https://$host/nzbget/jsonrpc")
# The app's own limit still holds (only the header says how big it is), and
# a big upload without a login is sent to it.
over=$(acurl --http1.1 -b /root/authelia.cookies -o /dev/null -w '%{http_code}' -H 'Content-Length: 104857601' --data x "https://$host/nzbget/jsonrpc")
anonup=$(acurl -o /dev/null -w '%{http_code}' --data-binary @/tmp/nzbbig "https://$host/nzbget/jsonrpc")
kill "$echo_pid"; rm -f /tmp/nzbbig
[ "$slash" = "301 https://$host/nzbget/" ] || fail "nzbget-redirect.conf: /nzbget answers $slash"
case "$anon" in "302 https://$host/authelia/"*) ;; *) fail "nzbget.conf: no login asked: $anon" ;; esac
[ "$root" = "GET / auth= len=0" ] || fail "nzbget.conf: /nzbget/ reaches NZBGet as: $root"
[ "$sub" = "GET /jsonrpc/history?hidden=1 auth= len=0" ] || fail "nzbget.conf: a sub-path reaches NZBGet as: $sub"
[ "$up" = "POST /jsonrpc auth= len=3000000" ] || { tail -n 5 /var/log/nginx/error.log; fail "nzbget.conf: a 3 MB .nzb upload answered: $up"; }
[ "$over" = 413 ] || fail "nzbget.conf: more than 100 MB answers $over, want 413"
[ "$anonup" = 302 ] || fail "nzbget.conf: a 3 MB upload without a login answers $anonup, want 302"
rm -f /etc/nginx/apps/*.conf; cp -a /tmp/apps.bak/. /etc/nginx/apps/; nginx -s reload
ok "app locations: nginx -t with all of them, Authelia auth as each file states, no Authorization header upstream (rutorrent: cross-site POST refused; sabnzbd: internal links rewritten to /, 5.2 template also https ones, Forwarded dropped; nzbget: /nzbget to /nzbget/, prefix stripped; sftpgo: WebClient behind Authelia, shares public (POST uploads streamed, PUT/PATCH/DELETE refused), share listings rate-limited, downloads not)"
# Migration 0048 on a server with the snippet from before it.
al=/etc/nginx/snippets/authelia-location.conf
sed -i '/client_max_body_size/d' $al
bash /opt/sbox-pack/scripts/migrations/0048-authelia-upload-size.sh </dev/null >/tmp/mig48.out 2>&1 || { cat /tmp/mig48.out; fail "migration 0048"; }
cmp -s /opt/sbox-pack/nginx/snippets/authelia-location.conf $al && nginx -t 2>/dev/null || fail "migration 0048 did not install the current authelia-location.conf"
ok "nzbget: a 3 MB upload passes the Authelia check, its own 100 MB limit holds; migration 0048 brings that to an older server"

lin=/tmp/live/host.example.com; mkdir -p "$lin"
# Signed by a throwaway CA, like a real Let's Encrypt certificate (subject !=
# issuer), so sbox-health treats it as one and not as a placeholder.
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 2 -subj "/CN=Test CA" \
  -keyout /tmp/live/ca.key -out /tmp/live/ca.pem >/dev/null 2>&1
openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -subj /CN=host.example.com \
  -keyout "$lin/privkey.pem" -out /tmp/live/host.csr >/dev/null 2>&1
openssl x509 -req -in /tmp/live/host.csr -CA /tmp/live/ca.pem -CAkey /tmp/live/ca.key -CAcreateserial -days 80 \
  -out "$lin/fullchain.pem" >/dev/null 2>&1 || fail "could not sign the test certificate"
[ ! -e /etc/letsencrypt/renewal-hooks/deploy/sbox-deploy ] || fail "the deploy hook was installed although Let's Encrypt did not run"
RENEWED_LINEAGE=$lin RENEWED_DOMAINS="host.example.com www.host.example.com" /opt/sbox-pack/letsencrypt/sbox-deploy >/dev/null || fail "the deploy hook failed"
cmp -s "$lin/fullchain.pem" /etc/nginx/ssl/host.example.com/fullchain.pem || fail "the hook did not copy fullchain.pem"
[ "$(stat -c %a /etc/nginx/ssl/host.example.com/key.pem)" = 600 ] || fail "the key copy is not 0600"
python3 -c 'import json; d = json.load(open("/run/sbox-pack/cert.json")); assert d["host"] == "host.example.com" and d["not_after"].endswith("Z"), d' || fail "cert.json"
/opt/sbox-pack/scripts/sbox-health || fail "sbox-health with certificates"
python3 - "$host" <<'PYEOF' || fail "health.json certs"
import json, sys
health = json.load(open("/run/sbox-pack/health.json"))
# The dashboard's header shows "host": the site's name, not a reverse-DNS name.
assert health["host"] == health["web_host"] == sys.argv[1], (health["host"], health["web_host"])
certs = {c["host"]: c for c in health["certs"]}
assert certs[sys.argv[1]]["self_signed"], certs
assert 75 <= certs["host.example.com"]["days_left"] <= 80, certs
assert not certs["host.example.com"]["self_signed"] and certs["host.example.com"]["lifetime_days"] == 80, certs
PYEOF
/opt/sbox-pack/letsencrypt/sbox-le-install.sh --status >/dev/null || fail "sbox-le-install.sh --status"
ok "deploy hook: copies, 0600 key, cert.json; health sees both certificates and names the web host; le --status"

# Placeholders left behind by a host name switch (migration 0011, and the LE
# installer after its switch): an unused self-signed folder goes; the web
# host's placeholder, a self-signed folder a config file names, and a
# CA-signed copy stay. Only the web host's placeholder raises an alert.
bash -c 'source /opt/sbox-pack/scripts/lib/common.sh; sbox_nginx_selfsigned old.example.com; sbox_nginx_selfsigned kept.example.com' >/dev/null
printf '%s\n' '# ssl_certificate /etc/nginx/ssl/kept.example.com/fullchain.pem;' >/etc/nginx/apps/my-kept.conf
/opt/sbox-pack/scripts/sbox-health || fail "sbox-health with a leftover placeholder"
bash /src/src/scripts/migrations/0011-drop-old-placeholders.sh >/dev/null || fail "migration 0011 failed"
[ ! -e /etc/nginx/ssl/old.example.com ] || fail "the unused placeholder was not removed"
for d in "$host" kept.example.com host.example.com; do
  [ -s "/etc/nginx/ssl/$d/fullchain.pem" ] || fail "migration 0011 removed /etc/nginx/ssl/$d"
done
bash /src/src/scripts/migrations/0011-drop-old-placeholders.sh >/dev/null || fail "migration 0011 is not idempotent"
/opt/sbox-pack/scripts/sbox-health || fail "sbox-health after migration 0011"
python3 - "$host" <<'PYEOF' || fail "certificate alerts"
import json, sys
alerts = {a["id"]: a for a in json.load(open("/var/lib/sbox-pack/alerts.json"))["alerts"]}
web = f"health:cert-selfsigned:{sys.argv[1]}"
assert web in alerts and not alerts[web]["resolved"], alerts
for other in ("old.example.com", "kept.example.com"):
    assert f"health:cert-selfsigned:{other}" not in alerts, f"{other}: a self-signed certificate other than the web host's raised an alert"
assert not any(k.startswith(("health:cert-renewal:host.example.com", "health:cert-expiry:host.example.com")) for k in alerts), alerts
PYEOF
rm -f /etc/nginx/apps/my-kept.conf; rm -rf /etc/nginx/ssl/kept.example.com
ok "old placeholders: an unused self-signed one removed; the web host's, one a config names, and a CA-signed copy kept; self-signed alert only for the web host"

# Disk space alert levels: /etc/sbox-pack/alerts.conf from the base app, read
# by sbox-health every run; levels per filesystem in health.json for the
# dashboard's bars; a value it cannot read is an alert of its own.
grep -qx 'DISK_WARN_FREE=10%' /etc/sbox-pack/alerts.conf || fail "alerts.conf was not installed with the defaults"
cp /etc/sbox-pack/alerts.conf /tmp/alerts.conf.orig
# The container's / is an overlay, which sbox-health skips: a /proc with a
# block device mounted on / makes it count / (statvfs reads the real one).
mkdir -p /tmp/fakeproc && echo '/dev/sdz1 / ext4 rw,relatime 0 0' >/tmp/fakeproc/mounts && : >/tmp/fakeproc/mdstat
printf 'DISK_WARN_FREE=999TiB\nDISK_CRITICAL_FREE=off\n' >/etc/sbox-pack/alerts.conf
SBOX_PROC=/tmp/fakeproc /opt/sbox-pack/scripts/sbox-health || fail "sbox-health with an amount in alerts.conf"
python3 - <<'PYEOF' || fail "disk alert from alerts.conf"
import json
h = json.load(open("/run/sbox-pack/health.json"))
root = [d for d in h["disks"] if d["mount"] == "/"][0]
assert root["level"] == "warning" and h["disk_alerts"]["warning"]["value"] == "999TiB", (root, h["disk_alerts"])
alerts = {a["id"]: a for a in json.load(open("/var/lib/sbox-pack/alerts.json"))["alerts"]}
a = alerts["health:disk-full:/"]
assert not a["resolved"] and "below DISK_WARN_FREE=999TiB in /etc/sbox-pack/alerts.conf" in a["message"], a
PYEOF
printf 'DISK_WARN_FREE=a lot\n' >/etc/sbox-pack/alerts.conf
SBOX_PROC=/tmp/fakeproc /opt/sbox-pack/scripts/sbox-health || fail "sbox-health with a bad value in alerts.conf"
python3 - <<'PYEOF' || fail "alerts.conf error alert"
import json
alerts = {a["id"]: a for a in json.load(open("/var/lib/sbox-pack/alerts.json"))["alerts"]}
assert alerts["health:disk-full:/"]["resolved"], alerts["health:disk-full:/"]
assert not alerts["health:alerts-conf"]["resolved"] and "using 10%" in alerts["health:alerts-conf"]["message"], alerts
PYEOF
echo 'DISK_WARN_FREE=1MiB' >/etc/sbox-pack/alerts.conf
bash /src/src/scripts/migrations/0019-alerts-conf.sh >/dev/null || fail "migration 0019 failed"
grep -qx 'DISK_WARN_FREE=1MiB' /etc/sbox-pack/alerts.conf || fail "migration 0019 overwrote the user's alerts.conf"
rm /etc/sbox-pack/alerts.conf
bash /src/src/scripts/migrations/0019-alerts-conf.sh >/dev/null || fail "migration 0019 failed without a file"
cmp -s /tmp/alerts.conf.orig /etc/sbox-pack/alerts.conf || fail "migration 0019 did not install the template"
/opt/sbox-pack/scripts/sbox-health || fail "sbox-health after restoring alerts.conf"
rm -rf /tmp/fakeproc /tmp/alerts.conf.orig
ok "disk alerts: alerts.conf installed, an amount raises the warning, a bad value its own alert, migration 0019 keeps the user's file"

# nftables app: no systemd, so the rules stay staged; load them by hand with
# the real nft next to a table that stands in for Docker's.
[ -f /var/lib/sbox-pack/installed/nftables ] || fail "nftables is not marked installed"
fw=/etc/sbox-pack/pending/nftables.conf
[ -f "$fw" ] || fail "the firewall rules were not staged"
grep -q 'stay staged' /tmp/err || fail "no message about the staged firewall"
grep -Eq '^[[:space:]]*flush[[:space:]]+ruleset' /etc/nftables.conf || fail "Debian's nftables.conf changed although nothing was loaded"
nft add table ip filter && nft add chain ip filter DOCKER-USER
nft -f "$fw" && nft -f "$fw" || fail "the staged rules do not load (twice)"
rules=$(nft list chain inet sbox input)
printf '%s\n' "$rules" | grep -q 'policy drop' || fail "input policy is not drop"
printf '%s\n' "$rules" | grep -Eq 'tcp dport \{ (21-22|21), 80, 443, 2222, 40000-40100 \} accept' || fail "ports: $(printf '%s\n' "$rules" | grep dport)"
printf '%s\n' "$rules" | grep -Eq 'udp dport (\{ )?51000( \})? accept' || fail "udp ports: $(printf '%s\n' "$rules" | grep 'udp dport')"
fwd=$(nft list chain inet sbox forward) || fail "no forward chain (wireguard fragment not included)"
printf '%s\n' "$fwd" | grep -q 'policy drop' || fail "forward policy is not drop"
printf '%s\n' "$fwd" | grep -q 'iifname "wg1000" oifname "eth0" ip saddr 10.100.0.0/24 accept' || fail "forward: no wg1000 -> eth0 rule"
nft list chain inet sbox postrouting | grep -q 'ip saddr 10.100.0.0/24 oifname "eth0" masquerade' || fail "no masquerade for the WireGuard subnet"
grep -q '^# Fragments: wireguard.nft [0-9a-f]\{16\}$' "$fw" || fail "the staged rules do not name the fragment"
nft list table ip filter >/dev/null || fail "loading our rules removed the Docker stand-in table"
$(awk -F= '$1 == "ExecStop" && $2 != "" { print $2 }' /src/src/nftables/nftables.service.d-sbox.conf | sed 's/^-//')
nft list table ip filter >/dev/null || fail "the unit's ExecStop removed the Docker stand-in table"
if nft list table inet sbox >/dev/null 2>&1; then fail "ExecStop left our table"; fi
/opt/sbox-pack/nftables/sbox-nft-apply --show | grep -q 'policy drop' || fail "sbox-nft-apply --show"
ok "nftables: rules staged, load twice with the real nft, drop policy, 80/443/SSH/FTP/WireGuard open, WireGuard forward (drop policy) and NAT, Docker's table survives load and stop"

# fail2ban app: config test, our jails on, filters against their sample logs.
[ -f /var/lib/sbox-pack/installed/fail2ban ] || fail "fail2ban is not marked installed"
[ "$(readlink /usr/local/sbin/sbox-f2b-ignore)" = /opt/sbox-pack/scripts/sbox-f2b-ignore ] || fail "sbox-f2b-ignore is not a link into /opt/sbox-pack: $(ls -l /usr/local/sbin/sbox-f2b-ignore)"
# Migration 0024 on a server from before v0.1.24: both were copies (recorded
# in files.sha256); an edited copy is saved to ~/backup before the link.
for t in sbox-alert sbox-f2b-ignore; do
  rm /usr/local/sbin/$t
  install -m 0755 /opt/sbox-pack/scripts/$t /usr/local/sbin/$t
  bash -c "source /opt/sbox-pack/scripts/lib/common.sh; sbox_file_record /usr/local/sbin/$t"
done
printf '# my edit\n' >>/usr/local/sbin/sbox-alert
bash /src/src/scripts/migrations/0024-tools-as-links.sh >/tmp/m24.out 2>&1 || { cat /tmp/m24.out; fail "migration 0024"; }
for t in sbox-alert sbox-f2b-ignore; do
  [ "$(readlink /usr/local/sbin/$t)" = /opt/sbox-pack/scripts/$t ] || { cat /tmp/m24.out; fail "migration 0024: $t is not a link"; }
  if grep -q " /usr/local/sbin/$t\$" /var/lib/sbox-pack/files.sha256; then fail "migration 0024: $t still recorded"; fi
done
ls /home/seed/backup/*/usr/local/sbin/sbox-alert >/dev/null 2>&1 || { cat /tmp/m24.out; fail "migration 0024: the edited sbox-alert copy was not saved"; }
/usr/local/sbin/sbox-alert list >/dev/null && /usr/local/sbin/sbox-f2b-ignore list >/dev/null || fail "the linked tools do not run"
bash /src/src/scripts/migrations/0024-tools-as-links.sh >/tmp/m24.out 2>&1 && [ "$(grep -c '^Unchanged: /usr/local/sbin/' /tmp/m24.out)" = 2 ] || { cat /tmp/m24.out; fail "migration 0024 re-run"; }
fail2ban-client -t >/dev/null 2>&1 || fail "fail2ban-client -t rejects the config"
grep -qx 'port = 22,2222' /etc/fail2ban/jail.d/sbox.local || fail "sshd jail ports: $(grep '^port' /etc/fail2ban/jail.d/sbox.local | head -1)"
[ "$(grep -c '^enabled = true' /etc/fail2ban/jail.d/sbox.local)" = 11 ] || fail "expected 11 jails on (sshd, authelia, 6 nginx, vsftpd, recidive, sbox-blacklist): $(grep -c '^enabled = true' /etc/fail2ban/jail.d/sbox.local)"
[ -f /etc/fail2ban/filter.d/sbox-blacklist.conf ] && [ -f /etc/fail2ban/action.d/sbox-blacklist.conf ] || fail "the sbox-blacklist filter/action are not installed"
grep -qx 'banaction = sbox-blacklist' /etc/fail2ban/jail.d/sbox.local || fail "the sbox-blacklist jail has no banaction"
[ "$(awk '/^\[vsftpd\]/ { f = 1 } f && /^enabled/ { print; exit }' /etc/fail2ban/jail.d/sbox.local)" = "enabled = true" ] || fail "vsftpd jail off although vsftpd is installed"
grep -qx 'ignoreip = 127.0.0.1/8 ::1 10.100.0.0/24 192.0.2.10 198.51.100.0/28' /etc/fail2ban/jail.d/00-ignoreip.local || fail "ignore list: $(grep ignoreip /etc/fail2ban/jail.d/00-ignoreip.local)"
for f in authelia nginx-sbox-probe nginx-sbox-applogin; do
  for kind in match nomatch; do
    log=/src/src/fail2ban/tests/$f.$kind.log
    total=$(grep -c . "$log")
    hit=$(fail2ban-regex "$log" "/etc/fail2ban/filter.d/$f.conf" 2>/dev/null | awk '/^Lines:/ { for (i = 2; i <= NF; i++) if ($i ~ /^matched/) print $(i - 1); exit }')
    want=$([ "$kind" = match ] && echo "$total" || echo 0)
    [ "$hit" = "$want" ] || fail "$f on $kind.log: $hit of $total lines matched, want $want"
  done
done
# sbox f2b without the daemon (no systemd here): the whitelist and blacklist files, the config test.
sbox f2b --help | grep -q 'sbox f2b blacklist' || fail "sbox f2b --help"
sbox fail2ban whitelist list | grep -q '^always: 127.0.0.1/8 ::1 10.100.0.0/24' || fail "sbox fail2ban whitelist list"
sbox f2b whitelist list | grep -q '^192.0.2.10 ' || fail "sbox f2b whitelist list lacks the install-time entry"
/usr/local/sbin/sbox-f2b-ignore list | grep -q '^198.51.100.0/28 ' || fail "sbox-f2b-ignore (compatibility wrapper) list"
sbox f2b blacklist add 198.51.100.77 "container test" >/dev/null || fail "sbox f2b blacklist add"
grep -qx '# entry: 198.51.100.77 container test' /etc/fail2ban/sbox-blacklist.list || fail "blacklist file: $(cat /etc/fail2ban/sbox-blacklist.list)"
[ "$(stat -c %a /etc/fail2ban/sbox-blacklist.list)" = 644 ] || fail "blacklist file mode"
sbox f2b blacklist list | grep -q '^198.51.100.77 ' || fail "sbox f2b blacklist list"
if sbox f2b blacklist add 198.51.100.0/28 >/dev/null 2>&1; then fail "blacklist accepted a network that is on the whitelist"; fi
if sbox f2b whitelist add 198.51.100.77 >/dev/null 2>&1; then fail "whitelist accepted an address that is on the blacklist"; fi
sbox f2b blacklist remove 198.51.100.77 >/dev/null || fail "sbox f2b blacklist remove"
sbox f2b blacklist list | grep -q 'No addresses are permanently blacklisted' || fail "blacklist not empty after remove"
sbox f2b test >/dev/null || fail "sbox f2b test (fail2ban-client -t)"
ok "fail2ban: config test, 11 jails on (authelia + nginx-http-auth + vsftpd + sbox-blacklist too), ignore list, all custom filters exact on their sample logs, sbox f2b whitelist/blacklist/test"

# docker app: docker-ce from Docker's repository (no daemon without systemd,
# but the compose CLI checks files on its own), the master in group docker.
[ -f /var/lib/sbox-pack/installed/docker ] || fail "docker is not marked installed"
gpg --show-keys --with-colons /etc/apt/keyrings/docker.gpg 2>/dev/null | grep -q '^fpr:::::::::9DC858229FC7DD38854AE2D88D81803C0EBFCD88:' || fail "docker.gpg is not Docker's release key"
[ "$(gpg --show-keys --with-colons /etc/apt/keyrings/docker.gpg 2>/dev/null | grep -c '^pub:')" = 1 ] || fail "docker.gpg holds more than one key"
grep -qx 'Suites: trixie' /etc/apt/sources.list.d/sbox-docker.sources || fail "the Docker source is not for trixie"
for p in docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin; do
  dpkg -s "$p" >/dev/null 2>&1 || fail "$p is not installed"
done
for p in docker.io docker-compose; do
  if dpkg -s "$p" >/dev/null 2>&1; then fail "Debian's $p got installed"; fi
done
# No public IPv6 in this container: the containers stay IPv4-only.
grep -qx 'SBOX_DOCKER_IPV6=no' /etc/sbox-pack/sbox.conf || fail "SBOX_DOCKER_IPV6 is not no without IPv6: $(grep IPV6 /etc/sbox-pack/sbox.conf)"
if grep -q 'enable_ipv6' /home/seed/docker/docker-compose.yml || [ -e /etc/sysctl.d/90-sbox-ipv6-ra.conf ]; then fail "IPv6 set up without IPv6"; fi
python3 -c 'import json; d = json.load(open("/etc/docker/daemon.json")); assert d["ip-forward-no-drop"] is True and d["log-opts"]["max-size"] == "10m", d' || fail "daemon.json"
id -nG seed | tr ' ' '\n' | grep -qx docker || fail "seed is not in group docker"
grep -q 'root-equivalent' /tmp/err || fail "no warning that group docker is root-equivalent"
[ "$(stat -c '%a %U %G' /home/seed/docker)" = "750 seed seed" ] || fail "~/docker is $(stat -c '%a %U %G' /home/seed/docker)"
[ "$(stat -c '%a %U' /home/seed/docker/.env)" = "600 seed" ] || fail ".env is $(stat -c '%a %U' /home/seed/docker/.env)"
for want in PUID=1000 PGID=1000 UMASK=002 TZ=Europe/Berlin SBOX_HOME=/home/seed COMPOSE_PROFILES=; do
  grep -qx "$want" /home/seed/docker/.env || fail ".env lacks $want"
done
[ "$(stat -c %U /home/seed/docker/docker-compose.yml)" = seed ] || fail "docker-compose.yml is not seed's"
su seed -s /bin/bash -c 'cd ~/docker && docker compose config --quiet' || fail "docker compose config rejects ~/docker as seed"
[ "$(readlink /usr/local/sbin/sbox-compose)" = /opt/sbox-pack/scripts/sbox-compose ] || fail "sbox-compose is not linked"
sbox-compose diff | grep -q . && fail "sbox-compose diff is not empty right after install"
short_host=$(. /etc/sbox-pack/sbox.conf; printf '%s' "${SBOX_HOSTNAME%%.*}")
grep -qx "SBOX_HOSTNAME=${short_host}" /home/seed/docker/.env || fail "~/docker/.env: SBOX_HOSTNAME is not the server's short name (${short_host}): $(grep SBOX_HOSTNAME /home/seed/docker/.env)"
# Migration 0009: a full name sbox-pack wrote becomes the short one; a name
# the user chose stays.
cp -p /home/seed/docker/.env /tmp/env.before
sed -i "s/^SBOX_HOSTNAME=.*/SBOX_HOSTNAME=${short_host}.example.com/" /home/seed/docker/.env
bash /src/src/scripts/migrations/0009-container-short-hostname.sh >/dev/null 2>&1 || fail "migration 0009 failed"
grep -qx "SBOX_HOSTNAME=${short_host}" /home/seed/docker/.env && [ "$(stat -c '%U %a' /home/seed/docker/.env)" = "seed 600" ] || fail "migration 0009 did not set the short name (or changed owner/mode): $(grep SBOX_HOSTNAME /home/seed/docker/.env)"
sed -i "s/^SBOX_HOSTNAME=.*/SBOX_HOSTNAME=mybox.example.com/" /home/seed/docker/.env
bash /src/src/scripts/migrations/0009-container-short-hostname.sh >/dev/null 2>&1 || fail "migration 0009 failed"
grep -qx "SBOX_HOSTNAME=mybox.example.com" /home/seed/docker/.env || fail "migration 0009 changed a name the user chose"
cp -p /tmp/env.before /home/seed/docker/.env
grep -qx 'ExecStartPre=-/opt/sbox-pack/scripts/sbox-wait-dns' /etc/systemd/system/docker.service.d/10-sbox-wait-dns.conf && [ -x /opt/sbox-pack/scripts/sbox-wait-dns ] || fail "docker.service does not wait for DNS"
ok "docker: Docker's key only, trixie source, docker-ce + plugins (no docker.io), daemon.json, seed in group docker, ~/docker 0750 with .env and a valid compose file"

# vsftpd app and the FTP-only accounts. No systemd, so vsftpd is started by
# hand with the rendered config; then real FTPS sessions with curl.
[ -f /var/lib/sbox-pack/installed/vsftpd ] || fail "vsftpd is not marked installed"
[ "$(cat /etc/vsftpd.chroot_list)" = seed ] || fail "chroot list: $(cat /etc/vsftpd.chroot_list)"
grep -qx /usr/sbin/nologin /etc/shells || fail "nologin is not in /etc/shells"
getent group ftponly >/dev/null || fail "group ftponly is missing"
for want in local_umask=007 chroot_local_user=YES force_local_logins_ssl=YES force_local_data_ssl=YES pasv_min_port=40000 pasv_max_port=40100 anonymous_enable=NO "rsa_cert_file=/etc/nginx/ssl/$host/fullchain.pem"; do
  grep -qx "$want" /etc/vsftpd.conf || fail "vsftpd.conf lacks $want"
done
grep -qx '#ssl_enable=NO' /etc/vsftpd.conf && grep -qx 'ssl_enable=YES' /etc/vsftpd.conf || fail "vsftpd.conf lacks Debian's settings, commented"
mkdir -p /var/run/vsftpd/empty
vsftpd /etc/vsftpd.conf >/tmp/vsftpd.out 2>&1 &
vs_pid=$!
for i in $(seq 50); do curl -s -o /dev/null ftp://127.0.0.1/ --max-time 1 2>/dev/null; [ $? -ne 7 ] && break; sleep 0.2; done
kill -0 "$vs_pid" 2>/dev/null || { cat /tmp/vsftpd.out; fail "vsftpd does not start with the rendered config"; }

ftp_pw=$(head -c 24 /dev/urandom | base64 | tr -d '/+=' | head -c 16)
printf '%s\n' "$ftp_pw" | sbox adduser tester --uid 1501 --dirs _UPLOAD,_UPLOAD_FERTIG --password-stdin >/tmp/add.out 2>&1 || { cat /tmp/add.out; fail "sbox adduser"; }
[ "$(getent passwd tester | cut -d: -f3,4,6,7)" = "1501:1501:/home/tester:/usr/sbin/nologin" ] || fail "tester: $(getent passwd tester)"
if printf '%s\n' "$ftp_pw" | sbox adduser other --uid 1501 --password-stdin >/dev/null 2>&1; then fail "adduser reused uid 1501"; fi
id -nG tester | tr ' ' '\n' | grep -qx ftponly || fail "tester is not in ftponly"
if id -nG tester | tr ' ' '\n' | grep -Eqx 'sudo|docker|adm'; then fail "tester got a privileged group: $(id -nG tester)"; fi
id -nG seed | tr ' ' '\n' | grep -qx tester || fail "seed is not in group tester"
[ "$(stat -c '%a %U %G' /home/tester)" = "2770 tester tester" ] || fail "/home/tester is $(stat -c '%a %U %G' /home/tester)"
[ "$(stat -c '%a %U' /home/tester/_UPLOAD)" = "2770 tester" ] || fail "_UPLOAD is $(stat -c '%a %U' /home/tester/_UPLOAD)"
[ -z "$(ls -A /home/tester/ | grep -v '^_UPLOAD')" ] || fail "skeleton files in the FTP home: $(ls -A /home/tester)"
if grep -rqsF "$ftp_pw" /var/log/sbox-pack /etc/sbox-pack /tmp/add.out /etc/htpasswd.d; then fail "the FTP password was written somewhere"; fi
if grep -q tester /etc/htpasswd.d/* /etc/ssh/sshd_config.d/* /etc/sbox-pack/pending/* /etc/vsftpd.chroot_list 2>/dev/null; then fail "tester ended up in htpasswd, sshd or the chroot list"; fi
grep -q 'DenyGroups ftponly' /etc/sbox-pack/pending/sshd-10-sbox.conf || fail "the sshd drop-in does not deny ftponly"
ok "sbox adduser: --uid, nologin, ftponly, no privileged groups, seed in its group, home 2770, empty skeleton, password nowhere"

( umask 077; printf 'machine 127.0.0.1 login tester password %s\n' "$ftp_pw" >/root/ftp.netrc )
ftp() { curl -sS -k --ssl-reqd --netrc-file /root/ftp.netrc --max-time 10 "$@"; }
list=$(ftp ftp://127.0.0.1/) || fail "FTPS login as tester failed: $(tail -n 5 /var/log/vsftpd.log)"
printf '%s\n' "$list" | grep -q '_UPLOAD_FERTIG' || fail "tester's listing: $list"
# %2F makes curl send an absolute path: in the jail /etc does not exist.
if ftp "ftp://127.0.0.1/%2Fetc/" 2>/dev/null | grep -q passwd; then fail "tester can list /etc: not jailed"; fi
printf 'hello\n' >/tmp/up.txt
ftp -T /tmp/up.txt ftp://127.0.0.1/_UPLOAD/up.txt || fail "upload failed"
[ "$(stat -c '%a %U %G' /home/tester/_UPLOAD/up.txt)" = "660 tester tester" ] || fail "upload is $(stat -c '%a %U %G' /home/tester/_UPLOAD/up.txt), want 660 (local_umask 007)"
pasv=$(ftp -v ftp://127.0.0.1/ 2>&1 | grep -Eo 'Entering Extended Passive Mode \(\|\|\|[0-9]+\|\)|Entering Passive Mode \([0-9,]+\)' | head -n 1)
port=$(printf '%s\n' "$pasv" | grep -Eo '\|\|\|[0-9]+' | tr -d '|')
[ -n "$port" ] || port=$(printf '%s\n' "$pasv" | awk -F'[(),]' '{ print $6 * 256 + $7 }')
[ "$port" -ge 40000 ] && [ "$port" -le 40100 ] || fail "passive port $port ($pasv) is outside 40000-40100"
if curl -sS --max-time 10 --netrc-file /root/ftp.netrc ftp://127.0.0.1/ >/tmp/plain.out 2>&1; then fail "a login without TLS was accepted"; fi
( umask 077; printf 'machine 127.0.0.1 login seed password %s\n' "$(cat /root/pw)" >/root/seed.netrc )
curl -sS -k --ssl-reqd --netrc-file /root/seed.netrc --max-time 10 "ftp://127.0.0.1/%2Fetc/" | grep -q vsftpd.conf || fail "the master user is chrooted (cannot see /etc)"
( umask 077; printf 'machine 127.0.0.1 login tester password wrong-password\n' >/root/bad.netrc )
curl -s -k --ssl-reqd --netrc-file /root/bad.netrc --max-time 10 ftp://127.0.0.1/ >/dev/null 2>&1
grep -q 'FAIL LOGIN' /var/log/vsftpd.log || fail "no FAIL LOGIN line in vsftpd.log"
hits=$(fail2ban-regex /var/log/vsftpd.log /etc/fail2ban/filter.d/vsftpd.conf 2>/dev/null | awk '/^Lines:/ { for (i = 2; i <= NF; i++) if ($i ~ /^matched/) print $(i - 1); exit }')
[ "${hits:-0}" -ge 1 ] || fail "fail2ban's vsftpd filter does not see the failed login"
ok "FTPS: tester jailed in its home, uploads 660, passive port $port in range, no plain FTP, master not jailed, failed login seen by fail2ban"

sbox users >/tmp/users.out 2>&1 || fail "sbox users"
grep -Eq '^tester +[0-9]+ +/home/tester +drwxrws--- tester:tester .*20[0-9][0-9]' /tmp/users.out || fail "sbox users: $(cat /tmp/users.out)"
su seed -s /bin/bash -c 'sbox users' >/dev/null 2>&1 || fail "sbox users as seed"
printf 'x\n' >/home/tester/_UPLOAD/moved.txt && chown seed:seed /home/tester/_UPLOAD/moved.txt && chmod 644 /home/tester/_UPLOAD/moved.txt
mkdir -p /root/outside && ln -s /root/outside /home/tester/link
sbox fixperms tester >/tmp/fix.out 2>&1 || { cat /tmp/fix.out; fail "sbox fixperms"; }
[ "$(stat -c '%a %U %G' /home/tester/_UPLOAD/moved.txt)" = "660 tester tester" ] || fail "fixperms left $(stat -c '%a %U %G' /home/tester/_UPLOAD/moved.txt)"
[ "$(stat -c '%U' /root/outside)" = root ] || fail "fixperms followed a symlink out of the home"
printf '%s\n' "new-$ftp_pw" | sbox passwd tester --password-stdin >/dev/null 2>&1 || fail "sbox passwd"
( umask 077; printf 'machine 127.0.0.1 login tester password new-%s\n' "$ftp_pw" >/root/ftp.netrc )
ftp ftp://127.0.0.1/ >/dev/null || fail "the new password does not work"
for cmd in "fixperms seed" "deluser seed --yes" "deluser root --yes" "fixperms www-data"; do
  if printf 'whatever-pw\n' | sbox $cmd >/dev/null 2>&1; then fail "sbox $cmd was accepted"; fi
done
if printf '%s\n' "$ftp_pw" | sbox adduser seed --password-stdin >/dev/null 2>&1; then fail "adduser accepted the master's name"; fi
if printf 'short\n' | sbox adduser shorty --password-stdin >/dev/null 2>&1; then fail "adduser accepted a short password"; fi
getent passwd shorty >/dev/null && fail "a refused adduser left an account"
ok "sbox users, fixperms (no symlink escape), passwd; master (except sbox passwd), root and system accounts refused"

if sbox deluser tester >/dev/null 2>&1 </dev/null; then fail "deluser without --yes deleted the home unattended"; fi
sbox deluser tester --yes >/tmp/del.out 2>&1 || { cat /tmp/del.out; fail "sbox deluser"; }
getent passwd tester >/dev/null && fail "tester still exists"
getent group tester >/dev/null && fail "group tester still exists"
[ ! -e /home/tester ] || fail "/home/tester was not deleted"
if id -nG seed | tr ' ' '\n' | grep -qx tester; then fail "seed is still in group tester"; fi
kill "$vs_pid" 2>/dev/null
rm -f /root/ftp.netrc /root/seed.netrc /root/bad.netrc
ok "sbox deluser: needs --yes to delete the home, removes account, group and home"

# wireguard app: keys, config, peers. No systemd here, so wg1000 stays down
# (a real tunnel is tested at the end of this file).
[ -f /var/lib/sbox-pack/installed/wireguard ] || fail "wireguard is not marked installed"
[ "$(stat -c '%a %U' /etc/wireguard /etc/wireguard/wg1000.conf /etc/wireguard/wg1000.key /etc/sbox-pack/wireguard /etc/sbox-pack/wireguard/seed.conf /etc/sbox-pack/wireguard/seed.vpn-client.env | sort -u | paste -sd,)" = "600 root,700 root" ] || fail "WireGuard file modes: $(stat -c '%a %U %n' /etc/wireguard/* /etc/sbox-pack/wireguard/*)"
wgc=/etc/wireguard/wg1000.conf
grep -qx 'SaveConfig = false' "$wgc" && grep -qx 'Address = 10.100.0.1/24' "$wgc" && grep -qx 'ListenPort = 51000' "$wgc" || fail "wg1000.conf: $(grep -v -e PrivateKey -e PresharedKey "$wgc")"
if grep -Eq '^(PostUp|PostDown|PreUp|PreDown)' "$wgc"; then fail "wg1000.conf has hooks"; fi
grep -qx 'AllowedIPs = 10.100.0.2/32' "$wgc" || fail "the first peer is not 10.100.0.2"
wg-quick strip wg1000 >/dev/null || fail "wg-quick cannot parse wg1000.conf"
grep -qx 'Endpoint = 198.51.100.7:51000' /etc/sbox-pack/wireguard/seed.conf || fail "client endpoint"
grep -qx 'WIREGUARD_ENDPOINT_IP=198.51.100.7' /etc/sbox-pack/wireguard/seed.vpn-client.env || fail "VPN client env endpoint"
[ "$(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null)" = 1 ] || grep -qx 'net.ipv4.ip_forward = 1' /etc/sysctl.d/90-sbox-forward.conf || fail "no forwarding sysctl"
for secret in /etc/wireguard/wg1000.key /etc/sbox-pack/wireguard/peers/seed.psk; do
  key=$(cat "$secret")
  if grep -rqF -- "$key" /tmp/out /tmp/err /var/log/sbox-pack /etc/sbox-pack/sbox.conf; then fail "key material from $secret in the output or logs"; fi
done
grep -q 'private key' /etc/sbox-pack/wireguard/seed.vpn-client.env || fail "VPN client env has no warning comment"
sbox wg peer add phone --dns 9.9.9.9 >/tmp/wg1 2>&1 || { cat /tmp/wg1; fail "sbox wg peer add"; }
grep -qx 'AllowedIPs = 10.100.0.3/32' "$wgc" || fail "the second peer is not 10.100.0.3"
# The client file in Swizzin's commented style: DNS as asked, keepalive
# commented out with its note, no BlockDNS line (wg-quick and the official
# apps refuse it), and wg-quick still parses it.
pc=/etc/sbox-pack/wireguard/phone.conf
grep -qx 'DNS = 9.9.9.9' $pc && grep -qx '#PersistentKeepalive = 25' $pc && grep -q '^# This is for when you are behind a NAT' $pc || { cat $pc | grep -v Key; fail "client config comments"; }
if grep -q '^PersistentKeepalive\|^BlockDNS' $pc; then fail "client config has an active PersistentKeepalive or a BlockDNS line"; fi
wg-quick strip $pc >/tmp/pstrip && grep -q '^PrivateKey' /tmp/pstrip || fail "wg-quick cannot parse the client config"
if grep -qF -- "$(grep '^PrivateKey' /etc/sbox-pack/wireguard/phone.conf | cut -d' ' -f3)" /tmp/wg1; then fail "peer add printed the private key"; fi
sbox wg peer list >/tmp/wg2 2>&1 && grep -q '^phone  *10.100.0.3' /tmp/wg2 || { cat /tmp/wg2; fail "sbox wg peer list"; }
sbox wg peer show phone | grep -q 'phone.conf' || fail "sbox wg peer show"
sbox wg peer remove phone >/dev/null 2>&1 && [ ! -e /etc/sbox-pack/wireguard/phone.conf ] || fail "sbox wg peer remove"
if grep -q 'Name = phone' "$wgc"; then fail "the removed peer is still in wg1000.conf"; fi
if sbox wg peer add 'Bad Name' >/dev/null 2>&1; then fail "peer add took a bad name"; fi
sbox wg --status >/tmp/wg3 2>&1 && grep -q 'forward chain loaded' /tmp/wg3 || { cat /tmp/wg3; fail "sbox wg --status"; }
# The master's own copies in ~/.wireguard (as Swizzin keeps them), never the server key.
uw=/home/seed/.wireguard
[ "$(stat -c '%a %U' $uw $uw/seed.conf $uw/seed.vpn-client.env | sort -u | paste -sd,)" = "600 seed,700 seed" ] || fail "~/.wireguard modes: $(stat -c '%a %U %n' $uw $uw/* 2>&1)"
cmp -s $uw/seed.conf /etc/sbox-pack/wireguard/seed.conf || fail "~/.wireguard/seed.conf differs from the root copy"
if grep -rqF -- "$(cat /etc/wireguard/wg1000.key)" $uw; then fail "the server key is in ~/.wireguard"; fi
su seed -s /bin/sh -c "qrencode -t ansiutf8 < $uw/seed.conf" >/dev/null || fail "seed cannot make a QR code from its copy"
su seed -s /bin/sh -c "$uw/qr.sh" >/tmp/qr.out 2>&1 && grep -q 'as a QR code' /tmp/qr.out || { cat /tmp/qr.out; fail "~/.wireguard/qr.sh"; }
# Without the comment lines: with them the code is ~136 columns wide.
w=$(sed -n 2p /tmp/qr.out | LC_ALL=C.UTF-8 wc -m)
[ "$w" -le 95 ] || fail "qr.sh's QR code is $w columns wide (comment lines left in?)"
[ "$(stat -c '%a %U' $uw/qr.sh $uw/README.txt | paste -sd,)" = "700 seed,600 seed" ] && grep -q '^  seed: seed.conf' $uw/README.txt && grep -q 'qr.sh <peer>' $uw/README.txt || fail "~/.wireguard/README.txt or qr.sh: $(cat $uw/README.txt 2>&1)"
sbox wg peer add tablet >/dev/null 2>&1 && [ -f $uw/tablet.conf ] || fail "peer add made no copy in ~/.wireguard"
grep -q '^  tablet: tablet.conf' $uw/README.txt || fail "README.txt does not list the new peer"
su seed -s /bin/sh -c "$uw/qr.sh" >/tmp/qr.out 2>&1; grep -q 'Peers here: seed tablet' /tmp/qr.out || { cat /tmp/qr.out; fail "qr.sh without a name and two peers"; }
sbox wg peer remove tablet >/dev/null 2>&1 && [ ! -e $uw/tablet.conf ] || fail "peer remove left the copy"
rm -f $uw/seed.conf && sbox wg peer sync >/dev/null 2>&1 && cmp -s $uw/seed.conf /etc/sbox-pack/wireguard/seed.conf || fail "sbox wg peer sync"
ln -s /etc/shadow $uw/evil.conf && cp /etc/sbox-pack/wireguard/seed.conf /etc/sbox-pack/wireguard/evil.conf && printf 'PUBLIC_KEY=x\nADDRESS=10.100.0.99\n' >/etc/sbox-pack/wireguard/peers/evil.peer
sbox wg peer sync >/dev/null 2>&1
[ ! -L $uw/evil.conf ] && ! grep -q PrivateKey /etc/shadow || fail "a planted link in ~/.wireguard made root write elsewhere"
rm -f $uw/evil.conf /etc/sbox-pack/wireguard/evil.conf /etc/sbox-pack/wireguard/peers/evil.peer
ok "wireguard: 0600/0700 root files, conf without hooks, first peer seed, client config + VPN client env, no key in logs, peer add/list/show/remove, --status; master's copies in ~/.wireguard (0600/0700, no server key, sync, link-safe)"

# cli-tools app: the five tools, glances without its recommends but with
# python3-docker + python3-dateutil (containers list), which pull in no
# Debian Docker package; containers plugin on.
[ -f /var/lib/sbox-pack/installed/cli-tools ] || fail "cli-tools is not marked installed"
for exe in glances btop htop fastfetch tmux eza pwsh sensors; do command -v "$exe" >/dev/null || fail "$exe is not installed"; done
[ -f /home/seed/.config/tmux/tmux.conf ] && [ "$(stat -c '%U %a' /home/seed/.config/tmux/tmux.conf)" = "seed 644" ] || fail "tmux.conf missing or wrong owner/mode: $(stat -c '%U %a' /home/seed/.config/tmux/tmux.conf 2>&1)"
grep -qx 'set -g mouse on' /home/seed/.config/tmux/tmux.conf || fail "tmux.conf missing default settings"
python3 -c 'import docker, dateutil' || fail "glances' containers list lacks python3-docker or python3-dateutil"
for p in docker.io docker-compose python3-influxdb python3-matplotlib; do
  if dpkg-query -W -f '${Status}' "$p" 2>/dev/null | grep -q 'ok installed'; then fail "$p was installed with glances"; fi
done
grep -A8 '^\[containers\]' /etc/glances/glances.conf | grep -qx 'disable=False' || fail "glances containers plugin is not on"
timeout 60 glances -C /etc/glances/glances.conf --stdout containers --stop-after 1 >/tmp/gl.out 2>&1 || { cat /tmp/gl.out; fail "glances' containers plugin does not run"; }
if grep -hqs 'Error loading Docker deps' /tmp/glances-root.log /root/.local/share/glances/glances.log; then fail "glances: $(grep -hs 'Error loading Docker deps' /tmp/glances-root.log /root/.local/share/glances/glances.log | tail -n 1)"; fi
timeout 60 glances -C /etc/glances/glances.conf --stdout load --stop-after 1 >/tmp/gl.out 2>&1 || { cat /tmp/gl.out; fail "glances does not run with the config"; }
pwsh -NoProfile -Command '$PSVersionTable.PSVersion.Major' | grep -Eq '^[0-9]+$' || fail "pwsh does not run"
grep -c '^# >>> sbox-pack cli-tools' /home/seed/.bashrc | grep -qx 1 || fail "cli-tools block in ~/.bashrc: $(grep -c 'sbox-pack cli-tools' /home/seed/.bashrc)"
[ "$(stat -c '%U %a' /home/seed/.bashrc)" = "seed 644" ] || fail "~/.bashrc owner/mode: $(stat -c '%U %a' /home/seed/.bashrc)"
su - seed -c "bash -ic 'alias ll'" 2>/dev/null | grep -q "eza -laah --group-directories-first" || fail "ll is not eza in seed's interactive shell"
# fastfetch: only in the login shell of an SSH session (SSH_TTY), not in a
# plain or nested shell, not in tmux.
su - seed -c "SSH_TTY=/dev/pts/9 bash -lic true" 2>/dev/null | grep -q "Debian GNU/Linux" || fail "no fastfetch at an SSH login"
if su - seed -c "bash -lic true" 2>/dev/null | grep -q "Debian GNU/Linux"; then fail "fastfetch without SSH"; fi
if su - seed -c "SSH_TTY=/dev/pts/9 bash -ic true" 2>/dev/null | grep -q "Debian GNU/Linux"; then fail "fastfetch in a nested (non-login) shell"; fi
if su - seed -c "SSH_TTY=/dev/pts/9 TMUX=x bash -lic true" 2>/dev/null | grep -q "Debian GNU/Linux"; then fail "fastfetch in tmux"; fi
(source /opt/sbox-pack/scripts/lib/common.sh; sbox_bashrc_block cli-tools /opt/sbox-pack/cli-tools/bashrc; sbox_bashrc_block cli-tools /opt/sbox-pack/cli-tools/bashrc) >/dev/null 2>&1
[ "$(grep -c '^[[:space:]]*alias ll=' /home/seed/.bashrc)" = 2 ] && [ "$(grep -c '^# <<< sbox-pack cli-tools' /home/seed/.bashrc)" = 1 ] || fail "the ~/.bashrc block is not replaced in place"
cp -p /home/seed/.bashrc /tmp/bashrc.before
(source /opt/sbox-pack/scripts/lib/common.sh; sbox_bashrc_block cli-tools "") >/dev/null 2>&1
# (Debian's own .bashrc has a commented #alias ll=..., which stays.)
if grep -q 'sbox-pack cli-tools\|^[[:space:]]*alias ll=' /home/seed/.bashrc; then fail "remove left the block"; fi
grep -q 'HISTCONTROL' /home/seed/.bashrc || fail "removing the block touched the rest of ~/.bashrc"
cp -p /tmp/bashrc.before /home/seed/.bashrc
# glances' own matching of hide= with the installed config, and migration 0054:
# an existing server's file without the Docker interfaces gets them.
python3 -c '
import sys
from glances.config import Config
from glances.plugins.network import PluginModel
p = PluginModel(config=Config("/etc/glances/glances.conf"))
bad = [d for d in ("docker0", "lo", "veth3ce23df", "br-a2df9da442c6", "br-default") if p.is_display(d)]
bad += [d for d in ("enp1s0f0", "eth0", "ens3", "wg1000") if not p.is_display(d)]
sys.exit(f"glances shows or hides wrongly: {bad}" if bad else 0)
' || fail "glances' network list"
sed 's/^hide=docker\.\*,lo,veth.*$/hide=docker.*,lo/' /opt/sbox-pack/cli-tools/glances.conf >/etc/glances/glances.conf
rm -f /tmp/rb54
SBOX_ROLLBACK_EXTRA=/tmp/rb54 bash /opt/sbox-pack/scripts/migrations/0054-glances-hide-docker-ifaces.sh >/tmp/m54.out 2>&1 || { cat /tmp/m54.out; fail "migration 0054"; }
cmp -s /opt/sbox-pack/cli-tools/glances.conf /etc/glances/glances.conf && [ "$(stat -c %a /etc/glances/glances.conf)" = 644 ] || fail "migration 0054 did not install glances.conf"
grep -q 'migrations/0054-glances-hide-docker-ifaces.sh' /tmp/rb54 || fail "migration 0054's undo steps: $(cat /tmp/rb54 2>&1)"
bash /opt/sbox-pack/scripts/migrations/0054-glances-hide-docker-ifaces.sh >/tmp/m54.out 2>&1 && grep -q 'Unchanged: /etc/glances/glances.conf' /tmp/m54.out || { cat /tmp/m54.out; fail "migration 0054 is not idempotent"; }
ok "cli-tools: glances (containers list deps, no Debian Docker package, runs), btop, htop, fastfetch, tmux (+ ~/.config/tmux/tmux.conf), eza, pwsh, sensors; ll (eza) and fastfetch at SSH login only in ~/.bashrc, replaced in place, removable"

# rclone app: the newest GitHub release, not Debian's 1.60.
[ -f /var/lib/sbox-pack/installed/rclone ] || fail "rclone is not marked installed"
latest_rc=$(curl -fsSL https://api.github.com/repos/rclone/rclone/releases/latest | python3 -c 'import json, sys; print(json.load(sys.stdin)["tag_name"])')
rclone version | head -n 1 | grep -qx "rclone ${latest_rc}" || fail "rclone is $(rclone version | head -n 1), newest is ${latest_rc}"
grep -q "rclone-${latest_rc}-linux-amd64.deb: sha256:.* matches GitHub's digest" /tmp/err || fail "no digest check for rclone in the install log"
command -v fusermount3 >/dev/null || fail "fuse3 is missing (rclone mount)"
grep -B1 -x 'user_allow_other' /etc/fuse.conf | grep -qx '#user_allow_other' || fail "/etc/fuse.conf: user_allow_other on, Debian's line kept above it"
sbox update rclone --check >/tmp/rcu.out 2>&1 && grep -Eq "^rclone +installed ${latest_rc} +newest ${latest_rc}" /tmp/rcu.out || { cat /tmp/rcu.out; fail "sbox update rclone --check"; }
sbox update rclone >/tmp/rcu.out 2>&1 && grep -q "is current" /tmp/rcu.out || { cat /tmp/rcu.out; fail "sbox update rclone (nothing to do)"; }
ok "rclone: newest release ${latest_rc} from GitHub (digest checked), fuse3 with user_allow_other, sbox update rclone"

# openspeedtest app: public, the pinned tree, the HTTP/2 upload fix, limits.
[ -f /var/lib/sbox-pack/installed/openspeedtest ] || fail "openspeedtest is not marked installed"
grep -q 'matches the pinned SHA-256' /tmp/err || fail "no SHA-256 check of OpenSpeedTest in the install log"
[ -f /srv/openspeedtest/index.html ] && [ ! -e /srv/openspeedtest/hosted.html ] && [ "$(stat -c %U /srv/openspeedtest/index.html)" = root ] || fail "/srv/openspeedtest"
[ "$(curl -sk -o /dev/null -w '%{http_code} %{redirect_url}' https://127.0.0.1/speedtest)" = "301 https://127.0.0.1/speedtest/" ] || fail "/speedtest does not redirect"
hdr=$(curl -sk -D - -o /tmp/st.html https://127.0.0.1/speedtest/)
printf '%s' "$hdr" | head -n 1 | grep -q ' 200' && grep -q 'OpenSpeedTest' /tmp/st.html || fail "/speedtest/ without a login: $(printf '%s' "$hdr" | head -n 1)"
printf '%s' "$hdr" | grep -qi '^cache-control: no-store' && printf '%s' "$hdr" | grep -qi '^strict-transport-security' || fail "speedtest headers: $hdr"
if grep -Eq '(src|href)="/assets' /tmp/st.html; then fail "index.html uses absolute asset paths"; fi
[ "$(curl -sk -o /dev/null -w '%{http_code}' https://127.0.0.1/speedtest/assets/js/darkmode.js)" = 200 ] || fail "speedtest assets"
[ "$(curl -sk --http2 -o /dev/null -w '%{http_code} %{size_download}' https://127.0.0.1/speedtest/downloading)" = "200 31457280" ] || fail "speedtest download"
head -c 20971520 /dev/urandom >/tmp/ul.bin
up=$(curl -sk --http2 -o /dev/null --limit-rate 10M -w '%{http_code} %{size_upload} %{time_total}' -X POST --data-binary @/tmp/ul.bin https://127.0.0.1/speedtest/upload)
set -- $up
[ "$1" = 200 ] && [ "$2" = 20971520 ] && awk -v t="$3" 'BEGIN { exit !(t >= 1.5) }' || fail "HTTP/2 upload answered early (code, bytes sent, seconds: $up)"
rm -f /tmp/ul.bin
seq 300 | xargs -P 30 -I{} curl -sk -o /dev/null -w '%{http_code}\n' https://127.0.0.1/speedtest/ >/tmp/burst
grep -qx 429 /tmp/burst || fail "no 429 from the rate limit ($(sort /tmp/burst | uniq -c | tr '\n' ' '))"
grep -q 'limiting requests' /var/log/nginx/error.log || fail "nginx did not log the rate limit"
fail2ban-regex /var/log/nginx/error.log /etc/fail2ban/filter.d/nginx-limit-req.conf | grep -Eq '^Lines: .*[1-9][0-9]* matched' || fail "fail2ban's nginx-limit-req filter does not match the rate-limit lines"
ok "openspeedtest: pinned tree, public page (no-store, HSTS, relative assets), 30 MB download, HTTP/2 upload read completely, 429 + fail2ban on bursts"

# dashboard app: user, generated sudo rule, the server as sboxdash behind
# nginx (no systemd here, so it is started by hand like the unit would).
[ -f /var/lib/sbox-pack/installed/dashboard ] || fail "dashboard is not marked installed"
# vnStat's fallback limit above 1 Gbit/s (Debian's 1000 dropped every sample
# of a faster download when the link speed was unreadable at start).
grep -q 'installed by sbox-pack' /etc/vnstat.conf && vnstat --showconfig | grep -qx 'MaxBandwidth 50000' || fail "vnstat.conf: $(vnstat --showconfig | grep -i bandwidth)"
bash /src/src/scripts/migrations/0022-vnstat-max-bandwidth.sh >/tmp/m22.out 2>&1 && grep -q 'Unchanged: /etc/vnstat.conf' /tmp/m22.out || { cat /tmp/m22.out; fail "migration 0022 re-run"; }
# Migration 0023 is a no-op (superseded by 0034-authelia.sh).
bash /src/src/scripts/migrations/0023-panel-login-form.sh || fail "migration 0023 no-op"
[ "$(getent passwd sboxdash | cut -d: -f6,7)" = "/nonexistent:/usr/sbin/nologin" ] || fail "sboxdash account: $(getent passwd sboxdash)"
sd=/etc/sudoers.d/sbox-dash
[ "$(stat -c '%a %U' $sd)" = "440 root" ] && visudo -cf $sd >/dev/null || fail "sudoers rule"
if grep -q '\*' $sd; then fail "wildcard in the sudoers rule"; fi
# Container buttons: the unit is there; no Docker app installed here, so no line for one.
[ -f '/etc/systemd/system/sbox-container@.service' ] || fail "sbox-container@.service is not installed"
if grep -q 'sbox-container@' $sd; then fail "sudoers has container lines without a Docker app"; fi
for line in "reload nginx.service" "restart nginx.service" "restart authelia.service" "enable --now vsftpd.service" \
  "stop wg-quick@wg1000.service" "restart fail2ban.service" "restart vnstat.service"; do
  grep -q "/usr/bin/systemctl $line" $sd || fail "sudoers lacks: $line"
done
if grep -q "stop nginx.service" $sd; then fail "the dashboard may stop nginx"; fi
if grep -q "stop authelia.service" $sd; then fail "the dashboard may stop authelia"; fi
runuser -u sboxdash -- sudo -n -l /usr/bin/systemctl restart vsftpd.service >/dev/null || fail "sboxdash may not restart vsftpd"
runuser -u sboxdash -- sudo -n -l /usr/bin/systemctl restart authelia.service >/dev/null || fail "sboxdash may not restart authelia"
for cmd in "/usr/bin/systemctl stop ssh.service" "/usr/bin/systemctl stop nginx.service" "/usr/bin/systemctl stop authelia.service" "/bin/sh -c id" \
  "/usr/bin/systemctl restart vsftpd.service --now"; do
  if runuser -u sboxdash -- sudo -n -l $cmd >/dev/null 2>&1; then fail "sboxdash may run: $cmd"; fi
done
grep -q "allowed_hosts = \[\"$host\"\]" /etc/sbox-dash/config.toml || fail "dashboard allowed_hosts: $(grep allowed_hosts /etc/sbox-dash/config.toml)"
python3 -c 'import json; d = json.load(open("/run/sbox-pack/docker-status.json")); assert d["docker"] is True and "containers" in d, d' || fail "docker-status.json"
/opt/sbox-pack/scripts/sbox-health >/dev/null 2>&1
python3 -c 'import json; d = json.load(open("/run/sbox-pack/health.json")); assert d["wireguard"]["interface"] == "wg1000" and [p["name"] for p in d["wireguard"]["peers"]] == ["seed"] and "fail2ban" in d, d' || fail "health.json has no WireGuard/fail2ban data"
install -d -o sboxdash -g sboxdash -m 0750 /var/lib/sbox-dash
runuser -u sboxdash -- python3 -I /opt/sbox-pack/dashboard/sbox_dash.py --config /etc/sbox-dash/config.toml >/tmp/dash.log 2>&1 &
for i in $(seq 50); do curl -s -o /dev/null http://127.0.0.1:8333/panel/ && break; sleep 0.2; done
D="https://$host/panel"
dw() { acurl -b /root/authelia.cookies "$@"; }
an() { acurl -o /dev/null -w '%{http_code} %{redirect_url}' "$@"; }
case "$(an "$D/")" in "302 https://$host/authelia/"*) ;; *) fail "/panel/ without a login: $(an "$D/")" ;; esac
case "$(an "$D/api/overview")" in "302 https://$host/authelia/"*) ;; *) fail "/panel/api without a login: $(an "$D/api/overview")" ;; esac
[ "$(an "$D")" = "301 https://$host/panel/" ] || fail "/panel: $(an "$D")"
hdr=$(dw -D - -o /tmp/panel.html "$D/")
printf '%s' "$hdr" | head -n 1 | grep -q ' 200' && grep -q '<title>sbox dashboard</title>' /tmp/panel.html || fail "/panel/ with Authelia session: $(printf '%s' "$hdr" | head -n 1)"
printf '%s' "$hdr" | grep -qi "^content-security-policy: default-src 'none'; script-src 'sha256-" || fail "no CSP on /panel/"
dw "$D/api/overview" | python3 -c 'import json, sys; o = json.load(sys.stdin); u = [s["unit"] for s in o["services"]]; assert "authelia.service" in u and "vsftpd.service" in u and "rtorrent@seed.service" not in u and "wg-quick@wg1000.service" in u and o["memory"]["total"] > 0, u; assert [l["path"] for l in o["links"]] == ["/speedtest/"], o["links"]' || fail "overview API (services, app links)"
post() { dw -s -o /tmp/post.out -w '%{http_code}' -X POST -H 'Content-Type: application/json' "$@"; }
[ "$(post -H 'X-Sbox-Dash: 1' -H "Origin: https://evil.example" -d '{"unit":"vsftpd.service","action":"restart"}' "$D/api/action")" = 403 ] || fail "foreign Origin accepted"
[ "$(post -H 'X-Sbox-Dash: 1' -H "Origin: https://$host" -d '{"unit":"ssh.service","action":"stop"}' "$D/api/action")" = 403 ] || fail "non-whitelisted unit accepted"
[ "$(post -H 'X-Sbox-Dash: 1' -H "Origin: https://$host" -d '{"unit":"authelia.service","action":"stop"}' "$D/api/action")" = 403 ] || fail "authelia stop accepted"
post -H 'X-Sbox-Dash: 1' -H "Origin: https://$host" -d '{"unit":"vsftpd.service","action":"restart"}' "$D/api/action" >/dev/null
# No systemd in the container: systemctl fails, but sudo let it run.
if grep -qi 'password is required' /tmp/post.out || ! grep -q "seed restart vsftpd.service" /tmp/dash.log; then cat /tmp/post.out /tmp/dash.log; fail "the whitelisted action did not reach systemctl via sudo"; fi
pkill -u sboxdash -f sbox_dash.py
ok "dashboard: sboxdash (nologin), sudoers 0440 (authelia restart-only), /panel behind Authelia with CSP, API, CSRF/whitelist refusals, action via sudo logged with X-Remote-User"

# rtorrent app (a container): no Docker daemon here, so `docker` is a stub that
# logs; everything else is the real install script.
mkdir -p /tmp/stubbin && printf '%s\n' '#!/bin/sh' 'echo "docker $*" >>/tmp/docker.log' >/tmp/stubbin/docker && chmod 0755 /tmp/stubbin/docker
PATH=/tmp/stubbin:$PATH sbox install rtorrent >/tmp/rt.out 2>&1 || { tail -n 20 /tmp/rt.out; fail "sbox install rtorrent"; }
grep -q '== .* · sbox install rtorrent (local) ==' /home/seed/install_log.txt && grep -q "^- rtorrent app done: https://" /home/seed/install_log.txt || fail "sbox install rtorrent left no notes: $(tail -n 5 /home/seed/install_log.txt)"
[ -f /var/lib/sbox-pack/installed/rtorrent ] || fail "rtorrent is not marked installed"
grep -q 'compose up -d rtorrent' /tmp/docker.log || fail "the container was not started: $(cat /tmp/docker.log)"
grep -q '^  rtorrent:$' /home/seed/docker/docker-compose.yml && grep -q '"61963:61963" # public:' /home/seed/docker/docker-compose.yml || fail "compose file lacks the rtorrent service"
grep -q '^COMPOSE_PROFILES=.*rtorrent' /home/seed/docker/.env || fail "rtorrent profile not enabled"
grep -A2 '^\[\[links\]\]' /etc/sbox-dash/config.toml | grep -qx 'path = "/rutorrent/"' || fail "the dashboard has no ruTorrent link after install: $(grep -A3 links /etc/sbox-dash/config.toml)"
rc=/home/seed/docker/rtorrent/data/rtorrent/.rtorrent.rc
grep -qx 'directory.default.set = /home/seed/torrents/rtorrent/' $rc && grep -qx 'dht.mode.set = auto' $rc && grep -qx 'protocol.pex.set = no' $rc && grep -qx 'throttle.min_peers.normal.set = 1' $rc && grep -qx 'throttle.max_peers.seed.set = -1' $rc && grep -qx 'throttle.max_downloads.global.set = 0' $rc && grep -qx 'system.file.allocate.set = 1' $rc && grep -qx 'pieces.hash.on_completion.set = no' $rc && grep -qx '#pieces.hash.on_completion.set = yes' $rc && grep -qx 'protocol.encryption.set = handshake_prefer,stream_allow' $rc && grep -qx '#protocol.encryption.set = allow_incoming,try_outgoing,enable_retry' $rc && grep -qx '#throttle.max_peers.normal.set = 100' $rc && grep -qx '#protocol.pex.set = yes' $rc && grep -qx '#trackers.use_udp.set = yes' $rc && ! grep -q '^trackers.use_udp' $rc && grep -Eqx 'pieces.memory.max.set = [0-9]+M' $rc || fail ".rtorrent.rc seed: $(cat $rc)"
pieces=$(sed -n 's/^pieces\.memory\.max\.set = \([0-9]*\)M$/\1/p' $rc)
[ "${pieces:-0}" -ge 256 ] && [ "$pieces" -le 1024 ] || fail "pieces.memory.max.set is ${pieces:-missing} M, not 256-1024"
[ ! -e /home/seed/recommendations.txt ] || fail "the fresh rTorrent seed gets recommendations: $(cat /home/seed/recommendations.txt)"
# A setting of the user's brings ~/recommendations.txt (0600, theirs); it goes
# again once the file is in order, and a file sbox-pack did not write stays.
rec=/home/seed/recommendations.txt
recw() { bash -c 'SBOX_ROOT=/opt/sbox-pack; source $SBOX_ROOT/scripts/lib/common.sh; sbox_recommendations_write' >/tmp/rec.out 2>&1 || { cat /tmp/rec.out; fail "sbox_recommendations_write"; }; }
cp -p $rc /tmp/rc.seed
printf '%s\n' 'pieces.memory.max.set = 2000M' >>$rc
recw
grep -q '(now: 2000M)' $rec && [ "$(stat -c '%a %U' $rec)" = "600 seed" ] || fail "~/recommendations.txt: $(ls -l $rec; cat /tmp/rec.out)"
cat /tmp/rc.seed >$rc
recw
[ ! -e $rec ] || fail "~/recommendations.txt stays although nothing is left to do"
echo mine >$rec
recw
[ "$(cat $rec)" = mine ] || fail "a user's own ~/recommendations.txt was removed"
rm -f $rec /tmp/rc.seed
grep -q "^\$topDirectory = '/home/seed/torrents/';" /home/seed/docker/rtorrent/data/rutorrent/conf/users/seed/config.php || fail "ruTorrent user config"
[ "$(stat -c '%a %U' /home/seed/docker/rtorrent/data/rtorrent/.rtorrent.rc /home/seed/torrents/rtorrent /home/seed/rwatch | sort -u | paste -sd,)" = "600 seed,750 seed" ] || fail "rtorrent files/dirs: $(stat -c '%a %U %n' $rc /home/seed/torrents/rtorrent /home/seed/rwatch)"
[ ! -s /home/seed/docker/rtorrent/passwd/rutorrent.htpasswd ] && [ "$(stat -c '%a %U' /home/seed/docker/rtorrent/passwd/rutorrent.htpasswd)" = "600 seed" ] || fail "rutorrent.htpasswd should be 0 bytes 0600 (Authelia guards /rutorrent/)"
for f in rpc webdav; do
  cmp -s /etc/htpasswd.d/htpasswd.seed /home/seed/docker/rtorrent/passwd/$f.htpasswd && [ "$(stat -c '%a %U' /home/seed/docker/rtorrent/passwd/$f.htpasswd)" = "600 seed" ] || fail "$f.htpasswd is not a 0600 copy of the login"
done
[ -f /etc/nginx/conf.d/sbox-rutorrent.conf ] && [ -f /etc/nginx/apps/rtorrent.conf ] && nginx -t 2>/dev/null || fail "rtorrent nginx files"
# Migration 0051: an existing server without the two files gets them.
rm -f /etc/sysctl.d/63-sbox-vm.conf /etc/udev/rules.d/69-sbox-readahead.rules
bash /opt/sbox-pack/scripts/migrations/0051-vm-hdd-tuning.sh >/tmp/m51.out 2>&1 || { cat /tmp/m51.out; fail "migration 0051"; }
[ -f /etc/sysctl.d/63-sbox-vm.conf ] && [ -f /etc/udev/rules.d/69-sbox-readahead.rules ] || fail "migration 0051 did not install its files"
bash /opt/sbox-pack/scripts/migrations/0051-vm-hdd-tuning.sh >/dev/null 2>&1 || fail "migration 0051 is not idempotent"
# Migration 0052: an existing server's older socket buffer file is replaced.
sed '/netdev_max_backlog/d' /opt/sbox-pack/sysctl/61-sbox-net-buffers.conf >/etc/sysctl.d/61-sbox-net-buffers.conf
bash /opt/sbox-pack/scripts/migrations/0052-net-backlog.sh >/tmp/m52.out 2>&1 || { cat /tmp/m52.out; fail "migration 0052"; }
cmp -s /opt/sbox-pack/sysctl/61-sbox-net-buffers.conf /etc/sysctl.d/61-sbox-net-buffers.conf || fail "migration 0052 did not install the socket buffer file"
bash /opt/sbox-pack/scripts/migrations/0052-net-backlog.sh >/dev/null 2>&1 || fail "migration 0052 is not idempotent"
# Migration 0053: an existing server's file with swappiness 1 is replaced, with
# the undo steps for ~/rollback_steps.txt.
sed 's/^vm.swappiness = 0$/vm.swappiness = 1/' /opt/sbox-pack/sysctl/63-sbox-vm.conf >/etc/sysctl.d/63-sbox-vm.conf
rm -f /tmp/rb53
SBOX_ROLLBACK_EXTRA=/tmp/rb53 bash /opt/sbox-pack/scripts/migrations/0053-vm-swappiness-zero.sh >/tmp/m53.out 2>&1 || { cat /tmp/m53.out; fail "migration 0053"; }
cmp -s /opt/sbox-pack/sysctl/63-sbox-vm.conf /etc/sysctl.d/63-sbox-vm.conf || fail "migration 0053 did not install the VM sysctl file"
grep -q 'vm.swappiness=1' /tmp/rb53 && grep -q 'migrations/0053-vm-swappiness-zero.sh' /tmp/rb53 || fail "migration 0053's undo steps: $(cat /tmp/rb53 2>&1)"
bash /opt/sbox-pack/scripts/migrations/0053-vm-swappiness-zero.sh >/dev/null 2>&1 || fail "migration 0053 is not idempotent"
# Migration 0020: an existing server gets the current cross-site map (add-ons
# allowed). The copy from before is simulated by dropping those lines.
grep -v 'extension://' /etc/nginx/conf.d/sbox-rutorrent.conf >/tmp/rut-old.conf && cp /tmp/rut-old.conf /etc/nginx/conf.d/sbox-rutorrent.conf
! grep -q 'extension://' /etc/nginx/conf.d/sbox-rutorrent.conf || fail "test setup: the old map still allows add-ons"
bash /src/src/scripts/migrations/0020-rutorrent-addons.sh >/tmp/m20.out 2>&1 || { cat /tmp/m20.out; fail "migration 0020 failed"; }
cmp -s /opt/sbox-pack/nginx/conf.d/sbox-rutorrent.conf /etc/nginx/conf.d/sbox-rutorrent.conf && nginx -t 2>/dev/null || fail "migration 0020 did not install the current sbox-rutorrent.conf"
bash /src/src/scripts/migrations/0020-rutorrent-addons.sh >/dev/null 2>&1 || fail "migration 0020 is not idempotent"
[ "$(acurl -o /dev/null -w '%{http_code}' "https://$host/rutorrent/")" = 302 ] || fail "/rutorrent/ without Authelia login"
# ruTorrent add-only door (/rtorrent-add/php/addtorrent.php) with dedicated token:
# enabled by default, credentials in ~/rtorrent-door.txt (0600 seed, never master pw).
door_txt=/home/seed/rtorrent-door.txt
[ "$(stat -c '%a %U' "$door_txt")" = "600 seed" ] && [ "$(stat -c '%a %U %G' /etc/htpasswd.d/rtorrent-add)" = "640 root www-data" ] || fail "rtorrent add-door file perms"
door_tok=$(awk '/^  Password:[[:space:]]+/ { print $2; exit }' "$door_txt")
[ "${#door_tok}" -ge 20 ] && [ "$door_tok" != "$(cat /root/pw)" ] || fail "rtorrent add-door token invalid or equals master password"
if grep -rqsF "$door_tok" /var/log/sbox-pack /home/seed/install_log.txt; then fail "rtorrent add-door token leaked to logs"; fi
python3 -c '
import http.server
class H(http.server.BaseHTTPRequestHandler):
    def reply(self):
        n = int(self.headers.get("Content-Length") or 0)
        if n: self.rfile.read(n)
        body = ("ok auth=" + self.headers.get("Authorization", "")).encode()
        self.send_response(200); self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
    do_GET = do_POST = reply
    def log_message(self, *a): pass
http.server.HTTPServer(("127.0.0.1", 8080), H).serve_forever()' &
door_pid=$!
sleep 1
dfail() { kill "$door_pid" 2>/dev/null || true; fail "$@"; }
[ "$(acurl -o /dev/null -w '%{http_code}' "https://$host/rtorrent-add/php/addtorrent.php")" = 401 ] || dfail "add-door without token"
[ "$(acurl -u "seed:$(cat /root/pw)" -o /dev/null -w '%{http_code}' -X POST --data x=1 "https://$host/rtorrent-add/php/addtorrent.php")" = 401 ] || dfail "add-door accepted master password"
[ "$(acurl -u "seed:${door_tok}" -H 'Origin: moz-extension://0b1c2d3e-4f50-6172-8394-a5b6c7d8e9f0' -X POST --data x=1 "https://$host/rtorrent-add/php/addtorrent.php")" = "ok auth=" ] || dfail "add-door valid POST from extension failed"
# Rapid batch clicks (8 POST+GET pairs = 16 requests) must not hit limit_req.
for _i in 1 2 3 4 5 6 7 8; do
  [ "$(acurl -u "seed:${door_tok}" -o /dev/null -w '%{http_code}' -H 'Origin: moz-extension://0b1c2d3e-4f50-6172-8394-a5b6c7d8e9f0' -X POST --data x=1 "https://$host/rtorrent-add/php/addtorrent.php")" = 200 ] || dfail "add-door burst POST $_i rate-limited"
  [ "$(acurl -u "seed:${door_tok}" -o /dev/null -w '%{http_code}' "https://$host/rtorrent-add/php/addtorrent.php?result[]=Success")" = 200 ] || dfail "add-door burst GET $_i rate-limited"
done
[ "$(acurl -u "seed:${door_tok}" -o /dev/null -w '%{http_code}' -H 'Origin: https://evil.example' -X POST --data x=1 "https://$host/rtorrent-add/php/addtorrent.php")" = 403 ] || dfail "add-door allowed cross-site POST"
[ "$(acurl -u "seed:${door_tok}" -o /dev/null -w '%{http_code}' -X DELETE "https://$host/rtorrent-add/php/addtorrent.php")" = 403 ] || dfail "add-door allowed DELETE"
[ "$(acurl -u "seed:${door_tok}" -o /dev/null -w '%{http_code}' "https://$host/rtorrent-add/")" = 404 ] || dfail "add-door exposed /rtorrent-add/"
sbox rtorrent add-door status | grep -q 'enabled' || dfail "add-door status not enabled"
sbox rtorrent add-door rotate >/tmp/door-rot.out 2>&1 || dfail "add-door rotate"
door_tok2=$(awk '/^  Password:[[:space:]]+/ { print $2; exit }' "$door_txt")
[ -n "$door_tok2" ] && [ "$door_tok2" != "$door_tok" ] || dfail "add-door rotate did not change token"
[ "$(acurl -u "seed:${door_tok}" -o /dev/null -w '%{http_code}' -X POST --data x=1 "https://$host/rtorrent-add/php/addtorrent.php")" = 401 ] || dfail "old add-door token still works"
[ "$(acurl -u "seed:${door_tok2}" -H 'Origin: moz-extension://0b1c2d3e-4f50-6172-8394-a5b6c7d8e9f0' -X POST --data x=1 "https://$host/rtorrent-add/php/addtorrent.php")" = "ok auth=" ] || dfail "rotated add-door token refused"
sbox rtorrent add-door off >/dev/null 2>&1 || dfail "add-door off"
sleep 1
[ ! -e /etc/nginx/apps/rtorrent-add.conf ] && [ ! -e /etc/htpasswd.d/rtorrent-add ] && [ ! -e "$door_txt" ] || dfail "add-door off left files behind"
[ "$(acurl -o /dev/null -w '%{http_code}' "https://$host/rtorrent-add/php/addtorrent.php")" = 404 ] || dfail "add-door still reachable after off"
sbox rtorrent add-door on >/dev/null 2>&1 || dfail "add-door on"
[ -f /etc/nginx/apps/rtorrent-add.conf ] && [ -f "$door_txt" ] || dfail "add-door on did not restore files"
kill "$door_pid" 2>/dev/null || true
rm -f /tmp/door-rot.out
ok "rtorrent add-door: dedicated token in ~/rtorrent-door.txt (0600), exact-path POST/GET only, CSRF+404 enforced, rotate/off/on"
# A changed login reaches rpc.htpasswd with the next install run.
cp -p /etc/htpasswd.d/htpasswd.seed /tmp/ht.bak && printf 'seed:$2y$05$changedchangedchangedchangedchangedchangedchangedcha\n' >/etc/htpasswd.d/htpasswd.seed
PATH=/tmp/stubbin:$PATH sbox install cli-tools >/dev/null 2>&1
grep -q changed /home/seed/docker/rtorrent/passwd/rpc.htpasswd || fail "the htpasswd copies did not follow the login"
cp -p /tmp/ht.bak /etc/htpasswd.d/htpasswd.seed && PATH=/tmp/stubbin:$PATH sbox install cli-tools >/dev/null 2>&1
# Migration 0034: simulate a pre-Authelia server (no users_database.yml,
# retired panel-login.conf, non-empty rutorrent.htpasswd) and verify migration
# converts the $2y$ htpasswd hash into users_database.yml cleanly.
rm -f /etc/authelia/users_database.yml
touch /etc/nginx/apps/panel-login.conf /etc/nginx/apps/panel-logout.conf /etc/nginx/conf.d/sbox-panel.conf
cp /etc/htpasswd.d/htpasswd.seed /home/seed/docker/rtorrent/passwd/rutorrent.htpasswd
bash /src/src/scripts/migrations/0034-authelia.sh >/tmp/m34.out 2>&1 || { cat /tmp/m34.out; fail "migration 0034 failed"; }
[ -f /etc/authelia/users_database.yml ] && grep -qF "password: '\$2b\$" /etc/authelia/users_database.yml || fail "migration 0034 did not migrate bcrypt hash"
[ ! -e /etc/nginx/apps/panel-login.conf ] && [ ! -e /etc/nginx/apps/panel-logout.conf ] && [ ! -e /etc/nginx/conf.d/sbox-panel.conf ] || fail "migration 0034 left retired panel-login files"
[ ! -s /home/seed/docker/rtorrent/passwd/rutorrent.htpasswd ] || fail "migration 0034 did not empty rutorrent.htpasswd"
nginx -t 2>/dev/null || fail "migration 0034 broke nginx -t"
# sudo sbox passwd <master>: updates Linux login, Authelia Argon2id hash,
# htpasswd, and ruTorrent rpc/webdav copies; the old one nowhere; never logged.
shadow_ok() { perl -e 'chomp(my $p = <STDIN>); exit(crypt($p, $ARGV[0]) eq $ARGV[0] ? 0 : 1)' "$(getent shadow seed | cut -d: -f2)"; }
ht_ok() { htpasswd -v -i /etc/htpasswd.d/htpasswd.seed seed >/dev/null 2>&1; }
authelia_pw_ok() {
  local h
  h=$(sed -n "s/^[[:space:]]*password: '\(.*\)'$/\1/p" /etc/authelia/users_database.yml | head -n 1)
  authelia crypto hash validate --password "$(cat)" "$h" 2>/dev/null | grep -qx 'The password matches the digest.'
}
authelia_pw_ok </root/pw || fail "migrated Authelia bcrypt hash did not verify master password"
( umask 077; printf 'n3w-%s\n' "$(head -c 18 /dev/urandom | base64 | tr -d '/+=')" >/root/newpw )
PATH=/tmp/stubbin:$PATH sbox passwd seed --password-stdin </root/newpw >/tmp/mp.out 2>&1 || { tail -n 20 /tmp/mp.out; fail "sbox passwd seed"; }
shadow_ok </root/newpw && ! shadow_ok </root/pw || fail "the Linux login did not get the new master password"
ht_ok </root/newpw && ! ht_ok </root/pw || fail "htpasswd did not get the new master password"
authelia_pw_ok </root/newpw && ! authelia_pw_ok </root/pw || fail "Authelia users_database.yml did not get the new master password"
grep -qF "password: '\$argon2id\$" /etc/authelia/users_database.yml || fail "sbox passwd did not upgrade Authelia hash to Argon2id"
[ "$(stat -c '%a %U %G' /etc/htpasswd.d/htpasswd.seed)" = "640 root www-data" ] || fail "htpasswd is $(stat -c '%a %U %G' /etc/htpasswd.d/htpasswd.seed) after sbox passwd"
for f in rpc webdav; do
  cmp -s /etc/htpasswd.d/htpasswd.seed /home/seed/docker/rtorrent/passwd/$f.htpasswd || fail "ruTorrent's $f.htpasswd did not follow the new master password"
done
[ ! -s /home/seed/docker/rtorrent/passwd/rutorrent.htpasswd ] || fail "rutorrent.htpasswd became non-empty after sbox passwd"
grep -q 'Change by hand: programs elsewhere that log in as seed' /home/seed/install_log.txt || { tail -n 8 /home/seed/install_log.txt; fail "sbox passwd seed: no list of what to change by hand"; }
if grep -rqsF -f /root/newpw /var/log/sbox-pack /etc/sbox-pack /etc/htpasswd.d /etc/authelia /tmp/mp.out /home/seed/install_log.txt; then fail "the new master password was written somewhere"; fi
if ls -d /run/sbox-pack-pw.* >/dev/null 2>&1; then fail "the held password was left in /run"; fi
PATH=/tmp/stubbin:$PATH sbox passwd seed --password-stdin </root/newpw >/tmp/mp.out 2>&1 && grep -q 'That is the current password of seed' /tmp/mp.out && shadow_ok </root/newpw || { tail -n 20 /tmp/mp.out; fail "sbox passwd seed with the current password"; }
PATH=/tmp/stubbin:$PATH sbox passwd seed --password-stdin </root/pw >/tmp/mp.out 2>&1 && shadow_ok </root/pw && ht_ok </root/pw && authelia_pw_ok </root/pw || { tail -n 20 /tmp/mp.out; fail "sbox passwd seed back to the old password"; }
cmp -s /etc/htpasswd.d/htpasswd.seed /home/seed/docker/rtorrent/passwd/rpc.htpasswd || fail "ruTorrent's copy did not follow the second change"
rm -f /root/newpw /root/authelia.cookies
kill "$AUTHELIA_PID" 2>/dev/null || true
ok "sbox passwd <master> + migration 0034: Linux, Authelia (bcrypt migration -> Argon2id), and ruTorrent rpc/webdav updated"
PATH=/tmp/stubbin:$PATH sbox remove rtorrent >/tmp/rt2.out 2>&1 || { cat /tmp/rt2.out; fail "sbox remove rtorrent"; }
[ ! -e /etc/nginx/conf.d/sbox-rutorrent.conf ] && [ ! -e /etc/nginx/apps/rtorrent.conf ] && [ ! -e /etc/nginx/apps/rtorrent-add.conf ] && [ -f $rc ] || fail "remove: nginx files left, or config deleted"
grep -q 'compose stop rtorrent' /tmp/docker.log || fail "remove: container not stopped"
rm -rf /tmp/stubbin /tmp/docker.log /tmp/ht.bak
ok "rtorrent (container): compose service with public 61963, seeds with the home paths, 0600 copies of the login that follow it, nginx files, 401, remove"

# No .bak copies anywhere; a hand edit is copied to ~/backup/<date>/<path>
# before sbox-pack replaces the file, with a notice.
if find /etc /home/seed -name '*.bak-20*' 2>/dev/null | grep -q .; then fail "a .bak copy exists: $(find /etc /home/seed -name '*.bak-20*' | head -n 3)"; fi
grep -q '  /etc/vsftpd.conf$' /var/lib/sbox-pack/files.sha256 || fail "vsftpd.conf is not recorded in files.sha256"
printf '%s\n' '# my own edit' >>/etc/vsftpd.conf
# --reinstall runs only the named app again, not base (SSH port question) or
# the other installed apps it needs.
sbox install vsftpd --reinstall >/tmp/edit.out 2>&1 </dev/null || { tail -n 20 /tmp/edit.out; fail "sbox install vsftpd --reinstall"; }
grep -q '^base is already installed\.' /tmp/edit.out && grep -q '^Installing vsftpd\.' /tmp/edit.out && ! grep -q '^Installing base\.' /tmp/edit.out ||
  { grep -i 'install' /tmp/edit.out | head; fail "--reinstall ran more than the named app"; }
saved=/home/seed/backup/$(date +%Y-%m-%d)/etc/vsftpd.conf
[ -f "$saved" ] && grep -q '^# my own edit$' "$saved" || fail "the edited vsftpd.conf was not saved to ~/backup: $(ls -R /home/seed/backup 2>&1 | head)"
[ "$(stat -c '%a %U' "$saved")" = "600 seed" ] && [ "$(stat -c '%a %U' /home/seed/backup)" = "700 seed" ] || fail "~/backup permissions: $(stat -c '%a %U %n' /home/seed/backup "$saved")"
if grep -q '^# my own edit$' /etc/vsftpd.conf; then fail "vsftpd.conf was not replaced"; fi
grep -q "You had changed /etc/vsftpd.conf" /tmp/edit.out && grep -q "diff -u $saved /etc/vsftpd.conf" /tmp/edit.out || { cat /tmp/edit.out; fail "no notice about the saved edit"; }
bash /opt/sbox-pack/scripts/install/vsftpd.sh >/tmp/edit2.out 2>&1
if grep -q "You had changed" /tmp/edit2.out; then fail "an unchanged file was reported as edited"; fi
ok "edits: no .bak files; a hand-edited vsftpd.conf is saved to ~/backup/<date>/etc/ (0600, ~/backup 0700) with a notice, then replaced"

bash /src/install.sh --local </dev/null >/tmp/out2 2>/tmp/err2
st=$?
[ "$st" -eq 0 ] && grep -q 'already installed. Refreshing' /tmp/err2 || { cat /tmp/err2; fail "second run: status $st"; }
[ -d /opt/sbox-pack.prev ] || fail "the second run kept no previous copy"
[ "$(getent passwd | grep -c '^seed:')" = 1 ] || fail "the second run touched the user"
ok "second run only refreshes"

sbox remove docker >/tmp/out3 2>&1 || { cat /tmp/out3; fail "sbox remove docker"; }
if id -nG seed | tr ' ' '\n' | grep -qx docker; then fail "seed is still in group docker"; fi
[ ! -e /var/lib/sbox-pack/installed/docker ] || fail "the docker marker is still there"
[ -f /home/seed/docker/.env ] && [ -f /etc/docker/daemon.json ] || fail "remove without --purge deleted config"
ok "sbox remove docker: seed out of group docker, config kept"

key=$(sha256sum </etc/wireguard/wg1000.key)
sbox remove wireguard >/tmp/out4 2>&1 || { cat /tmp/out4; fail "sbox remove wireguard"; }
[ ! -e /etc/sbox-pack/nftables.d/wireguard.nft ] && [ ! -e /etc/sysctl.d/90-sbox-forward.conf ] || fail "remove left the fragment or the sysctl file"
grep -q '^# Fragments: none$' /etc/sbox-pack/pending/nftables.conf || fail "the firewall still names the fragment"
if grep -q '51000' /etc/sbox-pack/pending/nftables.conf; then fail "51000 still open"; fi
sbox install wireguard >/tmp/out5 2>&1 || { cat /tmp/out5; fail "sbox install wireguard again"; }
# The runtime line: last for a command that does work, none for sbox list.
tail -n 1 /tmp/out5 | grep -Eq '^sbox install wireguard: done in [0-9]+ s\.$|^sbox install wireguard: done in [0-9]+ min [0-9]{2} s\.$' || { tail -n 3 /tmp/out5; fail "no runtime line after sbox install"; }
if sbox list 2>&1 | grep -q 'done in'; then fail "sbox list printed a runtime line"; fi
[ "$key" = "$(sha256sum </etc/wireguard/wg1000.key)" ] && grep -q 'Name = seed' /etc/wireguard/wg1000.conf || fail "reinstall did not keep the server key and peer"
ok "sbox remove wireguard: port, fragment and sysctl gone, keys kept; reinstall brings back the same server"
SBOX_NONINTERACTIVE=1 SBOX_PURGE_CONFIRM=yes sbox remove dashboard --purge </dev/null >/tmp/out6 2>&1 || { cat /tmp/out6; fail "sbox remove dashboard --purge"; }
[ ! -e /etc/sudoers.d/sbox-dash ] && [ ! -e /etc/nginx/apps/panel.conf ] || fail "remove left the sudo rule or /panel"
for f in apps/panel-login.conf apps/panel-logout.conf apps/panel-redirect.conf conf.d/sbox-panel.conf; do
  [ ! -e /etc/nginx/$f ] || fail "remove left /etc/nginx/$f"
done
if grep -q 'installed by sbox-pack' /etc/vnstat.conf; then fail "--purge kept sbox-pack's vnstat.conf"; fi
vnstat --showconfig | grep -qx ';MaxBandwidth 1000' || fail "Debian's vnstat.conf is not back: $(vnstat --showconfig | grep -i bandwidth)"
ok "sbox remove dashboard --purge: sudo rule and /panel gone, Debian's vnstat.conf back"
INNER

# --- full: a real WireGuard tunnel ------------------------------------------
# Two containers on their own Docker network: "srv" runs sbox-wg-install.sh
# setup and loads the rendered firewall (forward policy drop, masquerade);
# "peer" brings up the first peer's client config by hand (wg-quick would
# write a sysctl a container may not) and reaches 1.1.1.1 only through the
# tunnel. Needs the host's wireguard kernel module; skipped without it.
printf 'WireGuard tunnel between two %s containers\n' "${IMAGE}"
net="sbox-wg-test-$$"
share="${work}/share"
install -d -m 0777 "${share}"
docker network create "${net}" >/dev/null
trap 'docker rm -f "${net}-srv" >/dev/null 2>&1 || true; docker network rm "${net}" >/dev/null 2>&1 || true; rm -rf "${work}"' EXIT
docker run -d --name "${net}-srv" --network "${net}" --cap-add NET_ADMIN --sysctl net.ipv4.ip_forward=1 \
  -v "${src}:/src:ro" -v "${share}:/share" "${IMAGE}" bash -c '
set -u
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq >/dev/null && apt-get install -y -qq wireguard-tools nftables python3 iproute2 >/dev/null || { echo "apt failed" >/share/srv.fail; exit 1; }
if ! ip link add wgprobe type wireguard 2>/dev/null; then touch /share/skip; exit 0; fi
ip link del wgprobe
cp -a /src/src /opt/sbox-pack && useradd -m seed
mkdir -p /etc/sbox-pack /var/lib/sbox-pack/installed && printf "SBOX_MASTER=seed\n" >/etc/sbox-pack/sbox.conf
touch /var/lib/sbox-pack/installed/nftables /var/lib/sbox-pack/installed/wireguard
SBOX_NONINTERACTIVE=1 bash /opt/sbox-pack/wireguard/sbox-wg-install.sh setup >/share/srv.log 2>&1 || { echo setup >/share/srv.fail; exit 1; }
. /opt/sbox-pack/scripts/lib/common.sh
SBOX_ROOT=/opt/sbox-pack sbox_firewall_render /root/nft.conf >/dev/null 2>&1
nft add table ip filter && nft -f /root/nft.conf || { echo nft >/share/srv.fail; exit 1; }
# Checked right after loading: nothing changes the rules afterwards.
nft list chain inet sbox forward >/root/fwd.txt 2>&1
grep -q "policy drop" /root/fwd.txt || { { echo "forward policy:"; cat /root/fwd.txt; } >/share/srv.fail; exit 1; }
wg-quick up wg1000 >>/share/srv.log 2>&1 || { echo wg-quick >/share/srv.fail; exit 1; }
install -m 0644 /etc/sbox-pack/wireguard/seed.conf /share/client.conf
touch /share/ready
for i in $(seq 90); do [ -f /share/done ] && break; sleep 1; done
' >/dev/null
docker run --rm --network "${net}" --cap-add NET_ADMIN -v "${share}:/share" "${IMAGE}" bash -c '
set -u
fail() { printf "FAIL: %s\n" "$*"; touch /share/done; exit 1; }
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq >/dev/null && apt-get install -y -qq wireguard-tools iproute2 iputils-ping >/dev/null || fail "apt in the peer"
for i in $(seq 180); do [ -f /share/ready ] || [ -f /share/skip ] || [ -f /share/srv.fail ] && break; sleep 1; done
[ ! -f /share/skip ] || { printf "skip: no wireguard kernel module on this host\n"; exit 0; }
[ ! -f /share/srv.fail ] || fail "server: $(cat /share/srv.fail)"
[ -f /share/ready ] || fail "the server did not come up"
grep -v "^DNS" /share/client.conf >/etc/wireguard/wgc.conf && chmod 600 /etc/wireguard/wgc.conf
addr=$(awk -F" = " "\$1 == \"Address\" { print \$2 }" /etc/wireguard/wgc.conf)
ip link add wgc type wireguard && wg setconf wgc <(wg-quick strip wgc) && ip addr add "$addr" dev wgc && ip link set wgc up || fail "peer interface"
ip route add 1.1.1.1/32 dev wgc
ping -c 3 -W 3 1.1.1.1 >/dev/null || fail "no ping to 1.1.1.1 through the exit"
wg show wgc latest-handshakes | awk "{ exit !(\$2 > 0) }" || fail "no handshake"
touch /share/done
printf "ok: WireGuard: the first peer reaches the internet through wg1000, forward chain (policy drop) and masquerade\n"
'
sleep 2
[[ ! -f "${share}/srv.fail" ]] || { printf 'FAIL: server: %s\n' "$(cat "${share}/srv.fail")" >&2; exit 1; }
