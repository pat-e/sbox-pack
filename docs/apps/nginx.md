# nginx: one hostname, one location per app

The `nginx` app sets up the only website on the server:

| File in the repo | Installed as | Purpose |
|---|---|---|
| `nginx/sites/sbox.conf` | `/etc/nginx/sites-available/sbox.conf`, linked from `sites-enabled/` | port 80 (ACME challenge, redirect to HTTPS) and the 443 server |
| `nginx/snippets/*.conf` | `/etc/nginx/snippets/` | TLS settings, proxy headers, basic auth, ACME challenge |
| `nginx/conf.d/*.conf` | `/etc/nginx/conf.d/` | http-level maps and zones |
| `nginx/apps/<app>.conf` | `/etc/nginx/apps/<app>.conf` | one location per app, installed by that app |
| (none) | `/srv/www/` (master:www-data, 2750, created empty) | your own web page at `https://<host>/`: see [website.md](../website.md) |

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
| `^~ /filebrowser/public/share/`, `^~ /filebrowser/public/static/`, `^~ /filebrowser/public/api/` (read only; its download/stream endpoints not rate-limited) | FileBrowser's share links must work for anyone without a login: the share page, its program files and the share API, which answers only for a valid, unexpired share. The admin part (`/filebrowser`) is behind basic auth plus FileBrowser's own login. The maintainer asked for this split on 2026-12-06; the exact list and why is in [filebrowser.md](filebrowser.md) |
| `/jellyfin` | Jellyfin has its own login (apps and TVs cannot do basic auth). Its first-run wizard API (`~* ^/jellyfin/startup`) is behind basic auth: until the wizard is done, Jellyfin lets anyone create the admin account |
| `/sonarr/api/`, `/sonarr/feed/v3/calendar/` | API key / calendar clients; Sonarr answers 401 without the key |
| `/prowlarr/api/` | API key; Prowlarr answers 401 without it |
| `= /qui` | only a redirect to `/qui/`, which is authenticated |
| `^~ /panel/login/`, `= /panel/logout`, `= /panel` | the dashboard's login form (three static files from `/opt/sbox-pack/dashboard/login/`, nothing about the server in them), its Log out target (always answers 401, serves nothing) and a redirect to `/panel/`; the maintainer asked for the form on 2026-12-04, like Swizzin's panel login. The password check is nginx's basic auth on `/panel/` |
| `/speedtest/`, `= /speedtest/downloading`, `= /speedtest/upload`, `= /speedtest` | public speed test, rate-limited (the last one only redirects) |
| `/` (everything no app claims) | your own web page: static files from `/srv/www`, public on purpose ([website.md](../website.md)); the maintainer asked for it on 2026-12-02. Empty (as installed) it answers 404 everywhere; hidden files (`.git/`, `.env`) are always 404, and a folder without an index page is a 404, not a listing |

`auth.conf` also drops the `Authorization` header before proxying, so no app
behind basic auth sees the master's password.

The web login guards the way in from outside. Apps without a login of their
own (Syncthing, SABnzbd, Sonarr and Prowlarr in single sign-on) are kept
away from the other containers by Docker networks instead of a second
password: [network.md](network.md).

## App locations

| Path | App | Backend | Login |
|---|---|---|---|
| `/sonarr` | sonarr | `http://127.0.0.1:8989` (URL base `/sonarr`) | basic auth (Sonarr's own login is off, `External`: single sign-on; its API keeps the API key) |
| `/prowlarr` | prowlarr | `http://127.0.0.1:9696` (URL base `/prowlarr`) | basic auth (Prowlarr's own login is off, `External`: single sign-on; its API keeps the API key) |
| `/sabnzbd` | sabnzbd | `http://127.0.0.1:65080` (`url_base /sabnzbd`; Host sent as 127.0.0.1:65080 for its host check) | basic auth |
| `/qbittorrent/` | qbittorrent | `http://127.0.0.1:10767/` (prefix stripped, cookie path `/qbittorrent/; Secure`) | basic auth (qBittorrent skips its own login for nginx's requests, which come from the Docker network's gateway; other containers log in with the master user) |
| `/qui/` | qui | `http://127.0.0.1:10334` (`QUI__BASE_URL=/qui/`) | basic auth + qui |
| `/syncthing/` | syncthing | `http://127.0.0.1:8384/` (prefix stripped; Syncthing alone on its Docker network) | basic auth |
| `/filebrowser` | filebrowser | `http://127.0.0.1:19754` (`baseURL /filebrowser`); share links under `/filebrowser/public/` public, read only, rate-limited (`conf.d/sbox-filebrowser.conf`; [filebrowser.md](filebrowser.md)) | basic auth + FileBrowser Quantum |
| `/ftp/` | filezilla | `https://127.0.0.1:5800/` (jlesage, HTTPS inside) | basic auth only |
| `/jdown/` | jdownloader | `https://127.0.0.1:5801/` (jlesage, HTTPS inside) | basic auth only |
| `/jellyfin` | jellyfin (optional) | `http://127.0.0.1:8096` (`BaseUrl /jellyfin` in network.xml); `/jellyfin/startup…` with basic auth | Jellyfin |
| `/panel` | dashboard | `http://127.0.0.1:8333` (sbox-dash as user `sboxdash`; answers under /panel itself; gets `X-Remote-User`). A request with no login at all goes to the login form `/panel/login/` instead of the browser's login popup (`conf.d/sbox-panel.conf`) | basic auth (via the login form) |
| `/speedtest/` | openspeedtest | files in `/srv/openspeedtest`; `downloading` and `upload` have their own locations ([speedtest/README.md](../../src/speedtest/README.md)) | none (public, rate-limited) |
| `/rutorrent/` | rtorrent | `http://127.0.0.1:8080/` (the container's own nginx; prefix stripped; the `Authorization` header is passed on, because the container checks the same login again). Cross-site POSTs are refused here (`conf.d/sbox-rutorrent.conf`), since the image switches ruTorrent's CSRF check off | basic auth, twice |

**`return` bypasses basic auth.** nginx handles `return` (and `rewrite ... last`)
in its rewrite phase, before the access phase where `auth_basic` checks the
login. A location that includes `auth.conf` must proxy or serve files, never
`return`.

fail2ban's jails watch the basic-auth failures and the apps' own login
failures (see the fail2ban app).

## Your own pages

`/srv/www` and your own location files in `/etc/nginx/apps/` (named
`my-<name>.conf`, so no app's remove ever deletes them) are explained in
[website.md](../website.md), including a second domain with its own
certificate.
