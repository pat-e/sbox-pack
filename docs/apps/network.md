# Docker networks

All Docker apps run in one Compose project (`~/docker`), but not on one
network. Docker lets a container reach only the containers that share one of
its networks; containers on different networks cannot reach each other,
neither by name nor by address.

| Network (Docker name) | Apps | Why |
|---|---|---|
| `default` (`sbox_default`) | Sonarr, Prowlarr, SABnzbd, rTorrent, qBittorrent, qui, Jellyfin | the apps that talk to each other: Sonarr to Prowlarr, SABnzbd, qBittorrent and rTorrent; Prowlarr to Sonarr; qui to qBittorrent |
| `flaresolverr` (`sbox_flaresolverr`) | FlareSolverr, Prowlarr | Prowlarr uses FlareSolverr as `http://flaresolverr:8191`; nothing else may |
| `browser` (`sbox_browser`) | JDownloader, FileZilla, FileBrowser | apps that fetch or show outside content; they reach the internet but none of the other apps |
| `syncthing` (`sbox_syncthing`) | Syncthing, alone | its GUI can share any folder of the home with another device |

Every network reaches the internet. nginx reaches every app the same way as
before: through the app's port on 127.0.0.1 (`docs/apps/nginx.md`), which
does not depend on these networks. The public P2P ports (Syncthing's 22000,
qBittorrent's and rTorrent's peer ports, [ports.md](ports.md)) are unchanged.

## Why networks and not a second login

The web login in front of every app (nginx, the master user) is the one
login; Sonarr, Prowlarr, SABnzbd and Syncthing trust it and have no login of
their own (single sign-on, [guide.md](../guide.md)). That login only guards
the way in from outside. Inside Docker, every container on the same network
could talk to those apps directly: before this split, a FlareSolverr browser
on a hostile page, or JDownloader, could have opened Syncthing's GUI and
shared `~/.ssh` with a device of the attacker's. Separate networks close that
path without a second password to type.

What is left, on purpose:

- FlareSolverr and Prowlarr share a network, so FlareSolverr can reach
  Prowlarr (Prowlarr's web UI has no login of its own). That is the smallest
  group that keeps Prowlarr's link to FlareSolverr.
- The apps on `default` still reach each other; they need to.
- JDownloader, FileZilla and FileBrowser share `browser`. Each of them can
  read and write the home already. FileBrowser's admin part needs its own
  login (behind the web login); its share links are public
  ([filebrowser.md](filebrowser.md)).

## Updates and your own changes

`sudo sbox update` re-renders `~/docker/docker-compose.yml` from the
fragments in `docker/compose.d/` and then re-creates every container whose
networks differ from that file (`sbox_docker_networks_apply`): a running
app is started again, a stopped one stays stopped; its settings and data in
`~/docker/<app>` stay as they are. Networks of the project that no container
uses any more, running or stopped, are removed; other projects' networks are
never touched.

Your own changes belong in `~/docker/docker-compose.override.yml` (sbox-pack
never touches it); the update step then takes the networks the merged
configuration names.

With IPv6 on (`SBOX_DOCKER_IPV6=yes`), every network gets IPv6.
