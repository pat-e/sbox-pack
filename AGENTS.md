# AGENTS.md — instructions for coding agents

**If `readme_bot.md` exists locally, read it first; it holds the full private brief** (it is gitignored, never commit it, and never copy its personal details into public files).
If `private/inventory.md` exists, it is a private reference of an older server; use it only to pick apps and defaults.
Then read [README.md](README.md) (public description). **Do not guess paths, ports or unit names**: if the brief doesn't say, ask.

sbox-pack is a **fresh-install helper for Debian 13**: `install.sh` + whiptail TUI + the `sbox` manager. It always starts from a freshly installed Debian 13. It never removes, replaces or migrates software on an existing system, and it does not support Debian 12.

## Workflow

- Every change is a reviewed pull request with passing checks (`scripts/check.sh`). Nothing reaches a server except through a **release tag**.
- Explain the *mechanism* in comments and PR text (what a file does, who reads it, when it takes effect). Skip the obvious.
- Ship whole files from the repo (templates). Never edit config files in place with `sed`.
- Before changing any file that already exists on the target (e.g. a Debian default), the script makes `<file>.bak-YYYY-MM-DD`.
- Scripts never touch the sudo configuration of existing users. The only sudo change is the TUI adding the newly created master user to group `sudo` (password required, never NOPASSWD).

## Repo layout

