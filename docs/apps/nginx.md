# nginx Layout & Auth Rules

The `nginx` app owns the server's single site and bare-metal **Authelia** authentication service, placing every web app under its own path on one hostname (`https://<host>/<app>/`).

| Repo path | Server path | Purpose |
|---|---|---|
| `nginx/sites/sbox.conf` | `/etc/nginx/sites-available/sbox.conf` (linked in `sites-enabled/`) | Port 80 (ACME challenge + HTTPS redirect) and port 443 server |
| `nginx/snippets/*.conf` | `/etc/nginx/snippets/` | TLS params, proxy headers, Authelia `auth_request` (`auth.conf`), Authelia portal & authz target (`authelia-location.conf`), ACME challenge, speedtest headers, optional website proxy |
| `nginx/conf.d/*.conf` | `/etc/nginx/conf.d/` | `http`-level maps, rate-limit zones, Cloudflare real-IP restoration (`sbox-cloudflare.conf`), speedtest upload sink |
| `nginx/apps/<app>.conf` | `/etc/nginx/apps/<app>.conf` | Per-app `location` blocks included by the 443 server (`nginx/templates/` holds version-specific variants installed in their place, e.g. `sabnzbd-5.2.conf`) |
| `authelia/configuration.yml` | `/etc/authelia/configuration.yml` (`0440 authelia:authelia`) | Bare-metal Authelia config (`127.0.0.1:9091`, subpath `/authelia`, 16 KB read/write header buffers, `one_factor` or `two_factor` policy, 30d Remember Me) |

