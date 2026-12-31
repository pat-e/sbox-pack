# Docker Apps

The `docker` app installs Docker Engine (`docker-ce`) and manages all containerized apps as profiles inside a single Compose project under `~/docker`.

## Engine setup

- Installs `docker-ce`, `docker-ce-cli`, `containerd.io`, `docker-buildx-plugin`, and `docker-compose-plugin` from `download.docker.com` (`docker.sources`, GPG key verified against fingerprint `9DC8 5822 9FC7 DD38 854A E2D8 8D81 803C 0EBF CD88`).
- Never installs Debian's `docker.io` or Compose v1 (`docker-compose`), which conflict with `docker-ce`. (`python3-docker` is fine — `glances` uses it to display container stats.)
- `/etc/docker/daemon.json` enables `json-file` log rotation (`10m` × 3 per container) and `"ip-forward-no-drop": true` so Docker does not block WireGuard forwarding.
- Docker manages its own `iptables-nft` rules; sbox-pack's nftables rules (`table inet sbox`) never flush them.

### Master user in group `docker`

The master user is added to group `docker` so `docker` and `docker compose` work without `sudo` (effective on next login), matching Docker's [Linux post-install guide](https://docs.docker.com/engine/install/linux-postinstall/#add-your-user-to-the-docker-group).

> **Security note:** group `docker` is **root-equivalent** — any member can mount `/` into a container without entering a `sudo` password. Treat the master account with the same care as `root`. `sbox remove docker` removes the user from the group.

## Compose project (`~/docker`)

| Path | Managed by | Purpose |
|---|---|---|
| `docker-compose.yml` | `sbox-compose install` | Rendered from `compose.d/*.yml` — do not edit directly |
| `docker-compose.override.yml` | You *(optional)* | Merged automatically by Compose; untouched by sbox-pack |
| `.env` | `docker` app (from `.env.example`) | `PUID`, `PGID`, `UMASK`, `TZ`, `SBOX_HOME`, `SBOX_HOSTNAME`, `COMPOSE_PROFILES` (no secrets) |
| `<app>/` | Per-app install script | Persistent app configuration (`/config` inside containers) |
| `<app>/<file>` (from `seed/<app>/`) | Per-app install script (first run only) | Initial settings needed before first start (e.g. SABnzbd `url_base`, rTorrent `.rtorrent.rc`). Owned by the app afterwards |

- **Profiles:** each service defines `profiles: ["<app>"]`. `sbox install <app>` adds `<app>` to `COMPOSE_PROFILES` and brings it up; `sbox remove <app>` stops/removes the container and drops the profile while preserving `~/docker/<app>/` unless `--purge` is passed. Download and media directories are never deleted.
- **Networks:** containers are split across seven networks (`default`, `flaresolverr`, `browser`, `syncthing`, `jellyfin`, `website`, `webircchat`) with named Linux bridges (`br-<network>`, e.g. `br-default`, `br-syncthing`) to keep SSO-only apps unreachable from untrusted containers ([docs/apps/network.md](../../docs/apps/network.md)).
- **IPv6:** if the host has a public IPv6 address and default route at install time, `SBOX_DOCKER_IPV6=yes` is written to `/etc/sbox-pack/sbox.conf` and `sbox-compose` adds `enable_ipv6: true` to every network (Docker assigns a private ULA `/64`, NATs outbound IPv6, and exposes P2P ports on IPv6 too). When the uplink uses SLAAC (`accept_ra=1`), sbox-pack writes `/etc/sysctl.d/90-sbox-ipv6-ra.conf` (`accept_ra = 2`) so enabling forwarding does not drop the default route. Toggle `SBOX_DOCKER_IPV6` in `sbox.conf` and run `sudo sbox update` to switch later.
- **Updates:** `scripts/update-docker.sh` (invoked by `sbox update`) checks remote image digests with `docker buildx imagetools inspect` without downloading unchanged layers, pulls only updated images, backs up each changed app's `~/docker/<app>` to `~/backup/docker/<app>-before-update.7z`, recreates only those containers, and prunes dangling images.

## Fragment rules (`compose.d/<app>.yml`)

Checked by `sbox-compose` and `scripts/tests/lint-compose.sh` (via `check.sh`):

