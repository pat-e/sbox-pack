# sbox-pack

**A Swizzin-style installer helper for fresh Debian 13 seedbox / media servers.**
A whiptail installer and an `sbox` manager command set up a modern, up-to-date stack:
Docker-based web apps in **one Compose file with profiles**, native **nginx + certbot**, **nftables**, **fail2ban**, **vsftpd** and **WireGuard**.

> **Status: work in progress.** sbox-pack is being designed and built. **Nothing has been released yet.** The one-liner below does not work until the first release tag exists. Don't use it on a server you care about yet.

## What it is (and isn't)

- An installer for a **freshly installed Debian 13** server. Every run starts from a clean system.
- It does **not** convert, migrate or remove an existing setup. On a system that already has another panel or installer, it stops without changing anything.
- Every config, unit and script comes from this repo. Nothing is hidden.

## Requirements

- Fresh **Debian 13 (trixie)**, amd64.
- Root access (or a user with `sudo`).
- A DNS name pointing at the server (for Let's Encrypt), and ports 80/443 reachable.

## Install

```bash
bash <(curl -sL https://raw.githubusercontent.com/pat-e/sbox-pack/<tag>/install.sh)
```

Replace `<tag>` with a release tag (e.g. `v1.0.0`). **Always pin a tag, never `main`.** The installer fetches every other file from that same tag and checks it against the tag's `SHA256SUMS`, so a half-finished change on `main` can't break your install.

What `install.sh` does:
1. Checks for Debian 13 and root.
2. Installs **apt-fast** first. All later package installs go through it.
3. Opens the TUI.

## What the TUI asks

1. **Master user**: username and password (entered twice).
   - It is created as a normal login user in group `sudo`, and sudo **asks for the password** (no NOPASSWD).
   - It is the only user allowed over SSH and the only FTP user not chrooted.
   - Its password is also used for the web apps' basic auth.
2. **App checklist**: only the apps you tick are downloaded and installed. Some apps ask their own questions while they install (hostname for Let's Encrypt, fail2ban ignore list, WireGuard keys, …). The answers stay on your server.

There is also a non-interactive mode (answers file / environment variables), mainly for testing.

## Apps

| App | What | Runs as |
|---|---|---|
| `nginx` | Web front door + Let's Encrypt (certbot, auto-renewal) | native |
| `nftables` | Firewall (default-drop, Docker-safe, timed auto-revert) | native |
| `fail2ban` | SSH, nginx and FTP jails with nftables bans | native |
| `rtorrent` | rTorrent + ruTorrent | native |
| `vsftpd` | FTP over TLS, chrooted FTP-only users | native |
| `wireguard` | WireGuard server (e.g. as a VPN exit), peer config generator | native |
| `dashboard` | Server dashboard: load, disks, RAID, services, alerts, traffic | native |
| `openspeedtest` | Browser speed test at `/speedtest/` | native (static) |
| `cli-tools` | glances, btop, htop, eza, PowerShell | native |
| `sonarr`, `prowlarr`, `sabnzbd`, `qbittorrent`, `syncthing`, `flaresolverr`, `filebrowser`, `filezilla`, `jdownloader` | Web apps | Docker |
| `jellyfin` | Media server (optional, off by default) | Docker |

- **Docker apps** live in one `~/docker/docker-compose.yml`, one profile per app. Installing or removing an app switches its profile in `~/docker/.env`.
- Web UIs listen on `127.0.0.1` only and are reached through nginx with HTTPS.

## The `sbox` command

| Command | Does |
|---|---|
| `sudo sbox` | Opens the app checklist again (tick to install, untick to remove) |
| `sudo sbox install <app...>` | Install apps |
| `sudo sbox remove <app> [--purge]` | Remove an app. Its config is kept unless `--purge` |
| `sbox list` | Installed and available apps |
| `sudo sbox update [--check]` | Update sbox-pack, then packages and containers (see below) |
| `sudo sbox rollback` | Go back to the previous sbox-pack version |
| `sudo sbox adduser <name>` | Create an **FTP-only** user (no shell, no SSH, no sudo) |
| `sudo sbox deluser <name>` | Delete an FTP-only user |
| `sudo sbox passwd <name>` | Change an FTP-only user's password |
| `sbox users` | List FTP-only users |
| `sudo sbox fixperms <name>` | Fix ownership/permissions in an FTP user's home |

Example: `sudo sbox adduser ftpfriend`

Unlike Swizzin's `box adduser`, `sbox adduser` creates **FTP-only** accounts.

## How updates work

`sudo sbox update` does four things, in this order:
1. **Self-update:** fetches the newest release tag of sbox-pack. The previous version is kept for `sbox rollback`.
2. **Migrations:** applies changes to sbox-pack's own config files, each one exactly once.
3. **Packages:** `apt-fast full-upgrade`.
4. **Containers:** `docker compose pull && docker compose up -d` for the enabled apps.

sbox-pack has no version logic of its own for apps. Debian and the container images handle that.

## Security notes

- The master user's `sudo` always asks for a password. sbox-pack's only NOPASSWD rule is a fixed, wildcard-free whitelist that lets the dashboard start/stop specific services.
- FTP-only users get the shell `/usr/sbin/nologin`, are chrooted to their home, can't log in over SSH (`AllowUsers` / `DenyGroups`) and have no sudo.
- SSH: root login is disabled, and only the master user is allowed.
- Container ports bind to `127.0.0.1`. The only public ports are explicit P2P/sync exceptions.
- The firewall never flushes Docker's or fail2ban's rules. Every firewall change is applied with a timed auto-revert.
- **No secrets in this repo.** Passwords are never passed as arguments or logged. Server-specific values live only on the server.

## Documentation

A fuller user guide will follow in `docs/`.

## Credits

sbox-pack is **not affiliated with Swizzin**. It is inspired by [Swizzin](https://swizzin.ltd/)'s installer and `box` command. Thanks to the Swizzin project for the idea and the years of work behind it.

## License

To be decided (placeholder).