Debian's `default` site is disabled (its file stays in `sites-available/`). TLS certificates are read from `/etc/nginx/ssl/<host>/{fullchain,key}.pem` (a self-signed placeholder until Let's Encrypt runs; the deploy hook `/etc/letsencrypt/renewal-hooks/deploy/sbox-deploy` copies renewed certs here by lineage name and reloads nginx). To serve the same site and Authelia login on a second hostname (for example, a Cloudflare-proxied CDN name alongside a DNS-only primary hostname), use `sudo sbox hostname alias <host>` (or `--nossl` to leave the certificate untouched) — see [Secondary web hostname](../guide.md#secondary-web-hostname-cdn--cloudflare-proxy).

## Authelia authentication and exceptions

By default, every app location includes `snippets/auth.conf`, which validates the visitor's session against bare-metal `authelia.service` (`127.0.0.1:9091/authelia/api/authz/auth-request`). Unauthenticated browsers are redirected (`302`) to `https://<host>/authelia/?rd=...`. `auth.conf` clears the `Authorization` header before proxying so upstream apps do not receive stray credentials.

- **Users:** `/etc/authelia/users_database.yml` (`0640 authelia:authelia`, Argon2id hash of the master password; updated automatically by `sudo sbox passwd <master>`).
- **TOTP (2FA):** stored encrypted in `/var/lib/authelia/db.sqlite3`. Managed via `sudo sbox authelia status`, `sudo sbox authelia totp` (Terminal QR + Base32 key, or Browser enrollment), and `sudo sbox authelia totp-off` (deletes the TOTP secret and switches back to `one_factor`).
- **Brute-force protection:** Authelia enforces built-in `regulation` per client IP, and host `fail2ban` watches `authelia.service` in the systemd journal (`[authelia]` jail with `nftables` bans). Both `/internal/authelia/authz` and `/authelia/` forward `$remote_addr` (never client-supplied `X-Forwarded-For`).

Only the locations below skip `snippets/auth.conf`:

| Location | Reason |
|---|---|
| `/.well-known/acme-challenge/` (port 80) | Let's Encrypt HTTP-01 validation |
| `= /authelia`, `^~ /authelia/` | Authelia login portal, TOTP verification, and `/authelia/logout` endpoint |
| `= /rtorrent-add/php/addtorrent.php` | Add-only second door for browser add-ons (e.g. Torrent to Web), guarded by its own random HTTP Basic Auth token in `/etc/htpasswd.d/rtorrent-add` (`~/rtorrent-door.txt`, never the master password), CSRF check, `limit_req` (`5r/s`, burst `60`, HTTP `429`), `GET`/`POST` only, `10 MB` body cap, and fail2ban `nginx-http-auth`. Managed via `sudo sbox rtorrent add-door on\|off\|rotate\|status` |
| `^~ /sftpgo/static/`, `^~ /sftpgo/web/client/pubshares/` (`GET`/`HEAD`/`POST`; `PUT`/`PATCH`/`DELETE` denied) | Public share links (SFTPGo enforces share ID, Read / Write / Read-Write scope, expiry, password, and IP mask before reading uploads; `/dirs` and `/login` rate-limited and capped at 64 KB, downloads and uploads streamed unbuffered). WebClient (`/sftpgo/`) stays behind Authelia + Authelia OIDC SSO ([sftpgo.md](sftpgo.md)) |
| `/jellyfin` | Uses Jellyfin's own auth so TV/mobile clients work. `/jellyfin/startup*` stays behind Authelia to protect the first-run wizard |
| `/sonarr/api/`, `/sonarr/feed/v3/calendar/` | Authenticated by Sonarr's API key (returns `401` without it) |
| `/prowlarr/api/` | Authenticated by Prowlarr's API key (returns `401` without it) |
| `= /nzbget`, `= /qui`, `= /panel` | Bare-path redirects to `/nzbget/`, `/qui/`, and `/panel/`, which require Authelia |
| `^~ /speedtest/`, `= /speedtest/downloading`, `= /speedtest/upload`, `= /speedtest` | Public speed test (`limit_req` on page/assets, `limit_conn` on download/upload, bare path redirects) |
| `/` (unclaimed paths) | Returns `404` by default; proxies to the optional isolated `website` container (`127.0.0.1:8088`, `snippets/website.conf`) when installed ([website.md](../website.md)). Strips `Authorization` before proxying |

> **Important:** never use `return` (or `rewrite ... last`) inside a location guarded by `snippets/auth.conf`. nginx evaluates `return` in the rewrite phase before `auth_request` runs, which bypasses authentication. `src/scripts/check.sh` lints every file in `nginx/apps/` and `nginx/templates/` for this.

Apps without their own login (Sonarr, Prowlarr, SABnzbd, NZBGet, Syncthing) are further isolated from untrusted containers via separate Docker networks ([network.md](network.md)). fail2ban watches both Authelia login failures (`authelia`) and app-level `401` responses (`nginx-sbox-applogin`).

## App locations

| Path | App | Upstream | Authentication |
|---|---|---|---|
| `/authelia/` | `nginx` | `http://127.0.0.1:9091` (bare-metal `authelia.service`) | Login portal (1FA or 2FA TOTP) |
| `/sonarr` | `sonarr` | `http://127.0.0.1:8989` (base `/sonarr`) | Authelia (`External` SSO; API uses API key) |
| `/prowlarr` | `prowlarr` | `http://127.0.0.1:9696` (base `/prowlarr`) | Authelia (`External` SSO; API uses API key) |
| `/sabnzbd` | `sabnzbd` | `http://127.0.0.1:65080` (`url_base /sabnzbd`, `Host` rewritten to `127.0.0.1:65080`; SABnzbd 5.2.0+ uses `nginx/templates/sabnzbd-5.2.conf` to also rewrite `https://127.0.0.1:65080/` and drop `Forwarded`) | Authelia |
| `/nzbget/` | `nzbget` *(optional)* | `http://127.0.0.1:6789/` (prefix stripped, `100 MB` `.nzb` upload cap) | Authelia (`= /nzbget` redirects to `/nzbget/`) |
| `/qbittorrent/` | `qbittorrent` | `http://127.0.0.1:10767/` (prefix stripped, `256 MB` `.torrent` upload cap) | Authelia (container bypasses login for Docker gateway; internal clients use master login) |
| `/qui/` | `qui` | `http://127.0.0.1:10334` (`QUI__BASE_URL=/qui/`, `256 MB` `.torrent` upload cap matching qui's multipart limit) | Authelia + Authelia OIDC SSO |
| `/syncthing/` | `syncthing` | `http://127.0.0.1:8384/` (prefix stripped) | Authelia |
| `/sftpgo` | `sftpgo` | `http://127.0.0.1:8089` (`web_root /sftpgo`) | Authelia + Authelia OIDC SSO (public shares under `/sftpgo/web/client/pubshares/`) |
| `/ftp/` | `filezilla` | `https://127.0.0.1:5800/` (TLS inside container) | Authelia |
| `/jdown/` | `jdownloader` | `https://127.0.0.1:5801/` (TLS inside container) | Authelia |
| `/jellyfin` | `jellyfin` | `http://127.0.0.1:8096` (`BaseUrl /jellyfin`) | Jellyfin login (`/jellyfin/startup*` behind Authelia) |
| `/panel` | `dashboard` | `http://127.0.0.1:8333` (`sbox-dash`, passes `X-Remote-User` from Authelia) | Authelia |
| `/speedtest/` | `openspeedtest` | Static files in `/srv/openspeedtest` ([speedtest/README.md](../../src/speedtest/README.md)) | None (public, rate/conn-limited) |
| `/rutorrent/` | `rtorrent` | `http://127.0.0.1:8080/` (container nginx; cross-site POSTs blocked in `sbox-rutorrent.conf`) | Authelia (internal XMLRPC `rtorrent:8000/RPC2` keeps `rpc.htpasswd`) |
| `/rtorrent-add/php/addtorrent.php` | `rtorrent` | `http://127.0.0.1:8080/php/addtorrent.php` (add-only, `GET`/`POST`, CSRF + `limit_req`) | Dedicated HTTP Basic Auth app token (`~/rtorrent-door.txt`, managed via `sudo sbox rtorrent add-door`) |
| `/` | `website` *(optional)* | `http://127.0.0.1:8088` (`snippets/website.conf`, strips `Authorization`) | None (public isolated container; `404` when not installed) |
| `/irc/` | `webircchat` | `http://127.0.0.1:9000` (`BASE_PATH=/irc`, WebSockets + unbuffered downloads) | Authelia (`/irc` also behind Authelia, redirects to `/irc/`) |

For custom location files (`my-*.conf`) and extra domains, see [website.md](../website.md).
