# sbox-pack: the full guide

**A Swizzin-style installer helper for fresh Debian 13 seedbox / media servers.**
A whiptail installer and an `sbox` manager command set up a modern, up-to-date stack:
Docker-based web apps in **one Compose file with profiles**, native **nginx + certbot**, **nftables**, **fail2ban**, **vsftpd** and **WireGuard**.

> **Status: v0.1.0, the first release.** Tested on a Debian 13 VM and with a full test install of every app. Let's Encrypt and WireGuard are tested only in containers so far, not yet on a server with a public IP.

## What it is (and isn't)

- An installer for a **freshly installed Debian 13** server. Every run starts from a clean system.
- It does **not** convert, migrate or remove an existing setup. On a system that already has another panel or installer, it stops without changing anything.
- Every config, unit and script comes from this repo. Nothing is hidden.
- All web apps share **one hostname**, each under its own path (`https://<host>/sonarr/`, `/qbittorrent/`, `/panel` …), as in Swizzin. No per-app DNS names or subdomains.

## Requirements

- Fresh **Debian 13 (trixie)**, amd64. A minimal install is fine.
- Root access (or a user with `sudo`), and a way to download `install.sh` (`curl`, `wget` or a browser). The installer installs `git` itself (`apt-get install git ca-certificates`) when it is missing.
- A DNS name pointing at the server (for Let's Encrypt), and ports 80/443 reachable.

## Install

From a root shell (log in as root, or `su -`):

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/pat-e/sbox-pack/main/install.sh)
```

As a user with `sudo`, download it first, then run it:

```bash
curl -fsSLO https://raw.githubusercontent.com/pat-e/sbox-pack/main/install.sh
sudo bash install.sh
```

(`sudo bash <(curl …)` does not work: sudo closes the pipe that bash would read the script from.)

This link always installs the **newest release**, never the work in progress on `main`:
- The `install.sh` on `main` only looks up the newest release tag (`git ls-remote`). That is the newest final version (`vX.Y.Z`), or the newest test version (`vX.Y.Z-rc.N`) while no final one exists.
- It then fetches that release with git and runs the release's own `install.sh`.
- That copy carries the checksum of the release's `SHA256SUMS` and checks every file against it. A half-finished change on `main` or a tampered copy can't reach your server.

`install.sh` is the only file that is downloaded outside git. Releases come from the repository in `SBOX_REPO_URL` at the top of `install.sh`, which can be any git server (see [Using another git server](../README.md#using-another-git-server)). The installer saves it as `SBOX_GIT_URL` in `/etc/sbox-pack/sbox.conf` for later updates.

To install one particular release, put its tag in front: `SBOX_REF=v0.1.0-rc.5 bash <(curl -fsSL …/main/install.sh)`. You can also run that release's own `install.sh` (the file in the tag).

Running the installer on a server that already has an **older** sbox-pack offers to update it in place (the same steps as `sudo sbox update`, below) instead of installing again.

What the installer does:
1. Checks for Debian 13, amd64, root, and that no other panel or installer is present. It changes nothing if a check fails.
2. Installs `git` and `ca-certificates` if they are missing, fetches the release tag with git into `/var/cache/sbox-pack` and checks it: the tag, the hash of `SHA256SUMS` against the pin in `install.sh`, every file against `SHA256SUMS`, and no symbolic links or submodules. If anything does not match, or the server cannot be reached, it stops with the URL, the tag and git's message, and nothing else is changed.
3. Copies the sbox-pack core to `/opt/sbox-pack` and installs the base tools (curl, gnupg, whiptail, sudo, git), the eza and PowerShell apt sources, and unattended security upgrades.
4. Opens the TUI.
5. At the very end, asks `Reboot now? [Y/n]`. A fresh boot starts every service with its final settings. Unattended installs reboot only with `SBOX_REBOOT=yes` in the answers file.

## What the TUI asks

1. **Master user**: username and password (entered twice).
   - It is created as a normal login user in group `sudo`, and sudo **asks for the password** (no NOPASSWD).
   - **An existing login user can be used**, such as the first user the Debian installer makes you create (it is offered as the default). After a yes/no notice, that user keeps its home, files and SSH keys, joins group `sudo` and gets the master password as its login password (type its current password to keep it).
   - It is the only user allowed over SSH and the only FTP user not chrooted.
   - Its password is also used for the web apps' basic auth.
   - **One login for everything (single sign-on):** after the browser's web login, Sonarr, Prowlarr, Syncthing and qBittorrent open without a second login. qui and Jellyfin cannot trust the web login, so they use the master user and password as their own login; FileBrowser asks for it too, behind the web login, because it can delete anything in your home (its share links stay public, [apps/filebrowser.md](apps/filebrowser.md)); so do apps that talk to qBittorrent with a login (Sonarr, Prowlarr). qui connects with qBittorrent's API key instead (the guide below says how), so a password change does not affect it. Only password hashes are stored. `sudo sbox logins` sets it all again.
2. **App checklist**: only the apps you tick are downloaded and installed. Some apps ask their own questions while they install (hostname for Let's Encrypt, fail2ban ignore list, WireGuard keys, …). The answers stay on your server.
3. **SSH port** (always, from the `base` app). At the very end of the run, sshd switches to that port, allows only the master user and refuses root. You then log in again **in a new terminal** and confirm in the dialog. If you choose Undo, or don't answer within 3 minutes, the previous SSH settings come back by themselves, so a mistake can't lock you out.

There is also a non-interactive mode (answers file / environment variables), mainly for testing. It leaves the SSH change staged unless the answers file says `SBOX_SSH_CONFIRM=yes`.

The `base` app also sets up RAID and SMART monitoring (when the machine has md arrays or SMART disks) and a health check every minute. Problems show up as alerts in the dashboard; nothing is mailed.

It also switches TCP to **BBR** (`/etc/sysctl.d/60-sbox-tcp-bbr.conf`) instead of Debian's cubic. A single connection from the server then reaches far more of the line rate over the internet: on a gigabit VM the speed test's download went from about 500 to about 880 Mbit/s. That helps everything the server sends: the speed test, FileBrowser and nginx downloads, seeding. Docker apps take it when their container starts. A file of your own that sorts later (for example `/etc/sysctl.d/99-local.conf` with `net.ipv4.tcp_congestion_control = cubic`) overrides it.

With it come larger socket buffers and the queue discipline **fq** (`/etc/sysctl.d/61-sbox-net-buffers.conf`, applied with `sysctl --system`; the interface of the default route switches to fq at once, every other one at the next boot). The same values serve 1 and 10 Gbit/s servers: they are only upper limits (16 MB) for the kernel's autotuning and for programs that ask for a buffer size (rTorrent asks for 4 MB and used to get 208 KB). A connection's buffers grow only as far as its speed times its round-trip time needs, so on a 1 Gbit/s line a slow or idle peer costs nothing extra, and the total for all connections stays capped by `net.ipv4.tcp_mem`, which the kernel sizes from the RAM and sbox-pack does not touch. A later file of your own overrides any of these values.

## Apps

| App | What | Runs as |
|---|---|---|
| `nginx` | Web front door + Let's Encrypt (certbot, auto-renewal) | native |
| `nftables` | Firewall (default-drop, Docker-safe, timed auto-revert) | native |
| `fail2ban` | SSH, nginx and FTP jails with nftables bans | native |
| `vsftpd` | FTP over TLS, chrooted FTP-only users | native |
| `wireguard` | WireGuard server (e.g. as a VPN exit), peer config generator | native |
| `dashboard` | Server dashboard: load, disks, RAID, services, alerts, traffic | native |
| `openspeedtest` | Browser speed test at `/speedtest/` | native (static) |
| `cli-tools` | glances (with the containers list), btop, htop, fastfetch, eza, PowerShell (`ll` alias; fastfetch at SSH login) | native |
| `rclone` | rclone (cloud storage sync and mount), from its newest GitHub release; FUSE allows `--allow-other` mounts | native |
| `sonarr`, `prowlarr`, `sabnzbd`, `qbittorrent`, `qui`, `syncthing`, `flaresolverr`, `filebrowser`, `filezilla`, `jdownloader` | Web apps | Docker |
| `rtorrent` | rTorrent + ruTorrent ([crazymax/rtorrent-rutorrent](https://github.com/crazy-max/docker-rtorrent-rutorrent)); peers on 61963/tcp | Docker |
| `jellyfin` | Media server (optional, off by default) | Docker |

**Browser add-ons for ruTorrent**, such as [Torrent to Web](https://github.com/DASPRiD/Torrent-to-Web): use `https://<your host>/rutorrent` as the URL with the master user and password. ruTorrent refuses changes sent from other websites (its own check is off in the image, so nginx does it), but lets add-ons through: their requests carry the browser's add-on Origin, which no web page can send.