- Single `services:` top-level key, one service matching the filename, with `profiles: ["<app>"]` and `restart: unless-stopped`.
- All published ports bind to `127.0.0.1` (because Docker DNAT bypasses host nftables input rules). Only explicit P2P/sync/DCC exceptions (`rtorrent` 61963, `qbittorrent` 42181, `syncthing` 22000, `webircchat` 50000–50020) may omit `127.0.0.1`, marked with `# public:` and listed in [docs/apps/ports.md](../../docs/apps/ports.md).
- No `network_mode: host`, no `privileged: true`, no Docker socket mount, no systemd wrapper units.
- Uses `PUID`/`PGID`/`TZ`/`UMASK` from `.env` (`USER_ID`/`GROUP_ID` on `jlesage` images).
- Tracks rolling image tags (`:latest`, plus `:libtorrentv1` for qBittorrent).

## Pinning an image version

To hold a specific container at a fixed tag, override it in `~/docker/docker-compose.override.yml`:

```yaml
services:
  sonarr:
    image: lscr.io/linuxserver/sonarr:4.0.20.3014-ls7
```

Delete the block to follow the default tag again.

## Images & ports

Image preference: **linuxserver.io** where available, otherwise the Saltbox or official image (exceptions: `jlesage/filezilla` for its lightweight web UI, and `crazymax/rtorrent-rutorrent` for bundled ruTorrent plugin support).

| App | Image | Bind / Path |
|---|---|---|
| `sonarr` | `lscr.io/linuxserver/sonarr` | `127.0.0.1:8989` → `/sonarr/` |
| `prowlarr` | `lscr.io/linuxserver/prowlarr` | `127.0.0.1:9696` → `/prowlarr/` |
| `sabnzbd` | `lscr.io/linuxserver/sabnzbd` | `127.0.0.1:65080` → `/sabnzbd/` |
| `nzbget` *(optional)* | `lscr.io/linuxserver/nzbget` | `127.0.0.1:6789` → `/nzbget/` |
| `qbittorrent` | `lscr.io/linuxserver/qbittorrent:libtorrentv1` | `127.0.0.1:10767` → `/qbittorrent/` · `42181/tcp+udp` public |
| `qui` | `ghcr.io/autobrr/qui` | `127.0.0.1:10334` → `/qui/` |
| `rtorrent` | `crazymax/rtorrent-rutorrent` | `127.0.0.1:8080` → `/rutorrent/` · `61963/tcp` public · XMLRPC `rtorrent:8000/RPC2` (internal) |
| `syncthing` | `lscr.io/linuxserver/syncthing` | `127.0.0.1:8384` → `/syncthing/` · `22000/tcp+udp` public |
| `flaresolverr` | `ghcr.io/flaresolverr/flaresolverr` | `127.0.0.1:8191` (internal API, no web UI) |
| `sftpgo` | `drakkan/sftpgo:latest` | `127.0.0.1:8089` → `/sftpgo/` ([sftpgo.md](../../docs/apps/sftpgo.md)) |
| `filezilla` | `jlesage/filezilla` | `127.0.0.1:5800` → `/ftp/` |
| `jdownloader` | `jlesage/jdownloader-2` | `127.0.0.1:5801` → `/jdown/` |
| `webircchat` | `ghcr.io/pat-e/webircchat` | `127.0.0.1:9000` → `/irc/` · `50000–50020/tcp` public (Passive DCC) |
| `jellyfin` *(optional)* | `lscr.io/linuxserver/jellyfin` | `127.0.0.1:8096` → `/jellyfin/` |
| `website` *(optional)* | `lscr.io/linuxserver/nginx` | `127.0.0.1:8088` → `/` ([docs/website.md](../../docs/website.md)) |

### Per-app first-run defaults

