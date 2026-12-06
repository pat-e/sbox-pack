# Docker apps

The `docker` app installs Docker Engine and sets up one Compose project in
the master user's home. Every Docker app (Sonarr, qBittorrent, ...) is one
service in it.

## Engine

- `docker-ce`, `docker-ce-cli`, `containerd.io`, `docker-buildx-plugin`,
  `docker-compose-plugin` from download.docker.com (`docker.sources`; the key
  is installed only after its fingerprint
  `9DC8 5822 9FC7 DD38 854A E2D8 8D81 803C 0EBF CD88` matched). Debian's
  `docker.io` and `docker-compose` (v1) are never installed: apt would swap
  them against docker-ce. (`python3-docker`, the Python library glances
  uses for its containers list, is fine: it talks to docker-ce's socket.)
- `daemon.json` → `/etc/docker/daemon.json`:
  - `json-file` logs, 10 MB × 3 per container, so container logs cannot
    fill the disk;
  - `ip-forward-no-drop`: Docker turns on IP forwarding but leaves the
    iptables FORWARD policy at ACCEPT, so the WireGuard exit keeps working.
- Docker's rules live in its own iptables-nft tables. sbox-pack's firewall
  (`table inet sbox`) never flushes them.

## The master user is in group `docker`

As in Docker's
[post-install guide](https://docs.docker.com/engine/install/linux-postinstall/#add-your-user-to-the-docker-group),
the master user is in group `docker`, so `docker` and `docker compose` work
without sudo (from the next login on).

**That group is root-equivalent.** Anyone who can run `docker` can start a
container that mounts `/` and change any file, without the sudo password.
Protect the master account like root: SSH keys or a strong password,
fail2ban, and nothing else logged in as that user. `sbox remove docker`
takes the user out of the group again.

## The Compose project: `~/docker`

| File | Written by | Notes |
|---|---|---|
| `docker-compose.yml` | `sbox-compose install` | rendered from `compose.d/*.yml`; do not edit |
| `docker-compose.override.yml` | you (optional) | Compose merges it on top; no re-render touches it |
| `.env` | the docker app, once (from `.env.example`) | `PUID`, `PGID`, `UMASK`, `TZ`, `SBOX_HOME`, `COMPOSE_PROFILES`. No secrets |
| `<app>/` | the app's install script | the app's config (`/config` in the container) |
| `<app>/<file>` from `seed/<app>/` | the app's install script, only while missing | settings an app must have at its first start: SABnzbd's `url_base`, FileBrowser's `config.yaml` (baseURL, its admin). The app owns the file afterwards |

- Every service has `profiles: ["<app>"]`. `sbox install <app>` adds the app
  to `COMPOSE_PROFILES` and runs `docker compose up -d <app>`; `sbox remove
  <app>` stops and removes the container, drops the profile and keeps
  `~/docker/<app>/` unless `--purge`. Download and media directories are
  never deleted.
- Compose commands from sbox-pack run as the master user in `~/docker`.
- **Networks.** The apps are split over four Docker networks so that the
  ones without a login of their own (Syncthing, SABnzbd, Sonarr, Prowlarr)
  cannot be reached from containers that handle outside content
  (FlareSolverr, JDownloader, FileZilla, FileBrowser):
  [docs/apps/network.md](../../docs/apps/network.md). A fragment names its
  networks (`networks:` as a list); `sbox-compose` declares them, and
  `sudo sbox update` moves existing containers onto them.
- **IPv6.** The Compose networks (`sbox_default` and the others) get IPv6 when
  `SBOX_DOCKER_IPV6=yes` in `/etc/sbox-pack/sbox.conf`: `sbox-compose` adds
  `enable_ipv6: true` to each. Docker picks a private /64 (ULA),
  translates the containers' IPv6 traffic to the server's address, as it does
  for IPv4, and publishes the P2P/sync ports on IPv6 too. The docker app
  sets `yes` once when the server has a public IPv6 address and an IPv6
  default route (unattended: `SBOX_DOCKER_IPV6=yes|no`); a short outage
  never flips it. Switch it by editing the line, then `sudo sbox update`:
  the networks are re-created and every container restarts once (stopped ones
  stay stopped).
  Docker turns on IPv6 forwarding for that network. A server that learns
  its IPv6 route from router advertisements (`accept_ra=1`, SLAAC) would
  then lose it, so sbox-pack writes `/etc/sysctl.d/90-sbox-ipv6-ra.conf`
  (`accept_ra = 2` for the uplink) there.
- `sbox-compose diff` shows what a re-render would change;
  `scripts/update-docker.sh` (run by `sbox update`) re-renders, asks the
  image servers which images have a new digest (`docker buildx imagetools
  inspect`, nothing downloaded), pulls only those, recreates changed
  containers and prunes dangling images.

## Rules for a fragment (`compose.d/<app>.yml`)

`sbox-compose` checks the shape, `scripts/tests/lint-compose.sh` (in
`check.sh`) the security rules:

- only a `services:` key, one service named like the file, `profiles: ["<app>"]`;
- every published port on `127.0.0.1`. Docker's DNAT runs before the
  firewall's input chain, so `"8989:8989"` would be public whatever nftables
  says. The only exceptions are the P2P ports (qBittorrent 42181, Syncthing
  22000), each with a `# public:` comment and a line in `docs/apps/ports.md`;
- no `network_mode: host`, no `privileged: true`, no Docker socket;
- `restart: unless-stopped`; no systemd units for containers;
- `PUID`/`PGID`/`TZ`/`UMASK` from `.env` (jlesage images: `USER_ID`/`GROUP_ID`);
- `:latest` for every image (maintainer's decision, 2026-11-30). `sudo sbox
  update` pulls the images that changed on their image server, then stops only the apps that got a new image, saves each one's
  `~/docker/<app>` as `~/backup/docker/<app>-before-update.7z` (one per app,
  replaced each time) and starts it on the new image; the others keep running.

## Pinning one app

To hold an app at a version, name it in `~/docker/docker-compose.override.yml`
(sbox-pack never touches that file; `docker compose` merges it in):

```yaml
services:
  sonarr:
    image: lscr.io/linuxserver/sonarr:4.0.20.3014-ls7
```

Remove the entry to follow `latest` again.

## Images

linuxserver.io first; without one, the image Saltbox uses; otherwise the
official image. FileZilla is the maintainer's exception (jlesage).

| App | Image | Host port → path |
|---|---|---|
| sonarr | `lscr.io/linuxserver/sonarr` | 127.0.0.1:8989 → `/sonarr/`; root folder `~/tv` set at install (full path, as Sonarr sees the home at the same path); your own root folders stay |
| prowlarr | `lscr.io/linuxserver/prowlarr` | 127.0.0.1:9696 → `/prowlarr/` |
| sabnzbd | `lscr.io/linuxserver/sabnzbd` | 127.0.0.1:65080 → `/sabnzbd/`; ready for Sonarr and Prowlarr at install, through its API: its folders `~/Downloads/incomplete`, `~/Downloads/complete` and the watched folder `~/Downloads/import` (the image's defaults are under `/config`, which Sonarr cannot see; migration 0018 moves folders still at the defaults), `sabnzbd` on its `host_whitelist` (so they reach it as `sabnzbd:8080`), its default categories saved (a fresh SABnzbd keeps them in memory only, and Sonarr's Test then says "Category does not exist") and the categories `sonarr` and `prowlarr` created; nginx sends it no `X-Forwarded-For` (SABnzbd 5 refuses a public address there) |
| qbittorrent | `lscr.io/linuxserver/qbittorrent:libtorrentv1` (stable releases built with libtorrent 1.2, as Saltbox's image: qBittorrent's 5.3.0 notes say 2.x reads worse for heavy seeding) | 127.0.0.1:10767 → `/qbittorrent/`; 42181 tcp/udp public; a new install (no `~/docker/qbittorrent` yet) gets seeding settings as in Saltbox's image: Torrent Queueing off (the image has it on: 5 active torrents, the rest wait "Queued"), no limit on connections and upload slots, file pool 5000, larger send buffers, files preallocated, UPnP off. Not uTP off or automatic torrent management. A reinstall over an existing config keeps your settings; to get them again: `sudo sbox remove qbittorrent --purge`, then `sudo sbox install qbittorrent` (the torrent list goes with it, the data in `~/torrents/qbittorrent` stays) |
| qui | `ghcr.io/autobrr/qui` | 127.0.0.1:10334 → `/qui/` |
| syncthing | `lscr.io/linuxserver/syncthing` | 127.0.0.1:8384 → `/syncthing/`; 22000 tcp/udp public; initial settings: new folders start in `~/sync` (full path: `~` is `/config` in the container) and no "no password" warning (`insecureAdminAccess`). `~/docker/syncthing/adjusted.txt` marks them as set, so your own changes stay; delete it and run `sudo sbox update syncthing` to get them back (Syncthing must be running). A fresh Syncthing (new device ID, no folders or devices): stop it, delete `~/docker/syncthing`, run `sudo sbox update syncthing` |
| flaresolverr | `ghcr.io/flaresolverr/flaresolverr` | 127.0.0.1:8191 (no web UI) |
| filebrowser | `gtstef/filebrowser:stable` (FileBrowser Quantum; the original FileBrowser is archived) | 127.0.0.1:19754 → `/filebrowser/` (two logins; share links public: [docs/apps/filebrowser.md](../../docs/apps/filebrowser.md)) |
| filezilla | `jlesage/filezilla` | 127.0.0.1:5800 → `/ftp/` |
| jdownloader | `jlesage/jdownloader-2` | 127.0.0.1:5801 → `/jdown/` |
| jellyfin (optional) | `lscr.io/linuxserver/jellyfin` | 127.0.0.1:8096 → `/jellyfin/` |
| rtorrent | `crazymax/rtorrent-rutorrent` (maintainer's choice: everything ruTorrent's plugins need in one image) | 127.0.0.1:8080 → `/rutorrent/`; 61963 tcp public; XMLRPC `http://rtorrent:8000/RPC2` on the Compose network only |

## Restoring an app

Before an app gets a new image, `sudo sbox update` saves its `~/docker/<app>`
as `~/backup/docker/<app>-before-update.7z`. If the app breaks after an
update (Sonarr as the example):

```bash
cd ~/docker && docker compose stop sonarr
mv sonarr sonarr.broken
cd ~ && 7z x backup/docker/sonarr-before-update.7z
```

Then pin the old version in `docker-compose.override.yml` (see "Pinning one
app") and start it: `cd ~/docker && docker compose up -d sonarr`.
