# nginx: one hostname, one location per app

The `nginx` app sets up the only website on the server:

| File in the repo | Installed as | Purpose |
|---|---|---|
| `nginx/sites/sbox.conf` | `/etc/nginx/sites-available/sbox.conf`, linked from `sites-enabled/` | port 80 (ACME challenge, redirect to HTTPS) and the 443 server |
| `nginx/snippets/*.conf` | `/etc/nginx/snippets/` | TLS settings, proxy headers, basic auth, ACME challenge |
| `nginx/conf.d/*.conf` | `/etc/nginx/conf.d/` | http-level maps and zones |
| `nginx/apps/<app>.conf` | `/etc/nginx/apps/<app>.conf` | one location per app, installed by that app |

Debian's `default` site is disabled; its file stays in `sites-available/`.

Certificates live in `/etc/nginx/ssl/<host>/{fullchain,key}.pem`. Until
Let's Encrypt has issued one, a self-signed placeholder sits there. The
certbot deploy hook (`/etc/letsencrypt/renewal-hooks/deploy/sbox-deploy`)
copies each new certificate in and reloads nginx.

## Basic auth and its exceptions

Every app location includes `snippets/auth.conf`: the master user's login,
from the single file `/etc/htpasswd.d/htpasswd.<master>` (0640 root:www-data).

These locations are **not** behind basic auth. Adding one needs the
maintainer's explicit OK.

| Location | Why |
|---|---|
| `/.well-known/acme-challenge/` (port 80) | Let's Encrypt must fetch the token without a login |
| `/filebrowser/share/`, `/filebrowser/api/public/`, `/filebrowser/static/` | FileBrowser's public share links (only what was shared; a share can have a password of its own). The rest of FileBrowser is behind basic auth with single sign-on (proxy login, `X-Remote-User`) since 2026-11-30 |
| `/jellyfin` | Jellyfin has its own login (apps and TVs cannot do basic auth). Its first-run wizard API (`~* ^/jellyfin/startup`) is behind basic auth: until the wizard is done, Jellyfin lets anyone create the admin account |
| `/sonarr/api/`, `/sonarr/feed/v3/calendar/` | API key / calendar clients; Sonarr answers 401 without the key |
| `/prowlarr/api/` | API key; Prowlarr answers 401 without it |
| `= /qui` | only a redirect to `/qui/`, which is authenticated |
| `/speedtest/`, `= /speedtest/downloading`, `= /speedtest/upload`, `= /speedtest` | public speed test, rate-limited (the last one only redirects) |

`auth.conf` also drops the `Authorization` header before proxying, so no app
behind basic auth sees the master's password.

## App locations

| Path | App | Backend | Login |
|---|---|---|---|
| `/sonarr` | sonarr | `http://127.0.0.1:8989` (URL base `/sonarr`) | basic auth + Sonarr (Forms) |
| `/prowlarr` | prowlarr | `http://127.0.0.1:9696` (URL base `/prowlarr`) | basic auth + Prowlarr (Forms) |
| `/sabnzbd` | sabnzbd | `http://127.0.0.1:65080` (`url_base /sabnzbd`; Host sent as 127.0.0.1:65080 for its host check) | basic auth |
| `/qbittorrent/` | qbittorrent | `http://127.0.0.1:10767/` (prefix stripped, cookie path `/qbittorrent/; Secure`) | basic auth + qBittorrent |
| `/qui/` | qui | `http://127.0.0.1:10334` (`QUI__BASE_URL=/qui/`) | basic auth + qui |
| `/syncthing/` | syncthing | `http://127.0.0.1:8384/` (prefix stripped) | basic auth |
| `/filebrowser` | filebrowser | `http://127.0.0.1:19754` (`baseURL /filebrowser`) | FileBrowser |
| `/ftp/` | filezilla | `https://127.0.0.1:5800/` (jlesage, HTTPS inside) | basic auth only |
| `/jdown/` | jdownloader | `https://127.0.0.1:5801/` (jlesage, HTTPS inside) | basic auth only |
| `/jellyfin` | jellyfin (optional) | `http://127.0.0.1:8096` (`BaseUrl /jellyfin` in network.xml); `/jellyfin/startup…` with basic auth | Jellyfin |
| `/panel` | dashboard | `http://127.0.0.1:8333` (sbox-dash as user `sboxdash`; answers under /panel itself; gets `X-Remote-User`) | basic auth |
| `/speedtest/` | openspeedtest | files in `/srv/openspeedtest`; `downloading` and `upload` have their own locations ([speedtest/README.md](../../speedtest/README.md)) | none (public, rate-limited) |
| `/rutorrent/` | rtorrent | `http://127.0.0.1:8080/` (the container's own nginx; prefix stripped; the `Authorization` header is passed on, because the container checks the same login again). Cross-site POSTs are refused here (`conf.d/sbox-rutorrent.conf`), since the image switches ruTorrent's CSRF check off | basic auth, twice |

**`return` bypasses basic auth.** nginx handles `return` (and `rewrite ... last`)
in its rewrite phase, before the access phase where `auth_basic` checks the
login. A location that includes `auth.conf` must proxy or serve files, never
`return`.

fail2ban's jails watch the basic-auth failures and the apps' own login
failures (see the fail2ban app).
