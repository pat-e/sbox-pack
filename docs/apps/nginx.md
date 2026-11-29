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
| `/filebrowser` | FileBrowser has its own login |
| `/jellyfin` | Jellyfin has its own login (apps and TVs cannot do basic auth) |
| `/sonarr/api`, `/sonarr/feed/calendar` | API key / calendar clients |
| `/prowlarr/api` | API key |
| `/speedtest/` | public speed test, rate-limited |

**`return` bypasses basic auth.** nginx handles `return` (and `rewrite ... last`)
in its rewrite phase, before the access phase where `auth_basic` checks the
login. A location that includes `auth.conf` must proxy or serve files, never
`return`.

fail2ban's jails watch the basic-auth failures and the apps' own login
failures (see the fail2ban app).