**Connecting the apps to each other** (Prowlarr → Sonarr, FlareSolverr, the download clients in Sonarr and Prowlarr, qui → qBittorrent): `~/step_by_step_guide.txt` in the master user's home lists the steps for the installed apps with the exact values (container names, ports, URL bases, categories, and the command that prints each API key). An optional step: a Sonarr release profile that skips program files (`.exe`, `.iso`, …). sbox-pack rewrites it after every `sbox install`, `sbox remove` and `sbox update`.

Categories keep each app's downloads apart: Sonarr uses `tv-sonarr` (torrents) and `sonarr` (SABnzbd), Prowlarr's own grabs use `prowlarr`. sbox-pack creates the categories `sonarr` and `prowlarr` in SABnzbd; the torrent clients create theirs on the first download. SABnzbd downloads to `~/Downloads/incomplete` and `~/Downloads/complete`, where Sonarr sees them at the same path, and picks up `.nzb` files dropped into `~/Downloads/import` (a handy folder to share with Syncthing).

- **Docker apps** live in one `~/docker/docker-compose.yml`, one profile per app. Installing or removing an app switches its profile in `~/docker/.env`.
- Web UIs listen on `127.0.0.1` only and are reached through nginx with HTTPS.
- The first Docker app pulls in **docker-ce** from download.docker.com and puts the master user in group `docker` (Docker's post-install setup: `docker` without sudo). That group is root-equivalent; see [src/docker/README.md](../src/docker/README.md).

## The `sbox` command

| Command | Does |
|---|---|
| `sudo sbox` | Opens the app checklist again (tick to install, untick to remove) |
| `sudo sbox install <app...>` | Install apps |
| `sudo sbox remove <app> [--purge]` | Remove an app. Its config is kept unless `--purge` |
| `sbox list` | Installed and available apps |
| `sudo sbox update [--check]` | Update sbox-pack, then packages and containers (see below). `--check` also lists the Docker apps with a new image |
| `sudo sbox update <docker-app>... [--check]` | Update only these Docker apps, e.g. `sudo sbox update sonarr` |
| `sudo sbox update rclone [--check]` | Install rclone's newest release from GitHub |
| `sudo sbox rollback` | Go back to the previous sbox-pack version |
| `sudo sbox logins [app...]` | Set the apps' own logins to the master user and password |
| `sudo sbox adduser <name>` | Create an **FTP-only** user (no shell, no SSH, no sudo) |
| `sudo sbox deluser <name>` | Delete an FTP-only user |
| `sudo sbox passwd <name>` | Change a password: an FTP-only user's, or the master's everywhere (see below) |
| `sbox users` | List FTP-only users |
| `sudo sbox fixperms <name>` | Fix ownership/permissions in an FTP user's home |
| `sudo sbox wg peer add <name>` | Add a WireGuard peer (also `peer list`, `peer show <name> [--qr]`, `peer remove <name>`) |
| `sudo sbox wg --status` | WireGuard interface, peers, forwarding and NAT |

Example: `sudo sbox adduser ftpfriend`

**A new master password** (for example after it leaked): `sudo sbox passwd <master>` asks for the new one twice and sets it everywhere sbox-pack set the master password:
- the Linux login (SSH, sudo, FTP) and the web login (nginx, ruTorrent);
- the logins of FileBrowser, qui, Jellyfin (until its first-start wizard is done) and qBittorrent;
- the download clients in Sonarr and Prowlarr that log in to this server's qBittorrent or rTorrent as the master.

At the end it lists what is left to change by hand: qui's qBittorrent instance if it logs in with user and password instead of the API key, and programs elsewhere that log in as the master (FTP programs, phone apps, passwords saved in browsers). Logins that are open now (SSH sessions, see `who`) may stay open until they end. If an app could not take the new password, fix the app and run the command again with the same password: the logins stay as they are and the apps get it again.

Every command that does work ends with how long it took, e.g. `sbox update: done in 1 min 05 s.` (or `stopped after …` when it failed), so a step that suddenly takes longer stands out. A fresh install ends with `sbox-pack install: done in …`.

Unlike Swizzin's `box adduser`, `sbox adduser` creates **FTP-only** accounts.

## How updates work

`sudo sbox update` does these things, in this order:
1. **Self-update:** fetches the newest release of sbox-pack with git into a local copy (`/var/cache/sbox-pack`, root only; only what changed is transferred) and checks every file against that release's checksums, as a fresh install does. Apps installed later take their files from that copy, without downloading again. The repository is the `SBOX_GIT_URL` line in `/etc/sbox-pack/sbox.conf` (any git server; change that line to move). If git cannot reach it, or the copy there does not match the release's checksums, the update stops before changing anything and names the URL, the tag and the reason; there is no other way of downloading. The previous version stays in `/opt/sbox-pack.prev`, so `sudo sbox rollback` goes back.
   - A server on a final version (`vX.Y.Z`) only takes final versions.
   - A server on a test version (`vX.Y.Z-rc.N`) also takes newer test versions.
   - `--check` only shows the installed and the newest version.
   - `--to <tag>` picks a newer release.
2. **Migrations:** applies changes to sbox-pack's own config files, each one exactly once.
3. **Packages:** `apt-get full-upgrade`. Config files you or sbox-pack changed are kept.
4. **App hooks:** apps with an update step of their own (rclone, Syncthing's settings).
5. **Containers:** asks each image server whether the image has changed (a small request that compares the image's digest and downloads nothing), then pulls only the images that changed. Every image follows `latest`; pin one in `~/docker/docker-compose.override.yml`. An image whose server does not answer the check is pulled to find out. Only an app that got a new image is stopped, its settings saved as `~/backup/docker/<app>-before-update.7z` (7-Zip, one per app; `--no-backup` skips it) and started on the new image; every other app keeps running. Old images are removed. An image server can refuse downloads for a moment when many come at once (lscr.io: "error from registry: retry-after …"). The pull is then tried twice more (after 20 and 60 seconds); if images are still missing, the apps whose image arrived are updated, the others keep running the version they have, and `sbox update` finishes everything else and ends with an error: run it again later.
6. **Refresh:** firewall, fail2ban and the dashboard, as after every `sbox install`.

sbox-pack has no version logic of its own for apps. Debian and the container images handle that.
The exception is rclone: Debian 13's package is from 2022, so the `rclone` app installs the official
`.deb` of rclone's newest GitHub release (checked against GitHub's SHA-256), and `sudo sbox update rclone`
follows later releases.

`sudo sbox update sonarr` (any installed Docker app, several at once too) does step 5 for those apps only: the image check, a pull if there is a new image, the backup and the switch, with the app's own hook first (Syncthing). Nothing else is updated, and an app you stopped stays stopped when it has no new image. `sudo sbox update --check` shows the installed and newest sbox-pack and, per Docker app, `up to date`, `UPDATE available` or `no answer from the image server`, without changing anything.

## Dashboard

`https://<your host>/panel/` opens a login form (like Swizzin's panel) until
you have logged in. It takes your web login, and the browser then keeps that
login for the whole site, so `/rutorrent/`, `/sonarr/` and the other apps open
without asking until the browser is closed. Opening an app directly still
shows the browser's login window, as before. **Log out** (top right) ends it:
Chrome forgets the login everywhere, Firefox for the dashboard (apps already
open there stay logged in until Firefox is closed). The form is checked by
nginx like the login window, so fail2ban counts wrong passwords the same way.

The dashboard has four pages:

- **Overview**, laid out like Swizzin's panel: load, RAM, IOWait and uptime; the services, Docker apps included, with their buttons; system (with fastfetch's summary when the cli-tools app is installed, plus the server's public IPv6 address when it has one), disks and RAM; network traffic (live in KiB/s and MiB/s as in Swizzin, so a gigabit line tops out near 112 MiB/s, plus vnStat's hours, days and top days). Open alerts show on top while there are any.
- **Containers**: every container with its state, status and image, and buttons to start, stop or restart an installed app (`docker compose start|stop|restart <app>`; a newly pulled image is only put in place by `sudo sbox update`, which saves the app first).
- **Health**: alerts (acknowledge them there; an mdadm or SMART event alert, which nothing ever marks as over, then moves to the history within a minute, and the same event again opens a new alert; mdadm's harmless start-up messages for an array that stays active, "DeviceDisappeared" and "NewArray", go straight to the history), failed units, RAID and SMART, certificates and timers, fail2ban bans and WireGuard peers. Blocks with nothing to show, such as RAID and SMART on a VM, are left out.
- **Alerts**: the current alerts and the **history**, i.e. every alert whose cause is gone, with when it opened, when it was resolved, how long it lasted and how often it was seen.
  - **Export as text file** downloads both lists as a `.txt` file.
  - **Purge** hides history older than 30, 60 or 90 days, or all of it, on this page and in the export. Current alerts are never purged.
  - The server itself keeps the newest 1000 history entries. To delete them for real: `sudo sbox-alert purge 30` (or `all`); `sudo sbox-alert history` lists them in the terminal.

Disk space alerts start when a filesystem's free space drops below **10 %** (a warning) and **5 %** (critical); the disk bar turns yellow and red at the same points. On big disks a percentage warns far too early (10 % of 29 TiB is almost 3 TiB), so the levels are yours to set in `/etc/sbox-pack/alerts.conf`, as a percentage or an amount:

```
DISK_WARN_FREE=1TiB
DISK_CRITICAL_FREE=300GiB
```

`GB`/`TB` are decimal units as on disk labels, `GiB`/`TiB` (or `G`/`T`) binary units as the dashboard and `df -h` show them, and `off` turns a level off. The file explains itself; the dashboard follows within a minute, and its Health page shows the levels in use. sbox-pack installs the file once and never changes it afterwards. A value it cannot read raises an alert of its own, and the default applies until it is fixed.

Certificate alerts follow the certificate's lifetime: a warning when less than a quarter of it is left (certbot renews with a third left, so it has been failing for days), and a separate critical alert under 7 days.

The service buttons start, stop, restart, enable or disable the bare services of installed apps (nginx only reload/restart).

It runs as the system user `sboxdash` on 127.0.0.1:8333. The buttons use sudo, limited by `/etc/sudoers.d/sbox-dash` to the exact `systemctl` command lines for the installed apps (generated after every install/remove, no wildcards). It never gets the Docker socket: a root timer writes the container list to a file it reads. Try it locally with fake data:

```
python3 src/dashboard/sbox_dash.py --config src/dashboard/config.example.toml --sample-data src/dashboard/sample-data
```

and open http://127.0.0.1:8333/panel/.

## Your own web page

Everything no app claims (`https://<your host>/`, `/about/`, …) is served from
`/srv/www`, which the nginx app creates empty and owned by the master user. While
it is empty every such path answers 404, as before. Put an `index.html` there
(scp, FTP as the master user, or an editor on the server) and it is your public
home page; sub-folders, a private part behind the web login and a second domain
are explained in [website.md](website.md). sbox-pack never changes or deletes
what is in `/srv/www`.

## Config files and your edits

sbox-pack installs whole config files and keeps **no `.bak` copies** next to them. Where it replaces one of Debian's files (`/etc/vsftpd.conf`, `/etc/smartd.conf`, `/etc/fuse.conf`, `/etc/glances/glances.conf`, `/etc/nftables.conf`), Debian's original settings stay in the file as comment lines right above sbox-pack's (`#setting=value`): move the `#` to switch back. `sudo sbox remove <app> --purge` gives such a file back to its Debian package.

Edit them freely. sbox-pack remembers what it installed (`/var/lib/sbox-pack/files.sha256`). When an install or update would replace a file you changed, your version is first copied to `~/backup/<date>/<full path>` (only you can read it), and a notice shows the `diff -u` command to compare it with the new one.

## Security notes

- The master user's `sudo` always asks for a password. sbox-pack's only NOPASSWD rule is a fixed, wildcard-free whitelist that lets the dashboard start/stop specific services and the containers of installed apps. The dashboard never gets access to Docker itself (that would be root access): a container button starts a root job, `sbox-container@<action>-<app>.service`, which checks the request again.
- FTP-only users get the shell `/usr/sbin/nologin`, are chrooted to their home, can't log in over SSH (`AllowUsers` / `DenyGroups`) and have no sudo.
- SSH: root login is disabled, and only the master user is allowed.
- Container ports bind to `127.0.0.1`. The only public ports are explicit P2P/sync exceptions.
- IPv6: on a server with a public IPv6 address the containers use IPv6 too, so trackers and peers that have only IPv6 work, and the P2P/sync ports also accept IPv6 (`SBOX_DOCKER_IPV6` in `/etc/sbox-pack/sbox.conf`; [docker/README.md](../src/docker/README.md#the-compose-project-docker)). qBittorrent uses IPv6 fully; rTorrent depends on the version in its image.
- The firewall never flushes Docker's or fail2ban's rules. Every firewall change is applied with a timed auto-revert.
- **No secrets in this repo.** Passwords are never passed as arguments or logged. Server-specific values live only on the server.

## More documentation

See [the documentation index](README.md) for the other documents.

## Credits

sbox-pack is **not affiliated with Swizzin**. It is inspired by [Swizzin](https://swizzin.ltd/)'s installer and `box` command. Thanks to the Swizzin project for the idea and the years of work behind it.

## License

[MIT](../LICENSE). The apps sbox-pack installs (Docker images, Debian packages, OpenSpeedTest, rclone) keep their own licenses.
