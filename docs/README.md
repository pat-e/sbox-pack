# sbox-pack documentation

Start with the [README](../README.md) for a short overview and the install command.

## Using sbox-pack

| Document | What it explains |
|---|---|
| [guide.md](guide.md) | **The full guide.** Requirements, what the installer does and asks, the master user and single sign-on, every app, every `sbox` command, how updates and rollbacks work, the dashboard, your own config edits, security notes |
| [../src/docker/README.md](../src/docker/README.md) | **The Docker apps.** The engine and what group `docker` means, the Compose project in `~/docker`, pinning one app to a version, each app's image, ports and first-run settings (Syncthing's initial settings and how to reset them, qBittorrent, rTorrent, …), restoring an app from its update backup |
| [website.md](website.md) | **Your own web page.** A home page at `https://<host>/` from `/srv/www`, sub-folders (public or behind the web login), download folders with a file list (one or several in one file), why no PHP, uploading files, a second domain with its own certificate |
| [apps/filebrowser.md](apps/filebrowser.md) | **FileBrowser.** Why FileBrowser Quantum, its two logins, share links (time-limited or permanent, direct links for MPV or a Chromecast), exactly which paths are public and why, what changed for servers that had the original FileBrowser |
| [apps/wireguard.md](apps/wireguard.md) | **WireGuard.** The exit node, adding and removing peers, client files and QR codes, importing an existing server |

## Reference

| Document | What it explains |
|---|---|
| [apps/nginx.md](apps/nginx.md) | Every web location (`/sonarr/`, `/panel/`, …), and which few skip the web login, and why |
| [apps/ports.md](apps/ports.md) | Every public port the firewall opens, and for which app |
| [apps/network.md](apps/network.md) | The Docker networks: which apps can reach which, and why that replaces a second login |
| [../src/speedtest/README.md](../src/speedtest/README.md) | How OpenSpeedTest is fetched, pinned and served |

## Working on sbox-pack

| Document | What it explains |
|---|---|
| [development.md](development.md) | The repository layout (`src/` and why a release has it at the top), the checks, running the dashboard with fake data, cutting a release |
