# nginx Layout & Auth Rules

The `nginx` app owns the server's single site, placing every web app under its own path on one hostname (`https://<host>/<app>/`).

| Repo path | Server path | Purpose |
|---|---|---|
| `nginx/sites/sbox.conf` | `/etc/nginx/sites-available/sbox.conf` (linked in `sites-enabled/`) | Port 80 (ACME challenge + HTTPS redirect) and port 443 server |
| `nginx/snippets/*.conf` | `/etc/nginx/snippets/` | TLS params, proxy headers, basic auth, ACME challenge, speedtest headers, optional website proxy |
| `nginx/conf.d/*.conf` | `/etc/nginx/conf.d/` | `http`-level maps, rate-limit zones, Cloudflare real-IP restoration (`sbox-cloudflare.conf`), speedtest upload sink |
| `nginx/apps/<app>.conf` | `/etc/nginx/apps/<app>.conf` | Per-app `location` blocks included by the 443 server |

Debian's `default` site is disabled (its file stays in `sites-available/`). TLS certificates are read from `/etc/nginx/ssl/<host>/{fullchain,key}.pem` (a self-signed placeholder until Let's Encrypt runs; the deploy hook `/etc/letsencrypt/renewal-hooks/deploy/sbox-deploy` copies renewed certs here and reloads nginx).

## Basic auth and exceptions

By default, every app location includes `snippets/auth.conf`, checking the master user's credentials against `/etc/htpasswd.d/htpasswd.<master>` (`0640 root:www-data`). `auth.conf` clears the `Authorization` header before proxying so upstream apps do not receive the master password (the one exception is `rtorrent.conf`, which forwards it because the container's own nginx validates the same htpasswd copy).

Only the locations below skip `snippets/auth.conf`:

| Location | Reason |
|---|---|
| `/.well-known/acme-challenge/` (port 80) | Let's Encrypt HTTP-01 validation |
| `^~ /filebrowser/public/share/`, `^~ /filebrowser/public/static/`, `^~ /filebrowser/public/api/` (`GET`/`HEAD`, plus `POST`-only `view-token`) | Public read-only share links (valid hash required; rate-limited except file downloads/streams). Admin UI and `/filebrowser/api/` remain behind basic auth + FileBrowser's login ([filebrowser.md](filebrowser.md)) |
| `/jellyfin` | Uses Jellyfin's own auth so TV/mobile clients work. `/jellyfin/startup*` stays behind basic auth to protect the first-run wizard |
| `/sonarr/api/`, `/sonarr/feed/v3/calendar/` | Authenticated by Sonarr's API key (returns `401` without it) |
| `/prowlarr/api/` | Authenticated by Prowlarr's API key (returns `401` without it) |
| `= /qui` | Redirects to `/qui/`, which requires basic auth |
| `^~ /panel/login/`, `= /panel/logout`, `= /panel` | Static login form, `401` logout target, and redirect to `/panel/` (actual auth is nginx basic auth on `/panel/`) |
| `^~ /speedtest/`, `= /speedtest/downloading`, `= /speedtest/upload`, `= /speedtest` | Public speed test (`limit_req` on page/assets, `limit_conn` on download/upload, bare path redirects) |
| `/` (unclaimed paths) | Returns `404` by default; proxies to the optional isolated `website` container (`127.0.0.1:8088`, `snippets/website.conf`) when installed ([website.md](../website.md)). Strips `Authorization` before proxying |

> **Important:** never use `return` (or `rewrite ... last`) inside a location guarded by `snippets/auth.conf`. nginx evaluates `return` in the rewrite phase before `auth_basic` runs, which bypasses authentication. `src/scripts/check.sh` lints every file in `nginx/apps/` for this.

Apps without their own login (Sonarr, Prowlarr, SABnzbd, Syncthing) are further isolated from untrusted containers via separate Docker networks ([network.md](network.md)). fail2ban watches both basic-auth failures (`nginx-http-auth`) and app-level `401` responses (`nginx-sbox-applogin`).

## App locations

| Path | App | Upstream | Authentication |
|---|---|---|---|
| `/sonarr` | `sonarr` | `http://127.0.0.1:8989` (base `/sonarr`) | Basic auth (`External` SSO; API uses API key) |
| `/prowlarr` | `prowlarr` | `http://127.0.0.1:9696` (base `/prowlarr`) | Basic auth (`External` SSO; API uses API key) |
| `/sabnzbd` | `sabnzbd` | `http://127.0.0.1:65080` (`url_base /sabnzbd`, `Host` rewritten to `127.0.0.1:65080`) | Basic auth |
| `/qbittorrent/` | `qbittorrent` | `http://127.0.0.1:10767/` (prefix stripped) | Basic auth (container bypasses login for Docker gateway; internal clients use master login) |
| `/qui/` | `qui` | `http://127.0.0.1:10334` (`QUI__BASE_URL=/qui/`) | Basic auth + qui login |
| `/syncthing/` | `syncthing` | `http://127.0.0.1:8384/` (prefix stripped) | Basic auth |
| `/filebrowser` | `filebrowser` | `http://127.0.0.1:19754` (`baseURL /filebrowser`) | Basic auth + FileBrowser Quantum login (public shares under `/filebrowser/public/`) |
| `/ftp/` | `filezilla` | `https://127.0.0.1:5800/` (TLS inside container) | Basic auth |
| `/jdown/` | `jdownloader` | `https://127.0.0.1:5801/` (TLS inside container) | Basic auth |
| `/jellyfin` | `jellyfin` | `http://127.0.0.1:8096` (`BaseUrl /jellyfin`) | Jellyfin login (`/jellyfin/startup*` behind basic auth) |
| `/panel` | `dashboard` | `http://127.0.0.1:8333` (`sbox-dash`, passes `X-Remote-User`) | Basic auth (unauthenticated browsers redirect to `/panel/login/`) |
| `/speedtest/` | `openspeedtest` | Static files in `/srv/openspeedtest` ([speedtest/README.md](../../src/speedtest/README.md)) | None (public, rate/conn-limited) |
| `/rutorrent/` | `rtorrent` | `http://127.0.0.1:8080/` (container nginx; cross-site POSTs blocked in `sbox-rutorrent.conf`) | Basic auth (verified by host and container) |
| `/` | `website` *(optional)* | `http://127.0.0.1:8088` (`snippets/website.conf`, strips `Authorization`) | None (public isolated container; `404` when not installed) |

For custom location files (`my-*.conf`) and extra domains, see [website.md](../website.md).
