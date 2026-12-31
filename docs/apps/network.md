# Docker Networks

All Docker apps run in one Compose project (`~/docker`), segmented across seven networks. Docker only routes container-to-container traffic between services that share a network.

| Compose network (Docker name) | Host bridge | Services | Purpose |
|---|---|---|---|
| `default` (`sbox_default`) | `br-default` | Sonarr, Prowlarr, SABnzbd, NZBGet, rTorrent, qBittorrent, qui | Media automation and download stack (`sonarr` ↔ `prowlarr`/download clients, `qui` → `qbittorrent`) |
| `flaresolverr` (`sbox_flaresolverr`) | `br-flaresolverr` | FlareSolverr, Prowlarr | Lets Prowlarr reach `http://flaresolverr:8191` without exposing other apps to FlareSolverr |
| `browser` (`sbox_browser`) | `br-browser` | JDownloader, FileZilla, SFTPGo | Containers that handle external web/file content; internet access only, isolated from the rest of the stack |
| `syncthing` (`sbox_syncthing`) | `br-syncthing` | Syncthing | Isolated alone because its GUI can share any directory in the master user's home |
| `jellyfin` (`sbox_jellyfin`) | `br-jellyfin` | Jellyfin | Isolated alone because it has no nginx basic auth and does not talk to the automation stack |
| `website` (`sbox_website`) | `br-website` | Website | Isolated alone because it serves public PHP/HTML pages and must not reach internal services |
| `webircchat` (`sbox_webircchat`) | `br-webircchat` | webircchat | Isolated alone because it connects to external IRC servers and XDCC bots, has no internal login, and does not talk to other apps |

Each network sets `driver_opts: com.docker.network.bridge.name: br-<network>` instead of Docker's random `br-<12 hex>` interface name (`sbox-compose` enforces a 12-character network name limit so `br-<network>` fits within Linux's 15-character interface limit). Every network has outbound internet access. Host nginx still reaches each container via its `127.0.0.1` published port ([nginx.md](nginx.md)), and public P2P/DCC ports (`61963`, `42181`, `22000`, `50000–50020`) are unaffected ([ports.md](ports.md)).

## Why segment networks

Authelia (`snippets/auth.conf`) protects external traffic, while Sonarr, Prowlarr, SABnzbd, NZBGet, and Syncthing rely on single sign-on with no second internal login ([guide.md](../guide.md)). Without network segmentation, a compromised headless browser in FlareSolverr or a bug in JDownloader could hit Syncthing's unauthenticated GUI over the Docker bridge and expose `~/.ssh` or other home files.

Accepted trade-offs:
- **FlareSolverr ↔ Prowlarr:** share `flaresolverr` because Prowlarr must call FlareSolverr; this is the smallest group that keeps that integration working.
- **`default` group:** Sonarr, Prowlarr, SABnzbd, NZBGet, rTorrent, qBittorrent, and qui need to talk to one another.
- **`browser` group:** JDownloader, FileZilla, and SFTPGo already have read/write access to the home directory; SFTPGo's WebClient signs in via Authelia OIDC behind `snippets/auth.conf` ([sftpgo.md](sftpgo.md)).

## Updates and overrides

`sudo sbox update` re-renders `~/docker/docker-compose.yml` from `docker/compose.d/*.yml`, reconciles network-level settings such as IPv6 and bridge names (`sbox_docker_network_sync`), and recreates any container whose attached networks changed (`sbox_docker_networks_apply`). Running containers restart; stopped ones stay stopped; config dirs under `~/docker/<app>/` are untouched. Unused project networks are pruned without touching unrelated Docker projects.

Custom network or service overrides belong in `~/docker/docker-compose.override.yml`, which sbox-pack never modifies. When `SBOX_DOCKER_IPV6=yes` is set, all seven networks get `enable_ipv6: true`.
