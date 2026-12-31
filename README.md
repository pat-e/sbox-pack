# <img src="docs/icon.svg" width="30" height="30" alt="" align="top"> sbox-pack

Installer and manager for fresh **Debian 13 (amd64)** seedbox and media servers. A whiptail TUI and the `sbox` CLI set up Docker web apps in a single Compose stack behind native **nginx + Authelia (1FA/2FA TOTP) + Let's Encrypt**, with **nftables**, **fail2ban**, **vsftpd**, **WireGuard**, and a lightweight server dashboard.

![sbox-pack dashboard](docs/dashboard.png)

## Install

On a freshly installed Debian 13 host, from a root shell:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/pat-e/sbox-pack/main/install.sh)
```

Or with `sudo` (download first, because `sudo` closes process-substitution fds):

```bash
curl -fsSLO https://raw.githubusercontent.com/pat-e/sbox-pack/main/install.sh
sudo bash install.sh
```

- Always pulls the latest **release tag** via `git` and verifies every file against `SHA256SUMS` — never installs `main` directly.
- Refuses to modify anything if the host is not a fresh Debian 13 or already has another panel installed.
- Works with any git server or fork (`SBOX_REPO_URL` at the top of `install.sh`; see [docs/development.md](docs/development.md#using-another-git-server-or-forking)).
- Interrupted installs can be finished anytime with `sudo sbox resume` (or `install.sh --resume`).

## Stack

- **Host services:** nginx + bare-metal Authelia (optional TOTP 2FA) + certbot, nftables, fail2ban, vsftpd (FTP over TLS, chrooted FTP-only users), WireGuard exit node, dashboard (`/panel/`), OpenSpeedTest (`/speedtest/`), rclone, CLI tools (`glances`, `btop`, `htop`, `fastfetch`, `tmux`, `eza`, `pwsh`).
- **Docker apps** *(single `~/docker/docker-compose.yml` with profiles)*: Sonarr, Prowlarr, SABnzbd, NZBGet *(optional)*, qBittorrent, qui, rTorrent / ruTorrent, Syncthing, FlareSolverr, SFTPGo, FileZilla, JDownloader, webircchat *(Web IRC & XDCC)*, Jellyfin *(optional)*, Website *(nginx + PHP in Docker, optional)*.

All web apps share one hostname (`https://<host>/<app>/`) behind a unified login, with container web UIs bound to `127.0.0.1` only.

## Everyday commands

```bash
sudo sbox                       # interactive app checklist (install / remove)
sudo sbox install <app...>      # install one or more apps
sudo sbox remove <app>          # remove an app (keeps config unless --purge)
sudo sbox update [--check]      # update sbox-pack, apt packages, and containers
sudo sbox backup [app...]       # back up Docker app configs (+ ~/website) to ~/backup/backup-sbox.7z
sudo sbox restore <archive.7z>  # restore Docker app configs on this or another server
sbox list                       # show installed and available apps
sudo sbox adduser <name>        # create an FTP-only user
sudo sbox wg peer add <name>    # add a WireGuard peer
sudo sbox authelia totp         # set up (or rotate) TOTP 2FA (totp-off disables)
sudo sbox f2b status            # inspect fail2ban jails, bans, whitelist, and blacklist
sbox hostname                   # inspect hostname, Docker env, and certs (set <host> to rename)
```

Dashboard: `https://<host>/panel/`

> [!NOTE]
> Jumping across several releases with `sudo sbox update` runs every intermediate config migration in order and may pause briefly (sometimes 1–2 minutes) during service restarts or container updates — let it finish rather than interrupting it.

## Documentation

- [Full guide](docs/guide.md) — install flow, `sbox` commands, updates, dashboard, security model
- [Docker apps](src/docker/README.md) — Compose profiles, images, pinning, per-app defaults, backups
- [App references](docs/README.md) — [nginx locations](docs/apps/nginx.md), [public ports](docs/apps/ports.md), [Docker networks](docs/apps/network.md), [SFTPGo](docs/apps/sftpgo.md), [WireGuard](docs/apps/wireguard.md), [website container](docs/website.md)
- [Development & releases](docs/development.md) — repo layout, tests, mirroring/forking, cutting releases

## Credits & License

Inspired by [Swizzin](https://swizzin.ltd/) and its `box` command, with no affiliation to the Swizzin project.

[MIT](LICENSE). Installed third-party software (Debian packages, Docker images, OpenSpeedTest, rclone) retains its own licenses.