```
sbox-pack/
├── README.md, AGENTS.md, LICENSE
├── install.sh                    # stage 1, fetched from a RELEASE TAG (never main): preflight Debian 13 + root, core fetch + checksum check, then exec scripts/install-stage2.sh. Self-contained; carries the two release pins
├── SHA256SUMS, VERSION           # only in the release commit (scripts/release.sh); SHA256SUMS lists every file except install.sh, which carries SHA256SUMS's hash
├── bootstrap/                    # files bootstrap.sh installs: eza/PowerShell deb822 .sources, 20auto-upgrades
├── docs/                         # user guide (later); docs/apps/nginx.md (auth exceptions), docs/apps/ports.md (public ports)
├── nginx/
│   ├── sites/sbox.conf           # 80 → 443 redirect, acme webroot, 443 server
│   ├── snippets/                 # ssl-params.conf, proxy.conf, auth.conf (basic auth include), speedtest.conf, acme-challenge.conf
│   ├── apps/*.conf               # one per location
│   └── conf.d/                   # upstreams, limit_req zones, the local :<port> dev-null server for speedtest uploads
├── letsencrypt/
│   ├── sbox-le-install.sh        # Swizzin-style interactive installer (certbot, webroot, ECDSA); --status/--test
│   └── sbox-deploy               # certbot deploy hook: copy to /etc/nginx/ssl/<host>/, reload nginx, restart vsftpd, write cert.json
├── fail2ban/
│   ├── jail.d/00-sbox-defaults.local, sbox.local, 00-ignoreip.local.example (192.0.2.x only)
│   └── filter.d/nginx-sbox-probe.conf, nginx-sbox-applogin.conf   # + test logs in fail2ban/tests/
├── nftables/nftables.conf        # table inet sbox only, NEVER `flush ruleset`; + apply-with-auto-revert script
├── mdadm/mdadm.conf.snippet, smartd.conf   # PROGRAM, smartd -M exec
├── ssh/sshd_config.d/10-sbox.conf          # AllowUsers <master>, DenyGroups ftponly, PermitRootLogin no (templated)
├── vsftpd/vsftpd.conf            # full file (pinned pasv range, explicit TLS options, local_umask=007, chroot)
├── rtorrent/rtorrent.rc          # template of ~/.rtorrent.rc
├── systemd/
│   ├── rtorrent@.service         # native daemon mode (Type=simple, no screen)
│   ├── sbox-dash.service
│   ├── sbox-docker-status.{service,timer}
│   └── sbox-health.{service,timer}       # mdstat, SMART, cert expiry, failed units → /run/sbox-pack/health.json
├── sudoers/sbox-dash             # whitelist rule, validated with visudo -cf
├── docker/
│   ├── compose.d/<app>.yml       # one fragment per service, each with `profiles: ["<app>"]` (jellyfin default off)
│   ├── daemon.json               # /etc/docker/daemon.json (log rotation, ip-forward-no-drop)
│   ├── .env.example              # PUID, PGID, TZ, paths, COMPOSE_PROFILES. NO secrets
│   └── README.md                 # per-service notes, image choice
├── wireguard/
│   └── sbox-wg-install.sh        # server (fresh|import), peer add|list|remove, --status
├── dashboard/
│   ├── sbox_dash.py              # single-file server (stdlib preferred)
│   ├── static/index.html         # single page, vanilla JS/CSS, no CDN
│   ├── config.example.toml       # whitelist, interface, mounts, paths
│   ├── sample-data/              # fake /proc, vnstat JSON, docker-status.json for local runs
│   └── tests/
├── speedtest/README.md           # how /srv/openspeedtest is fetched/pinned + nginx notes
├── scripts/
│   ├── sbox                      # the manager → /usr/local/sbin/sbox: install|remove|list|update|rollback|adduser|deluser|passwd|users|fixperms; bare = TUI checklist
│   ├── apps.conf                 # app registry: ID, label, type (bare|docker), needs, default on/off, files to fetch
│   ├── lib/common.sh             # shared library (pkg_install via apt-get, log/die, ask/ask_password, sbox_fetch, markers, Compose profiles, backup_file, master_user)
│   ├── install-stage2.sh         # stage 2, run only by install.sh: bootstrap, master user, checklist, app installs
│   ├── install/<app>.sh          # one per app ID (incl. base, docker); idempotent; optional per-app import from --import <dir>/<app>/
│   ├── remove/<app>.sh           # one per app ID; keeps config/data unless --purge
│   ├── update/<app>.sh           # OPTIONAL, only for apps needing more than apt/docker pull on update (e.g. rtorrent, built from source)
│   ├── migrations/NNNN-<topic>.sh   # sbox-pack's own config changes between sbox-pack releases, run once by `sbox update`
│   ├── release.sh                # release commit on a detached HEAD: VERSION, SHA256SUMS, the two pins in install.sh; annotated tag. main keeps the placeholders
│   ├── bootstrap.sh              # base stage run by stage 2: base tools (curl, gnupg, whiptail, sudo), eza/PowerShell sources, unattended-upgrades; --only <section>, --dry-run
│   ├── sbox-compose              # render | diff | install docker/compose.d → ~/docker/docker-compose.yml
│   ├── sbox-f2b-ignore           # list | add | remove → /etc/fail2ban/jail.d/00-ignoreip.local (server-local)
│   ├── sbox-alert                # mdadm PROGRAM / smartd -M exec target → /var/lib/sbox-pack/alerts.json (no mail/push)
│   ├── update-docker.sh          # pull + up -d --remove-orphans + image prune, for the master's ~/docker
│   ├── check.sh                  # runs every check below
│   └── tests/                    # test-registry.sh (library), test-release.sh (release.sh round trip), test-container.sh (install.sh in debian:13; --full = real install)
├── private/                      # gitignored, local only: inventory.md, scan-patterns.txt (check.sh's private-data patterns)
└── .gitignore, .editorconfig, .shellcheckrc
```

On the target: installed copy **`/opt/sbox-pack`** (root-owned, `VERSION` = tag, previous copy `/opt/sbox-pack.prev` for `sbox rollback`), settings `/etc/sbox-pack/sbox.conf` (`SBOX_MASTER`, hostname, tag; no passwords), markers **`/var/lib/sbox-pack/installed/<app>`**, migration markers `/var/lib/sbox-pack/migrations/`, log `/var/log/sbox-pack/install.log`.

## Coding conventions

- **Bash scripts**:
  - `#!/usr/bin/env bash`, `set -Eeuo pipefail`, quote everything, functions in `lower_snake_case`.
  - `--help` text at the top. Exit codes: 0 ok, 1 error, 2 usage.
  - Single-file drop-ins are preferred in general. **Exception: everything under `scripts/` that the installer installs** sources the shared library `scripts/lib/common.sh` **from the installed copy** (`${SBOX_ROOT:-/opt/sbox-pack}/scripts/lib/common.sh`), never from a curl pipe or the CWD. Use `# shellcheck source=scripts/lib/common.sh`. `install.sh` is self-contained until it has fetched the core.
  - Must pass **`shellcheck -x`** (no disabled warnings without a comment saying why) and `bash -n`.
  - Idempotent: running a script twice must be safe.
  - Print what you are about to do. Support `--dry-run` wherever the script changes something.