- **Sonarr:** sets `~/tv` as a root folder on install (keeps any existing root folders).
- **SABnzbd:** configured via its API at install to use `~/usenet/sabnzbd/{incomplete,complete,import}` (matching host paths so Sonarr can access them), adds `sabnzbd` to `host_whitelist`, persists default categories, and creates `sonarr` and `prowlarr` categories. nginx strips `X-Forwarded-For` because SABnzbd 5 rejects public client IPs in that header (5.2.0+ also drops `Forwarded`).
- **NZBGet:** optional lightweight C++ Usenet client (`nzbgetcom/nzbget`) that can run alongside or instead of SABnzbd. Configured at install with empty `ControlUsername`/`ControlPassword` (Authelia guards `/nzbget/`; Sonarr and Prowlarr connect with empty credentials on `sbox_default`), `~/usenet/nzbget/{incomplete,complete,import}` (with built-in archive scanning for `.zip`/`.rar`/`.7z` containing `.nzb` files), and `sonarr`/`prowlarr` categories. `MainDir` stays `/config` so queue state, scripts, and logs live in `~/docker/nzbget`. On a brand-new config only, sets `WriteBuffer=1024`, `DirectUnpack=yes`, `ContinuePartial=no`, `AppendCategoryDir=no`, and `ArticleCache`/`ParBuffer` sized to server RAM (`500` MB at ≥ 10 GB, `250` MB at 4–10 GB, `100` MB below 4 GB), and downloads/enables the `Completion` (pre-download availability check) and `ExtendedUnpacker` (nested archives) extensions via NZBGet's Extension Manager; disable or remove them anytime under **Settings → Extension Manager**, and reinstalls keep your choices.
- **qBittorrent:** uses the `libtorrentv1` tag (libtorrent 1.2 performs better for heavy seeding). On a fresh install, disables torrent queueing, enables file preallocation and read/write coalescing, keeps `EnableOSCache` with a small RAM-tiered disk cache (`128`–`512 MiB`, 60 s TTL — avoiding Linux 6.12 MGLRU swapping of large anonymous caches while `/etc/sysctl.d/63-sbox-vm.conf` bounds OS writeback), sets file pool to `5000`, disables UPnP, and scales disk queue, async I/O threads, request queue, send buffers, and connection/upload slot limits to the server's RAM, storage (`HDD`, multi-disk `HDD-RAID`, or `SSD`), and link speed (1 Gbit/s vs. ≥ 2.5 Gbit/s). Reinstalls keep existing configs (`~/recommendations.txt` notes high-impact adjustments for older configs); purge and reinstall to reset defaults (torrent data in `~/torrents/qbittorrent` stays).
- **rTorrent:** seeds `~/docker/rtorrent/data/rtorrent/.rtorrent.rc` once on first install with fast `fallocate()` preallocation (`system.file.allocate.set = 1`), hash-on-completion off, `pieces.memory.max.set` sized to `RAM / 8` (clamped to `256 MiB`–`1 GiB`), rTorrent 0.16 encryption syntax, and downloads/watch paths in `~/torrents/rtorrent` and `~/rwatch`. Existing configs are never edited in place; `sudo sbox update` notes any recommended adjustments in `~/recommendations.txt`.
- **qui:** signs in through Authelia OpenID Connect (**OpenID Connect** button; client secret in `~/docker/qui/oidc.env` `0600`, CA bundle in `~/docker/qui/ca-bundle.pem`, refreshed by `sbox logins qui`, `sbox update`, `sbox hostname set`, `sbox restore`, and the Let's Encrypt installer). Built-in password login is hidden and any migrated local account password is randomized so only Authelia opens the UI, while qui API keys stay active. Connects to qBittorrent via API key (`~/step_by_step_guide.txt`).
- **Syncthing:** sets default folder path to `~/sync` and enables `insecureAdminAccess` (nginx handles auth), tracked by `~/docker/syncthing/adjusted.txt`. Delete `adjusted.txt` and run `sudo sbox update syncthing` to re-apply defaults without wiping your device ID.
- **webircchat:** leaves `AUTH_PASSWORD` unset (Authelia guards `/irc/`, signaled via `EXTERNAL_AUTH=Authelia`) and enables Passive DCC on `50000–50020/tcp`. The XDCC pack index lives in RAM (snapshotted atomically to `~/docker/webircchat/packs.bin.gz` on clean shutdown and daily at `04:10` local `TZ`), keeping `webircchat.db` small. Optional tuning (`WEBIRCCHAT_MAX_PACKS`, default `2000000` — ~1 GB RAM when full, grows only with packs actually indexed — min `1000`, `0` for unlimited; `WEBIRCCHAT_DB_CACHE_MB`, default `16`, range `16`–`256`) can be overridden in `~/docker/docker-compose.override.yml`. On first start after upgrading to v1.3.0, webircchat migrates existing packs to `packs.bin.gz`, drops legacy announce/event rows, and vacuums `webircchat.db` once (a few seconds), shrinking future `sbox update` config backups.

## Restoring an app after a bad update

Before replacing a container's image, `sudo sbox update` archives `~/docker/<app>` to `~/backup/docker/<app>-before-update.7z`. To roll back (e.g. `sonarr`):

```bash
cd ~/docker && docker compose stop sonarr
mv sonarr sonarr.broken
cd ~ && 7z x backup/docker/sonarr-before-update.7z
```

Pin the working tag in `~/docker/docker-compose.override.yml`, then start it again:

```bash
cd ~/docker && docker compose up -d sonarr
```
