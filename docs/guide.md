# User Guide

sbox-pack builds a fresh **Debian 13 (trixie, amd64)** server into a seedbox / media server using native host services (nginx, Authelia, certbot, nftables, fail2ban, vsftpd, WireGuard) and Docker web apps managed through one Compose file.

- Fresh Debian 13 only — it never migrates, converts, or removes an existing panel or setup.
- All configs, unit files, and scripts live in this repository.
- Every web app sits under a single hostname (`https://<host>/<app>/`) rather than per-app subdomains.

## Requirements

- Fresh **Debian 13 (trixie)**, amd64 (minimal install is enough).
- Root shell or a `sudo` user, plus `curl` (or `wget`) to download `install.sh`. `git` and `ca-certificates` are installed automatically if missing.
- A DNS record pointing to the server and reachable ports `80`/`443` for Let's Encrypt.

## Installation

From a root shell:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/pat-e/sbox-pack/main/install.sh)
```

Or with `sudo`:

```bash
curl -fsSLO https://raw.githubusercontent.com/pat-e/sbox-pack/main/install.sh
sudo bash install.sh
```

(`sudo bash <(curl ...)` fails because `sudo` closes file descriptors above 2.)

### How release verification works

The `install.sh` on `main` never installs `main`. It queries `git ls-remote` for the newest release tag (preferring final `vX.Y.Z` tags, falling back to `vX.Y.Z-rc.N` pre-releases), fetches that tag via `git`, and hands off to the tag's own `install.sh`.

Every tagged `install.sh` embeds the release tag and the SHA-256 of `SHA256SUMS`. Before anything runs, the installer verifies:
1. The tag matches the pin.
2. `SHA256SUMS` matches the pinned hash.
3. Every file in the exported tree matches `SHA256SUMS`, with no extra files, symlinks, or submodules.

To install a specific release tag:

```bash
SBOX_REF=v0.1.36 bash <(curl -fsSL https://raw.githubusercontent.com/pat-e/sbox-pack/main/install.sh)
```

To install from a mirror or fork, set `SBOX_REPO_URL` (see [development.md](development.md#using-another-git-server-or-forking)). Running `install.sh` on a host that already has an older sbox-pack offers an in-place update instead.

### What the installer does

1. **Preflight:** checks for Debian 13, amd64, root, and no conflicting panel/installer. Stops without modifying the host if any check fails.
2. **Fetch & verify:** installs `git` + `ca-certificates` if needed, exports the verified tag under `/var/cache/sbox-pack/`, and copies the core to `/opt/sbox-pack`.
3. **Bootstrap:** installs base tools (`curl`, `gnupg`, `whiptail`, `sudo`, `git`), apt sources for `eza` and PowerShell, `unattended-upgrades`, and `needrestart` (configured via `/etc/needrestart/conf.d/50-autorestart.conf` to restart daemons automatically after shared-library updates while leaving `docker` and `containerd` untouched).
4. **TUI setup:** prompts for the master user, app selection, and SSH port, then installs only the selected apps in dependency order.
5. **Finish:** applies the firewall and SSH rules (with timed auto-revert), writes `~/step_by_step_guide.txt`, and asks whether to reboot.

### Resuming an interrupted install

If an install stops partway through — for example, a dropped connection, a transient registry error, or a container timing out while the disks are busy (such as an initial RAID rebuild) — sbox-pack keeps track of the remaining apps and unfinished final setup in `/var/lib/sbox-pack/install-pending`:

```bash
sudo sbox resume
```

You can also re-run `install.sh --resume` (or plain `install.sh`, which detects the unfinished run and offers to resume). Already-installed apps are skipped, the remaining apps are installed, and the final firewall, SSH confirmation, fail2ban, dashboard, and `~/step_by_step_guide.txt` steps run as usual. `sbox list` prints a reminder whenever an install is still pending.

On very slow disks, you can multiply container startup timeouts with `SBOX_WAIT_FACTOR` (for example `sudo SBOX_WAIT_FACTOR=2 sbox resume`).

## First-run prompts & system tuning

### Master user and single sign-on

The TUI creates a master account — or adopts an existing login user (such as the account created by the Debian installer) after confirmation, keeping its home directory and SSH keys:

- Added to group `sudo` with password required (never `NOPASSWD`).
- Only user allowed over SSH (`AllowUsers`) and only FTP user exempt from chroot.
- Its password is written as an Argon2id hash to `/etc/authelia/users_database.yml` for bare-metal **Authelia** web authentication (with optional TOTP 2FA, e.g. Bitwarden / Authenticator app, and 30-day Remember Me), plus `/etc/htpasswd.d/htpasswd.<master>` for internal rTorrent XMLRPC.

**Single sign-on & 2FA:** once authenticated at `https://<host>/authelia/`, Sonarr, Prowlarr, SABnzbd, NZBGet, Syncthing, ruTorrent, FileZilla, JDownloader, the dashboard, and qBittorrent open without a second browser prompt. During install you can enroll TOTP right away (Terminal QR + Base32 key, or Browser) or later via `sudo sbox authelia totp`, and disable it anytime with `sudo sbox authelia totp-off`. Apps that cannot delegate auth to nginx use the master username and password directly:
- **Jellyfin** has its own login screen (master username and password before its setup wizard completes).
- **SFTPGo** (**Sign in with OpenID**) and **qui** (**OpenID Connect**) use Authelia OpenID Connect SSO (1 click when already signed into Authelia; no second password; SFTPGo share links remain public — see [apps/sftpgo.md](apps/sftpgo.md) — and qui API keys stay active).
- **Sonarr / Prowlarr** authenticate to qBittorrent and rTorrent using the master login; **qui** connects to qBittorrent via API key.

Only password hashes are stored. Run `sudo sbox logins` to re-apply app logins at any time.

### SSH and base monitoring (`base` app)

Always installed:
- **SSH hardening:** prompts for the SSH port, restricts login to the master user, disables root login, and applies the change at the end of the run with a **3-minute auto-revert** so a bad rule cannot lock you out. Test a new SSH session before confirming.
- **Hardware & health checks:** configures `mdadm` and `smartd` alerts when arrays or SMART disks are present, plus a 1-minute health timer feeding the dashboard (no external mail/push).
- **Network tuning:** enables TCP **BBR** (`/etc/sysctl.d/60-sbox-tcp-bbr.conf`), `fq` queueing, 16 MB max socket buffer ceilings and `net.core.netdev_max_backlog = 16384` (`/etc/sysctl.d/61-sbox-net-buffers.conf`) for 1–10 Gbit/s links, and ephemeral port reservations (`/etc/sysctl.d/62-sbox-reserved-ports.conf`, keeping `40000–40100`, `42181`, `50000–50020`, and `51000` free for vsftpd, qBittorrent, webircchat, and WireGuard during restarts). Buffers still auto-tune per connection and stay bounded by `net.ipv4.tcp_mem`. Any later file in `/etc/sysctl.d/` (e.g. `99-local.conf`) overrides these settings.
- **VM & disk I/O tuning:** installs `/etc/sysctl.d/63-sbox-vm.conf` (`vm.swappiness = 0`, `vm.dirty_background_bytes = 64 MiB`, `vm.dirty_bytes = 256 MiB`) so torrent `mmap()` page cache does not push running daemons into swap under Debian 13's Multi-Gen LRU (still allowing emergency swap before OOM) or build multi-gigabyte dirty writeback stalls on spinning disks, plus `/etc/udev/rules.d/69-sbox-readahead.rules` to cap read-ahead on rotational block devices and MD RAID arrays at **256 KiB** (leaving single disks/RAID1 already at 128 KiB and SSDs/NVMe untouched). Later files (`99-local.conf`, `99-*.rules`) override either setting.

### Unattended installs

Pass `--answers <file>` (or environment variables) for non-interactive runs. The master password is never read from the answers file — provide it via `SBOX_MASTER_PASSWORD_FILE` (mode `0600`) or `--password-stdin`. SSH and firewall changes stay staged unless `SBOX_SSH_CONFIRM=yes` / `SBOX_FW_CONFIRM=yes` are set; reboot runs only with `SBOX_REBOOT=yes`.

## Apps

| App | Description | Runtime |
|---|---|---|
| `nginx` | Reverse proxy + bare-metal Authelia (1FA/2FA TOTP) + Let's Encrypt (`certbot`, auto-renewal) | Native |
| `nftables` | Default-drop firewall (`table inet sbox`), Docker-safe, auto-revert | Native |
| `fail2ban` | SSH, nginx, and FTP jails using nftables bans | Native |
| `vsftpd` | FTP over TLS, chrooted FTP-only users | Native |
| `wireguard` | WireGuard exit node + peer management (`sbox wg`) | Native |
| `dashboard` | Web panel at `/panel/` (stats, services, containers, alerts, traffic) | Native |
| `openspeedtest` | Static browser speed test at `/speedtest/` | Native |
| `cli-tools` | `glances` (hides Docker `veth*`/`br-*` in `NETWORK`, keeping host NICs & WireGuard visible), `btop`, `htop`, `fastfetch`, `tmux`, `eza`, `pwsh` | Native |
| `rclone` | Latest upstream GitHub `.deb` release + FUSE `user_allow_other` | Native |
| `sonarr`, `prowlarr`, `sabnzbd`, `qbittorrent`, `qui`, `syncthing`, `flaresolverr`, `sftpgo`, `filezilla`, `jdownloader` | Seedbox and media web apps | Docker |
| `nzbget` | Lightweight C++ Usenet client (`nzbgetcom/nzbget`) at `/nzbget/` *(optional, off by default; coexists with SABnzbd)* | Docker |
| `rtorrent` | rTorrent + ruTorrent (`crazymax/rtorrent-rutorrent`, peers on `61963/tcp`) | Docker |
| `webircchat` | Web IRC client & XDCC download manager at `/irc/` (Passive DCC on `50000–50020/tcp`) | Docker |
| `jellyfin` | Media server *(optional, off by default)* | Docker |
| `website` | Isolated web server (nginx + PHP-FPM + SQLite) serving `~/website` at `/` *(optional, off by default)* | Docker |

### Connecting apps together

After every install, remove, or update, sbox-pack generates **`~/step_by_step_guide.txt`** tailored to the installed apps, listing exact internal container hostnames, ports, URL bases, categories, and commands to print API keys.

Default download layout and categories:
- **Usenet (`SABnzbd` / `NZBGet`)** download to `~/usenet/sabnzbd/{incomplete,complete}` and `~/usenet/nzbget/{incomplete,complete}` (matching host paths so Sonarr can hardlink/move files), each with its own `import` watched folder (`~/usenet/<client>/import`) for `.nzb` files and `.zip`/compressed archives. Categories `sonarr` and `prowlarr` are pre-created in both.
- **Torrents** use category/label `tv-sonarr` (Sonarr) and `prowlarr` (Prowlarr).
- **ruTorrent browser add-ons** (e.g. `DASPRiD/Torrent-to-Web`): an add-only door at `https://<host>/rtorrent-add` is enabled by default with a dedicated random app token saved in `~/rtorrent-door.txt` (mode `0600`, never your master password). Only `php/addtorrent.php` is reachable there; manage with `sudo sbox rtorrent add-door status|rotate|off|on`.
- **Web 2FA (Authelia):** `~/step_by_step_guide.txt` shows whether TOTP is active or pending (`sudo sbox authelia totp` / `totp-off`).

See [src/docker/README.md](../src/docker/README.md) for Compose profiles, the `docker` group security trade-off, image choices, and per-app defaults.

## The `sbox` CLI

| Command | Action |
|---|---|
| `sudo sbox` | Open the interactive app checklist |
| `sudo sbox install <app...>` | Install one or more apps (resolves dependencies) |
| `sudo sbox resume [--dry-run]` | Resume an interrupted install (remaining apps and final SSH/firewall setup) |
| `sudo sbox remove <app> [--purge]` | Remove an app (`--purge` also deletes its config) |
| `sbox list` | List installed and available apps |
| `sudo sbox update [--check]` | Update sbox-pack, apt packages, and Docker apps |
| `sudo sbox update <docker-app>... [--check]` | Check or update specific Docker apps only |
| `sudo sbox update rclone [--check]` | Update rclone to the newest GitHub release |
| `sudo sbox rollback` | Revert `/opt/sbox-pack` to `/opt/sbox-pack.prev` |
| `sudo sbox logins [app...]` | Re-apply master logins to supported apps |
| `sudo sbox backup [app...] [--output PATH]` | Back up Docker app configs (+ `~/website`) to `~/backup/backup-sbox.7z` |
| `sudo sbox restore <archive.7z> [app...] [--yes]` | Restore Docker app configs on this or another server (prompts before overwriting non-empty folders) |
| `sudo sbox adduser <name>` | Create an **FTP-only** user (no shell, SSH, or sudo) |
| `sudo sbox deluser <name> [--keep-home]` | Remove an FTP-only user |
| `sudo sbox passwd <name>` | Change an FTP user's password, or the master password everywhere |
| `sbox users` | List FTP-only users, permissions, and last login |
| `sudo sbox fixperms <name>` | Fix ownership/permissions in an FTP user's home |
| `sudo sbox wg peer add\|list\|show\|remove\|sync` | Manage WireGuard peers (`--qr` prints QR codes) |
| `sudo sbox wg --status` | Show WireGuard interface, peers, forwarding, and NAT status |
| `sudo sbox authelia status` | Show Authelia state, active policy (`one_factor` / `two_factor`), and TOTP enrollment |
| `sudo sbox authelia totp` | Enroll or rotate TOTP 2FA (Terminal QR/key or Browser) and enable `two_factor` |
| `sudo sbox authelia totp-off` | Remove stored TOTP secret and switch back to `one_factor` (password only) |
| `sudo sbox rtorrent add-door on\|off\|rotate\|status` | Manage the ruTorrent add-only door (`/rtorrent-add`, token in `~/rtorrent-door.txt`) |
| `sudo sbox f2b status\|banned [jail]` | Show fail2ban jail counts or currently banned IPs (alias: `sbox fail2ban`) |
| `sudo sbox f2b ban\|unban <ip> [jail]` | Temporarily ban an IP (default: `recidive`, 1 week) or unban without whitelisting |
| `sudo sbox f2b whitelist list\|add\|remove` | Manage IPs/CIDRs fail2ban never bans (alias: `ignore`; `list` needs no `sudo`) |
| `sudo sbox f2b blacklist list\|add\|remove\|sync` | Manage permanently dropped IPs/CIDRs (`[sbox-blacklist]`, survives reboots) |
| `sudo sbox f2b test\|reload` | Validate fail2ban config (`fail2ban-client -t`) or reload and sync the blacklist |
| `sbox hostname` | Show OS, sbox-pack, Docker container, certificate, and app hostname state (flags drift) |
| `sudo sbox hostname set <host> [--letsencrypt]` | Cleanly rename the server across OS, Docker, nginx, Authelia, vsftpd, and apps |

Unlike Swizzin's `box adduser`, `sbox adduser` creates **FTP-only** accounts.

### Rotating the master password

`sudo sbox passwd <master>` prompts twice and updates:
- Linux login (SSH, sudo, FTP), Authelia (`/etc/authelia/users_database.yml`, Argon2id), and rTorrent XMLRPC htpasswd.
- App logins for Jellyfin (before its setup wizard completes) and qBittorrent.
- Download client credentials in Sonarr and Prowlarr that connect to local qBittorrent or rTorrent as the master user.

At the end, it prints anything you still need to update manually (external FTP/mobile clients, saved browser passwords, or qui if configured with a password instead of qBittorrent's API key). Re-running with the same password re-applies it to any app that failed.

### Renaming the server

`hostnamectl set-hostname` only changes the OS hostname — it leaves `/etc/sbox-pack/sbox.conf`, `~/docker/.env`, running containers, nginx, Authelia, vsftpd, the dashboard, SFTPGo, and qui on the old name. Use `sbox hostname` instead (useful when migrating from one server to another and swapping domains):

```bash
sbox hostname                                        # status (shows any mismatch with "!")
sudo sbox hostname set new.example.com               # interactive: asks about Let's Encrypt + old cert
sudo sbox hostname set new.example.com --letsencrypt # rename and request a new Let's Encrypt cert
sudo sbox hostname set new.example.com --no-letsencrypt --dry-run
```

`sudo sbox hostname set <new-host>` updates everything in one pass:
- **OS:** `hostnamectl set-hostname` (or `/etc/hostname` without systemd) and `/etc/hosts` (preserving `localhost`, comments, and unrelated entries).
- **sbox-pack & Docker:** `SBOX_HOSTNAME` and `SBOX_WEB_HOST` in `/etc/sbox-pack/sbox.conf`, `SBOX_HOSTNAME` (short name) and `SBOX_AUTHELIA_HOST` in `~/docker/.env`, then recreates containers whose hostname changed (stopped containers are recreated with `--no-start` and stay stopped).
- **Web, auth & apps:** nginx `server_name` and certificate paths, Authelia cookie domain / TOTP issuer / master user email (password hash and existing TOTP entries stay intact), vsftpd certificate, dashboard `allowed_hosts`, SFTPGo and qui OIDC URLs + CA bundles, `~/rtorrent-door.txt` (same token), WireGuard `SBOX_WG_ENDPOINT` (only if it matched the old hostname), `~/step_by_step_guide.txt`, and `sbox-health`.
- **Let's Encrypt (selectable):** when neither `--letsencrypt` nor `--no-letsencrypt` is passed in a terminal and `<new-host>` is a public DNS name without a certificate yet, `sbox hostname set` asks whether to request one now (requires DNS A/AAAA to already point at this server). Choose No (or pass `--no-letsencrypt`) to use an existing certificate or self-signed placeholder and run `sudo sbox install letsencrypt` once DNS has moved. Optional `--email <addr>` passes an account email.
- **Old certificate cleanup:** if the previous hostname had a Let's Encrypt certificate that no config file references anymore, interactive mode asks whether to remove it (`--remove-old-cert` / `--keep-old-cert` non-interactively) so certbot does not fail renewing a domain that moved to another server.

Manual follow-ups printed at the end: Syncthing's existing device name (`Actions → Settings → General → Device Name`), remote WireGuard peer configs if the endpoint was a hostname, the ruTorrent add-only door URL in browser add-ons, and bookmarks / FTP clients.

#### Secondary web hostname (CDN / Cloudflare proxy)

If you want to keep your primary hostname DNS-only (so SSH, FTP, WireGuard, and direct traffic keep hitting the server IP) while also reaching the web apps through a proxied CDN hostname (such as Cloudflare), register one secondary web hostname with `sbox hostname alias`:

```bash
sbox hostname alias                                      # show the current secondary hostname (if any)
sudo sbox hostname alias cdn.example.com                 # configure both names and add the alias to Let's Encrypt
sudo sbox hostname alias --nossl cdn.example.com         # configure both names, keep the primary certificate as-is
sudo sbox hostname alias cdn.example.com --dry-run
sudo sbox hostname alias --clear                         # remove the alias (and drop it from Let's Encrypt)
sudo sbox hostname alias --clear --nossl                 # remove the alias without touching the certificate
```

`sudo sbox hostname alias <host>` saves `SBOX_WEB_ALIAS` in `/etc/sbox-pack/sbox.conf` and updates nginx (`server_name`), Authelia (`access_control` and a second `session.cookies` entry), and the dashboard (`allowed_hosts`) so both `https://<primary>/` and `https://<alias>/` work side by side. `sbox hostname` checks both names for drift (and reports whether the certificate covers the alias), and `sudo sbox hostname set <new-host>` keeps a non-overlapping alias (or clears it if the new primary name conflicts with it).

Notes and constraints:
- **Domain rules:** `<host>` must contain a dot and cannot be the same domain, a parent domain, or a subdomain of the primary web host (Authelia rejects overlapping cookie domains; a sibling name like `cdn.example.com` next to `box.example.com` or a different domain works).
- **Sessions & 2FA:** Authelia keeps a separate browser login session per hostname; your existing password and TOTP authenticator entry work on both.
- **Let's Encrypt certificate:** when the primary hostname already has a Let's Encrypt certificate, `sudo sbox hostname alias <host>` expands that same certificate (`--cert-name <primary>`) via HTTP-01 to cover both names (so direct access and Cloudflare SSL/TLS **Full (Strict)** work), and `--clear` shrinks it back to the primary name only. If HTTP-01 validation fails (for example, Cloudflare *Always Use HTTPS* or *Bot Fight Mode* blocking `/.well-known/acme-challenge/`), the alias still stays active on the primary hostname's certificate (sufficient for Cloudflare SSL/TLS **Full**) and exits `1` so you can retry later. Pass `--nossl` (or `--no-ssl`) to skip Let's Encrypt completely; note that `--clear --nossl` leaves the removed name in the certificate until you refresh it with `sudo sbox install letsencrypt` (or `sudo /opt/sbox-pack/letsencrypt/sbox-le-install.sh --no-alias` if an alias cannot pass HTTP-01).
- **OpenID Connect apps:** SFTPGo's WebClient and `qui` redirect OIDC sign-in to the primary hostname. SFTPGo public share links (`/sftpgo/web/client/pubshares/...`) bypass Authelia and stream directly over the secondary hostname (handy for `mpv` / VLC when direct ISP routing is congested).

### Backing up and migrating Docker apps

`sudo sbox backup` and `sudo sbox restore` package Docker app configuration directories (`~/docker/<app>`, plus `~/website` when the `website` app is installed) into a single `0600` 7-Zip archive for disaster recovery or server-to-server migration:

```bash
sudo sbox backup                                        # all installed Docker apps -> ~/backup/backup-sbox.7z
sudo sbox backup sonarr prowlarr --output /tmp/arr.7z   # specific apps to a custom path
sudo sbox backup --dry-run                              # preview without stopping containers or writing files

sudo sbox restore ~/backup/backup-sbox.7z               # restore apps present in the archive
sudo sbox restore ~/backup/backup-sbox.7z sonarr        # restore only specific apps from the archive
sudo sbox restore ~/backup/backup-sbox.7z --yes         # overwrite non-empty folders without asking
sudo sbox restore ~/backup/backup-sbox.7z --dry-run     # preview what would be restored, asked, or skipped
```

- **Consistent snapshots without disturbing stopped apps:** `sbox backup` records which of the selected containers are currently running, stops only those while `7z` runs, and restarts that exact set afterwards (including on failure or `Ctrl+C`). Already-stopped containers stay stopped.
- **What is excluded:** downloads and media (`~/usenet`, `~/torrents`, `~/tv`, `~/docker/rtorrent/downloads/*`, etc.), `~/.config/rclone` (destination servers often keep their own `rclone.conf` for bulk data transfers), caches/logs (`docker/jellyfin/cache`, `docker/jellyfin/transcodes`, `logs`, `*.log` — note `logs` and `*.log` also apply inside `~/website`), and host-specific files (`~/docker/docker-compose.yml`, `~/docker/docker-compose.override.yml`, `~/docker/.env`, `docker/sftpgo/oidc.env`, `docker/sftpgo/ca-bundle.pem`, `docker/qui/oidc.env`, `docker/qui/ca-bundle.pem`, and `docker/rtorrent/passwd`).
- **Safe, selective restore:** `sbox restore` validates every archive path before extracting anything (refusing absolute paths, `..` traversal, or entries below symlinks) and never touches or stops apps that are not in the archive. Apps in the archive that are not installed on the destination are skipped with an install hint.
- **Empty vs. non-empty destination folders:** if an app's destination folder is missing or empty, `sbox restore` extracts it directly; if it already contains files, it asks `[y/N]` per app before replacing the folder (skipping it untouched on `n`, or overwriting without prompting with `--yes`). In unattended mode (`SBOX_NONINTERACTIVE=1`), non-empty folders are skipped unless `--yes` is passed.
- **Destination host fix-ups:** after restoring, `sbox restore` keeps the destination's Compose/env files, automatically regenerates SFTPGo's and qui's OIDC config + CA bundles, rTorrent's `passwd/` files, and qBittorrent's nginx Docker gateway bypass, and leaves previously stopped containers stopped until you start them. If the source master username differed, it prints a warning to check `/home/<user>/...` paths in app settings; when restoring only a subset of apps, note that restored API keys or download-client passwords may no longer match untouched apps.

### Managing fail2ban

`sbox f2b` (alias `sbox fail2ban`) wraps everyday fail2ban operations, the never-ban whitelist, and a persistent manual blacklist in one place:

```bash
sudo sbox f2b status                              # service state, all jails, whitelist/blacklist counts
sudo sbox f2b status sshd                         # full status and banned IPs for one jail
sudo sbox f2b banned [jail]                       # list currently banned IPs across all jails (or one)
sudo sbox f2b ban 198.51.100.42 [jail]            # temporary ban (default: recidive, 1 week, all ports)
sudo sbox f2b unban 198.51.100.42 [jail]          # unban without adding to the whitelist
sbox f2b whitelist list                           # show never-ban entries (alias: ignore; no sudo needed)
sudo sbox f2b whitelist add 192.0.2.10 "home"     # never ban this IP or CIDR (also unbans single IPs)
sudo sbox f2b whitelist remove 192.0.2.10
sbox f2b blacklist list                           # show permanently dropped IPs/CIDRs (no sudo needed)
sudo sbox f2b blacklist add 198.51.100.0/24 "bot" # permanently drop TCP/UDP/ICMP, survives reboots
sudo sbox f2b blacklist remove 198.51.100.0/24
sudo sbox f2b test                                # validate config (fail2ban-client -t)
sudo sbox f2b reload                              # validate, reload fail2ban, and re-sync blacklist
```

- **Temporary vs. permanent bans:** `sbox f2b ban` takes a single IP and applies a temporary ban in an existing jail (default `recidive`). `sbox f2b unban` lifts temporary bans without touching the whitelist or permanent blacklist (and prints a reminder if the IP is permanently blacklisted).
- **Whitelist (`ignoreip`):** stored in `/etc/fail2ban/jail.d/00-ignoreip.local`. Loopback (`127.0.0.1/8`, `::1`) and the WireGuard subnet (`10.100.0.0/24`) are always ignored. Changes are tested with `fail2ban-client -t` and rolled back automatically if rejected. The legacy `/usr/local/sbin/sbox-f2b-ignore` command remains installed as a compatibility wrapper.
- **Permanent blacklist:** stored in `/etc/fail2ban/sbox-blacklist.list` and enforced by the `[sbox-blacklist]` jail (`bantime = -1`) using a dedicated nftables interval set in `table inet f2b-table` that drops all IPv4/IPv6 traffic (TCP, UDP, and ICMP) for both single IPs and CIDR ranges. Bans persist across fail2ban restarts and server reboots, and `sbox f2b reload` / `sbox update` reconcile the live jail with the file via `sbox f2b blacklist sync`.
- **Safety guards:** networks wider than `/16` (IPv4) or `/48` (IPv6) are refused for both lists; loopback, WireGuard, and whitelisted ranges cannot be banned or blacklisted; whitelist and blacklist entries cannot overlap; overlapping blacklist CIDRs are refused; banning or blacklisting your own active SSH client IP requires `--force`. Most mutating subcommands also accept `--dry-run`.

## Updates and rollbacks

`sudo sbox update` runs in six steps:

1. **Self-update:** fetches the newest tag from `SBOX_GIT_URL` (`/etc/sbox-pack/sbox.conf`), verifies every file against `SHA256SUMS`, keeps the previous copy in `/opt/sbox-pack.prev` for `sbox rollback`, and switches `/opt/sbox-pack`. Final releases only track final tags; `-rc` releases also track newer pre-releases. Use `--to <tag>` to target a specific newer tag.
2. **Migrations:** runs new config migrations in `scripts/migrations/` once each.
3. **System packages:** `apt-get full-upgrade` (keeps modified config files). `needrestart` restarts any host daemon still holding an outdated shared library; `docker` and `containerd` are excluded, and pending kernel or microcode updates are logged without blocking.
4. **App hooks:** runs per-app update hooks (`rclone`, `syncthing`, `sftpgo`).
5. **Docker images:** checks remote digests via `docker buildx imagetools inspect` and pulls only images that actually changed (with retries on registry rate limits). Each updated app is stopped, its config backed up to `~/backup/docker/<app>-before-update.7z` (skip with `--no-backup`), and recreated on the new image. Unchanged running containers stay running, stopped containers stay stopped (even when recreated on a new image or updated Compose settings), and dangling images are pruned.
6. **Refresh:** reloads firewall, fail2ban, dashboard config, `~/step_by_step_guide.txt`, updates **`~/recommendations.txt`** (live-checked optional manual adjustments for user-owned configs such as `.rtorrent.rc` and `qBittorrent.conf`, or leftover occupied swap — safe to delete anytime, re-created on the next update while recommendations remain, and removed automatically once everything is in place), and writes **`~/rollback_steps.txt`** with the exact steps to return to the previous release (including any manual commands to undo migrations that ran during that upgrade; same-version package/container updates leave `~/rollback_steps.txt` untouched).

Targeting specific Docker apps (`sudo sbox update sonarr qbittorrent`) runs only step 5 (plus any app hook) for those apps; stopped containers stay stopped here as well.

## Dashboard

Available at `https://<host>/panel/`. Unauthenticated requests redirect to Authelia (`https://<host>/authelia/`), which validates your master login (and TOTP code when enabled) and issues a shared session cookie across all apps (`authelia.service` is restart-only in the dashboard, never stoppable).

Pages:
- **Overview:** CPU usage, RAM, IOWait, uptime, open alerts, service & container controls, system summary (`fastfetch` + global IPv6), disk usage, live network speed, and vnStat totals.
- **Containers:** status, uptime, and image for each container, with start/stop/restart controls (`docker compose start|stop|restart` — never silently pulls/switches images).
- **Health:** active alerts (with acknowledge support), failed systemd units, mdadm RAID, SMART, certificate expiry, systemd timers, fail2ban bans, and WireGuard peers. Empty blocks are hidden automatically.
- **Alerts:** active alerts and resolved alert history (last 1000 episodes on disk), text export, and UI history purge filters (hard delete via `sudo sbox-alert purge <days|all>`).

### Alert thresholds

- **Disk space:** defaults to warning at **10%** free and critical at **5%** free. On large arrays, edit `/etc/sbox-pack/alerts.conf` (never overwritten by updates) to use fixed sizes or disable a threshold:
  ```ini
  DISK_WARN_FREE=1TiB
  DISK_CRITICAL_FREE=300GiB
  ```
  Supports `%`, binary units (`GiB`/`TiB`/`G`/`T`), decimal units (`GB`/`TB`), or `off`.
- **Certificates:** warns when less than 1/4 of lifetime remains (after certbot's 1/3 renewal window), critical under 7 days.
- **mdadm / SMART events:** acknowledging an event alert moves it to history on the next health tick; a repeat event opens a new alert. Harmless `mdadm` boot messages (`DeviceDisappeared`/`NewArray`) for active arrays go straight to history.

The dashboard runs as unprivileged user `sboxdash` on `127.0.0.1:8333` with no Docker socket access. Service/container buttons use a generated, wildcard-free sudoers whitelist (`/etc/sudoers.d/sbox-dash`); container actions run through the `sbox-container@<action>-<app>.service` oneshot unit.

Run locally with sample data:

```bash
python3 src/dashboard/sbox_dash.py --config src/dashboard/config.example.toml --sample-data src/dashboard/sample-data
```

Then open `http://127.0.0.1:8333/panel/`.

## Hosting your own website

By default, unclaimed paths (`https://<host>/`, `/about/`, …) return `404`. To host HTML or PHP pages safely isolated from the host, install the optional **`website`** Docker app (`sudo sbox install website`), which runs nginx + PHP-FPM + SQLite on its own isolated Docker network and serves files from `~/website`. See [website.md](website.md).

## Config files and local edits

sbox-pack installs whole config files rather than patching them in place and never leaves `.bak` clutter in `/etc/`. Where a Debian default is replaced (`/etc/vsftpd.conf`, `/etc/smartd.conf`, `/etc/fuse.conf`, `/etc/glances/glances.conf`, `/etc/nftables.conf`, `/etc/vnstat.conf`), Debian's original values stay commented right above ours. `sudo sbox remove <app> --purge` restores the Debian package default.

Installed checksums are tracked in `/var/lib/sbox-pack/files.sha256`. Before an update overwrites a file you edited by hand, your copy is saved to `~/backup/<date>/<path>` (mode `0600`) with a `diff -u` command printed so you can merge changes.

## Security overview

- **Sudo:** the master user's `sudo` always prompts for a password. The only `NOPASSWD` rule sbox-pack writes is the exact-command whitelist for `sboxdash`.
- **SSH:** root login disabled; `AllowUsers` limited to the master user; `ftponly` group explicitly denied.
- **FTP-only users:** `/usr/sbin/nologin` shell, chrooted to their home directory, no SSH, no sudo, no web login.
- **Containers:** web ports bind strictly to `127.0.0.1`, isolated across six Docker networks ([apps/network.md](apps/network.md)). Only explicit P2P/sync ports are published publicly ([apps/ports.md](apps/ports.md)).
- **IPv6:** if the host has a public IPv6 address and default route, Docker networks enable IPv6 automatically (`SBOX_DOCKER_IPV6=yes` in `/etc/sbox-pack/sbox.conf`).
- **Firewall:** nftables lives in its own `table inet sbox`, never runs `flush ruleset` (preserving Docker and fail2ban rules), and applies changes with a timed auto-revert.
- **No secrets in repo or logs:** passwords travel only over stdin (`chpasswd`, `htpasswd -i`), never in CLI arguments, logs, or answers files.