- **Prefer current native mechanisms over legacy workarounds**: systemd timers over cron; `Type=simple` daemons over `screen` + `KillMode=none`; nftables over iptables scripts; `docker compose` (v2) only; systemd sandboxing (`ProtectSystem=`, `ReadWritePaths=`, `NoNewPrivileges=`) where it doesn't break the app; `install(1)` over `cp && chmod`.
- **Target: Debian 13 only.** Still detect versions instead of hard-coding them (php `php -r 'echo PHP_MAJOR_VERSION.".".PHP_MINOR_VERSION;'`, the php-fpm socket, Python), so Debian point releases and backports don't break anything.
- **Packages:** `pkg_install` / `sbox_pkg_update` (`apt-get`, `DEBIAN_FRONTEND=noninteractive`, `-o DPkg::Lock::Timeout`) for every install/update/upgrade, so a fresh box's apt-daily run doesn't fail the install. No apt-fast (dropped 2026-11-29: an Ubuntu PPA and an extra trusted key on Debian, for little gain on a datacenter link). `purge`/`autoremove`/`apt-mark` may stay plain apt. Extra repos as deb822 `.sources` with keys in `/etc/apt/keyrings/`; a key is installed only by exporting the expected fingerprint from a throwaway keyring.
- **Python** (dashboard): Debian 13's system Python 3.13, **stdlib only** where possible (`http.server.ThreadingHTTPServer`, `json`, `subprocess` with arg lists, `tomllib`). A truly needed dependency is justified in the PR and pinned in a venv under `/opt/sbox-dash/.venv`. Type hints, `ruff` clean, no `shell=True`, no bare `except:`.
- **Front end**: one HTML file, vanilla JS, local CSS. **No CDN.** No JavaScript frameworks.
- **nginx**: one `location` per file in `nginx/apps/`; auth via `include snippets/auth.conf;`; every location gets a comment saying whether it is authenticated and why; `nginx -t` before every reload.
- **Compose**:
  - **One Compose project: `~/docker/docker-compose.yml`** in the master user's home, generated from `docker/compose.d/*.yml` by `scripts/sbox-compose`. No `version:` key. App configs in `~/docker/<app>/`.
  - **Every service has `profiles: ["<app>"]`.** `sbox install` adds the profile to `COMPOSE_PROFILES` in `~/docker/.env` and runs `docker compose up -d`; `sbox remove` drops it and runs `docker compose stop <svc> && docker compose rm -f <svc>`, keeping `~/docker/<app>/` unless `--purge`. Compose commands run as the master user.
  - Images, in this order of preference (maintainer's decision, 2026-11-29):
    1. **linuxserver.io** (`lscr.io/linuxserver/*`) wherever it has the app: sonarr, prowlarr, sabnzbd, qbittorrent, syncthing, jellyfin (optional), filezilla.
    2. No linuxserver.io image: the image Saltbox uses: `jlesage/jdownloader-2`, `ghcr.io/flaresolverr/flaresolverr`.
    3. Neither: the official image: `filebrowser/filebrowser`, `openspeedtest/latest` (fallback only).
    A new app follows the same order. linuxserver.io's filezilla is a Selkies web desktop with no login of its own and a terminal with passwordless sudo inside the container, so it is reachable only through nginx with basic auth (never `/ftp/` without `auth.conf`).
  - Pin tags or digests for stateful apps (`qbittorrent`, `sonarr`, `jellyfin`). `:latest` is OK for FlareSolverr and JDownloader.
  - `restart: unless-stopped`. **No systemd wrapper units for containers.**
  - `TZ`, `PUID`/`PGID` = the master user, `UMASK=002` (or the image's equivalent).
  - Log rotation globally in `docker/daemon.json`.
- **Docker engine = docker-ce** from download.docker.com (`docker-ce`, `docker-ce-cli`, `containerd.io`, compose/buildx plugins). Never install Debian `docker.io`, `docker-compose` (v1) or `python3-docker` (compose v1 Recommends `docker.io`, which conflicts with docker-ce). Clients must speak API ≥ 1.44.
- **glances** is a CLI tool only: right after installing it, `systemctl disable --now glances.service` (Debian enables it) and `[docker] disable=True`.
- **Certificates**: target paths `/etc/nginx/ssl/<host>/{fullchain,key}.pem` (nginx + vsftpd); the certbot deploy hook copies there; configs never point into `/etc/letsencrypt/live`.
- Comments and docs in **English**. Explain *why*, not *what*.
- **Interactive installers in Swizzin style** (`sbox-le-install.sh`, `scripts/install/<app>.sh`): sensible defaults via `whiptail` (`ask`/`ask_password` in `common.sh`), env vars / answers file for unattended runs (`SBOX_NONINTERACTIVE=1`: missing answers are an error), pre-flight checks before changing anything, staging/dry-run first, idempotent re-runs, a summary at the end.
- **Installer/manager rules**:
  - `install.sh` and `sbox update` fetch **only from a release tag** of `pat-e/sbox-pack`, never `main` or another branch; every file is checked against that tag's `SHA256SUMS`, whose own hash is pinned in `install.sh` (so `install.sh` itself is not in `SHA256SUMS`). Tags are never moved.
  - `sudo bash <(curl …)` cannot work (sudo closes fds above 2). Docs give `bash <(curl -fsSL …)` from a root shell, or download-then-`sudo bash install.sh`.
  - `install.sh` refuses anything but a fresh Debian 13 (and stops, changing nothing, if it finds another panel/installer). It never removes software.
  - Only selected apps' files are fetched and run. Needs and files are declared in `scripts/apps.conf`; the marker is written only after a successful install and removed only after a successful remove.
  - Never hard-code a user name: read the master user with `master_user` (from `/etc/sbox-pack/sbox.conf`).
  - `sbox update` is lean: self-update → migrations of sbox-pack's own config (+ optional `scripts/update/<app>.sh` hooks) → `apt-get full-upgrade` → `docker compose pull && up -d`. No per-app version logic beyond those hooks.
  - The command is **`sbox`**, never `box` (that is Swizzin's).

## Security guardrails (non-negotiable)

1. **No secrets or personal data in the repo**: no API keys, passwords, htpasswd hashes, private keys, WireGuard keys, tokens, cookies, Syncthing device keys, real IPs, real hostnames or account names.
   - Only `*.example` files with placeholders (192.0.2.x/198.51.100.x, `example.com`). Real `.env` files live on the server and are git-ignored.
   - Reference secret files by **path** only (e.g. `/etc/htpasswd.d/htpasswd.<master>`, `/etc/wireguard/wg1000.conf`).
   - `scripts/check.sh` scans every public file (what git would publish) twice: for the *shape* of secrets (PEM private keys, `$apr1$`/bcrypt/sha-crypt/yescrypt hashes, WireGuard `PrivateKey =`/`PresharedKey =` values, 32-hex API keys, GitHub tokens), and for private names with the patterns in **`private/scan-patterns.txt`** (gitignored; a public list of private names would publish them). Never commit `readme_bot.md` or `private/`.
2. **Container ports bind to `127.0.0.1` only.** Write `"127.0.0.1:8989:8989"`, never `"8989:8989"`. Exceptions, each with a comment: qBittorrent peer port 42181 tcp/udp, Syncthing 22000 tcp/udp. Reason: Docker's DNAT rules bypass nftables input filtering.
3. **Everything web-facing goes through nginx with HTTPS.**
   - Basic auth on everything except: FileBrowser and Jellyfin (own logins), `/sonarr/api`, `/sonarr/feed/calendar`, `/prowlarr/api` (API key), `/speedtest/` (public, rate-limited), and the ACME challenge on :80.
   - Keep this list in `docs/apps/nginx.md`; additions need the maintainer's explicit OK.
   - **One** htpasswd file, `0640 root:www-data`, holding the master user (same password as the login, set via `htpasswd -i`).
4. **Privileged actions are whitelist-only.**
   - The dashboard runs as system user `sboxdash` (no shell, no login) and may only run what `/etc/sudoers.d/sbox-dash` allows:
     ```
     Cmnd_Alias SBOX_DASH = /usr/bin/systemctl start vsftpd.service, /usr/bin/systemctl restart nginx.service, ...
     sboxdash ALL=(root) NOPASSWD: SBOX_DASH
     ```
     Fully spelled-out commands, **no `*` wildcards**, no shells, no editors. Per unit: `start`, `stop`, `restart`, `enable --now`, `disable --now`; `nginx` only `reload`/`restart`. Whitelist: `nginx`, `php8.x-fpm` (detected), `vsftpd`, `rtorrent@<master>`, `fail2ban`, `wg-quick@wg1000`, `vnstat`, only for installed apps. Generated at install time, validated with `visudo -cf` before `install -m 0440`.
   - The dashboard keeps the **same whitelist** in its config and refuses anything else *before* calling sudo.
   - This `sboxdash` rule is the only NOPASSWD rule sbox-pack ever writes.
5. **Input validation in the dashboard.**
   - Action endpoint: `POST` only, JSON `{unit, action}`, `unit ∈ whitelist`, `action ∈ {start, stop, restart, enable, disable}` (per-unit set from config), exact string match.
   - `subprocess.run([...], shell=False, timeout=…)`.
   - CSRF: custom header (e.g. `X-Sbox-Dash: 1`) and `Origin`/`Host` must equal the configured hostname.
   - Bind to `127.0.0.1` (or a unix socket readable by www-data). Trust nginx's basic auth; log `$remote_user` from `X-Remote-User`, accepted only from 127.0.0.1.
   - Read-only endpoints never shell out with user input. `Cache-Control: no-store`, strict `Content-Security-Policy`.
6. **No Docker socket in the dashboard.** Container status comes from a root oneshot `sbox-docker-status.service` (timer, every 30 s): `docker ps -a --format '{{json .}}'`, only name/image/state/status/health, written atomically to `/run/sbox-pack/docker-status.json` (0644). The dashboard shows its age ("stale" if > 2 min).
7. **Firewall:** new public ports need a line in `docs/apps/ports.md` and the maintainer's OK. `nftables.conf` never contains `flush ruleset`; own `table inet sbox` with delete/re-create. Applied with a **timed auto-revert** (~2 min) that the admin cancels once SSH works. fail2ban uses `nftables-multiport`/`nftables-allports`. Only installed apps' ports are opened.
8. **FTP-only accounts** are created only via **`sudo sbox adduser <name>`** (FTP-only, unlike Swizzin's adduser; the help says so): shell `/usr/sbin/nologin`, group `ftponly` (denied in sshd), not in `AllowUsers`, not in `vsftpd.chroot_list` (so chroot-jailed), home 2770 with the master user in the user's group, `local_umask=007`.
   **No sudo group, no sudoers/NOPASSWD entry, no htpasswd entry.** `sbox deluser`/`passwd`/`fixperms` act on `ftponly` members only and refuse the master user.
   Passwords are entered twice (whiptail `--passwordbox` / `read -s`) or via `--password-stdin`, passed to `chpasswd`/`htpasswd -i` on stdin, **never as arguments, never logged**, never in the answers file.
9. Never weaken an app's own protection (e.g. don't drop CSRF protection in qBittorrent, don't disable app auth just because nginx has basic auth) unless the brief says so.
10. **Master user** (created once by the TUI): normal login user, group `sudo` **with password, never NOPASSWD**, the **only** `AllowUsers` entry (plus `DenyGroups ftponly`), the only `vsftpd.chroot_list` entry, its password is the nginx basic-auth password. Validate: lowercase, not existing, not reserved.
11. **sshd drop-in** (`base` app): `AllowUsers <master>`, `DenyGroups ftponly`, `PermitRootLogin no`, `X11Forwarding no`, configurable `Port`; applied last with a timed revert.

## Dashboard functional spec (inspired by Swizzin's panel)

| Section | Data | Source |
|---|---|---|
| At a glance | load indicator (green ≤75 % / yellow >75 / red >90 of load1÷cores), RAM, IOWait %, disk bar per mount, uptime | `/proc/loadavg`, `/proc/meminfo` (used = MemTotal−MemAvailable), `/proc/stat` iowait (Δiowait / Δtotal jiffies), `statvfs` for real block-device mounts from `/proc/mounts` (skip /boot), `/proc/stat btime` |
| System info | load 1/5/15, Percent Utilized = load1/ncpu×100, optional real CPU % | `/proc` |
| Disk info | used/free/total per mount, IEC units | `statvfs` |
| RAM info | used/free(available)/total + bar | `/proc/meminfo` |
| RAID | md arrays + state (RAID0: show "no redundancy") | `/proc/mdstat` |
| Service info | per whitelisted unit of an installed app: active state, Start/Stop/Restart, Enabled/Disabled toggle | `systemctl show -p ActiveState,SubState,UnitFileState <unit>` |
| Alerts | RAID/mdadm, SMART, cert expiry (< 20 d), fail2ban bans, disk space (> 90 %), failed units; acknowledge | `/var/lib/sbox-pack/alerts.json` + `/run/sbox-pack/health.json` (root timer) |
| WireGuard | interface up, last handshake per peer, transfer | `health.json` |
| Docker containers | name, image, state, uptime; **read-only** | `/run/sbox-pack/docker-status.json` |
| Timers / certs | cert expiry, next renewal | `/run/sbox-pack/cert.json` + `systemctl list-timers` |
| Network info | live down/up per second; this hour, last hour, today, this month, all time; last 10 days; top 5 days | `/sys/class/net/<iface>/statistics/{rx,tx}_bytes` (1 s deltas); `vnstat -i <iface> --json h|d|m|t`. Default interface = `/proc/net/route` destination 00000000 |

Refresh: 1 s live speed, 10 s IOWait, 60 s the rest, 10 min vnstat tables.

## Testing expectations (Debian 13 only)

- **Dashboard runs locally with fake data**: `python3 dashboard/sbox_dash.py --config dashboard/config.example.toml --sample-data dashboard/sample-data`. All `/proc`, `/sys`, vnstat, systemctl and docker-status reads go through one adapter; systemctl actions are mocked in sample mode.
- Unit tests with `python3 -m unittest`: formulas (load %, iowait, RAM, units), vnstat JSON parsing (real vnstat JSON sample), whitelist/CSRF rejection, stale docker-status handling.
- `shellcheck -x` and `bash -n` on every script. `visudo -cf` on sudoers files. `nginx -t` in a throwaway Debian 13 container with dummy certs. `docker compose config` (with all profiles) to validate compose.
- `scripts/check.sh` runs all of the above. Run it before every PR.
- `scripts/tests/test-container.sh` (run by `check.sh` when Docker works): `install.sh` dry runs and refusals as root in `debian:13`, offline. `SBOX_CHECK_FULL=1 scripts/check.sh` (or `test-container.sh --full`) adds one real non-interactive install that checks the master user, sudo-with-password, no NOPASSWD, the password nowhere on disk, and a refresh-only second run. It does not replace the VM test below (no systemd, no sshd).
- `scripts/tests/test-release.sh`: `release.sh` in a scratch clone; the tag must verify with `install.sh`'s own checks.
- fail2ban: every custom filter ships with sample log lines and a `fail2ban-regex` test.
- nftables: `nft -c -f nftables/nftables.conf` in a container or VM.
- **Installer on a throwaway fresh Debian 13 VM** from a **test tag**, via the TUI and non-interactive (`--answers`, password via `SBOX_MASTER_PASSWORD_FILE`). Check:
  - unselected apps (e.g. Jellyfin) are never fetched or run; `--import <dir>` copies only the selected apps' dirs before first start;
  - `sbox install/remove` incl. `COMPOSE_PROFILES` and `--purge`; `sbox update` from an older to a newer test tag (migrations run once); `sbox rollback`;
  - `sbox adduser/deluser/passwd/users/fixperms`: FTP login works and is chrooted, SSH login is refused, `deluser` refuses the master user;
  - the master user's `sudo` asks for a password; no NOPASSWD rule except `sboxdash`;
  - `install.sh` refuses a non-Debian-13 system, a branch ref, and a system with another panel/installer;
  - the test passwords appear nowhere in logs, `/etc/sbox-pack` or the process list.
- WireGuard/Docker forwarding: on a VM with docker-ce running, a peer reaches the internet through the exit with `ip-forward-no-drop` and with the `DOCKER-USER` fallback.
- Speedtest: manual check from a remote client (download and upload near line rate; an absurdly high upload means the HTTP/2 body issue).
