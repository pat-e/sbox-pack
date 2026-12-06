# <img src="docs/icon.svg" width="30" height="30" alt="" align="top"> sbox-pack

**A Swizzin-style installer helper for fresh Debian 13 seedbox / media servers.**
A whiptail installer and the `sbox` command set up Docker web apps (one Compose file with profiles) behind native **nginx + Let's Encrypt**, with **nftables**, **fail2ban**, **vsftpd**, **WireGuard** and a server **dashboard**.

> **Status: v0.1.0, the first release.** Tested on a Debian 13 VM and with a full test install of every app. Let's Encrypt and WireGuard are tested only in containers so far, not yet on a server with a public IP.

## Install

On a **freshly installed Debian 13** (amd64), from a root shell:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/pat-e/sbox-pack/main/install.sh)
```

As a user with `sudo`: download it first, then run `sudo bash install.sh`:

```bash
curl -fsSLO https://raw.githubusercontent.com/pat-e/sbox-pack/main/install.sh
sudo bash install.sh
```

The link always installs the **newest release**, checked file by file against that release's checksums. It never installs the work in progress on `main`.
The installer asks for a master user, the apps you want and the SSH port. It stops without changing anything on a system that isn't a fresh Debian 13.

`install.sh` is the only file downloaded directly. Everything else comes with plain `git` (installed automatically if missing) from the repository named at the top of `install.sh`.

## Using another git server

sbox-pack installs and updates from **any git server**: GitHub, Forgejo, Gitea, GitLab, or a bare repository over HTTPS. It uses only standard git commands, so it needs no web API, raw-file links or archive downloads.

- **Fresh install:** edit the one line at the top of `install.sh` before running it:
  ```bash
  SBOX_REPO_URL="https://git.example.com/you/sbox-pack.git"   # any git server works
  ```
  (or set `SBOX_REPO_URL=...` in the environment for one run). The pins below that line stay as they are: every file is still checked against the release's checksums, whichever server it comes from.
- **Installed servers:** the installer saves the URL as `SBOX_GIT_URL=...` in `/etc/sbox-pack/sbox.conf`, and `sudo sbox update` fetches from there. To move to another server later, change that one line.
- **The mirror must include the tags** (`vX.Y.Z`). sbox-pack installs only release tags, never branches. When you mirror, push the tags too (`git push --mirror`, or `git push <remote> --tags`).

If the server can't be reached or its copy doesn't match the release, the installer or `sbox update` stops. It names the URL, the tag and git's message, and leaves the server as it was. There is no fallback to another host.

## Forking

1. Fork or copy the repository to your git server.
2. Set your URL and make a release:
   ```bash
   src/scripts/release.sh --repo-url https://git.example.com/you/sbox-pack.git v1.0.0
   ```
   This commits the URL into `install.sh` on your branch (once), then builds the release: checksums, the two pins in `install.sh`, the commit and the tag.
3. Push the branch and the tag: `git push origin main v1.0.0`.

Servers then install with your `install.sh` (the copy on `main` picks your newest tag), and `sbox update` follows your releases. Details: [docs/development.md](docs/development.md#releases).

## Apps

nginx + Let's Encrypt · nftables · fail2ban · vsftpd (FTP over TLS) · WireGuard · dashboard · OpenSpeedTest · CLI tools · rclone ·
Sonarr · Prowlarr · SABnzbd · qBittorrent · qui · rTorrent/ruTorrent · Syncthing · FlareSolverr · FileBrowser (Quantum) · FileZilla · JDownloader · Jellyfin (optional)

All web apps share one host name (`https://<host>/sonarr/`, `/panel/`, …), sit behind one web login, and listen on `127.0.0.1` only.

## Everyday use

```bash
sudo sbox                     # checklist: tick to install, untick to remove
sudo sbox install sonarr      # install an app
sudo sbox remove sonarr       # remove it (config kept; --purge deletes it)
sudo sbox update              # sbox-pack, Debian packages and containers
sbox list                     # what is installed
sudo sbox adduser ftpfriend   # an FTP-only user
```

The dashboard is at `https://<your host>/panel/`.

## Documentation

Everything else is in [docs/](docs/README.md): the full guide (install steps, every command, how updates work, security), the web locations and public ports, WireGuard, the Docker apps, and how the repository is built and tested.

## Credits and license

sbox-pack is **not affiliated with Swizzin**. It is inspired by [Swizzin](https://swizzin.ltd/)'s installer and `box` command. Thanks to the Swizzin project for the idea and the years of work behind it.

License: [MIT](LICENSE). The apps sbox-pack installs (Docker images, Debian packages, OpenSpeedTest, rclone) keep their own licenses.
