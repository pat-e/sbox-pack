# SFTPGo

The `sftpgo` app provides a clean web file browser over the master user's home directory at `https://<host>/sftpgo/`, with ad-hoc public folder/file share links whose files are direct HTTP URLs (ready to paste straight into `mpv` or VLC).

## Image choice & protocol hardening

sbox-pack runs **`drakkan/sftpgo:latest`** (the official image of [SFTPGo](https://github.com/drakkan/sftpgo)), configured exclusively for WebClient + public shares:
- **Disabled protocols:** SFTP (`port: 0`), FTP (`port: 0`), WebDAV (`port: 0`), WebAdmin (`ENABLE_WEB_ADMIN=false`), and Admin REST API (`ENABLE_REST_API=false`) are all turned off.
- **Isolation:** runs as the master UID/GID on the isolated `browser` Docker network (internet access only; no access to Sonarr, Prowlarr, qBittorrent, or Syncthing).

## Authentication model

The WebClient (`/sftpgo/`) uses **Authelia** at two levels — without ever asking for a second password:

1. **Reverse-proxy gate:** `/sftpgo` includes `snippets/auth.conf`, so nginx redirects unauthenticated visitors to `https://<host>/authelia/` before requests reach SFTPGo.
2. **OpenID Connect (OIDC) SSO:** SFTPGo's WebClient shows only the **"Sign in with OpenID"** button (`ENABLED_LOGIN_METHODS=2`) and delegates sign-in to Authelia (`https://<host>/authelia`). When you already have an active Authelia session (1FA or 2FA TOTP + 30-day Remember Me), clicking that button signs you straight in without a consent prompt (`consent_mode: implicit`).

Because SFTPGo requires an internal user record in `~/docker/sftpgo/sftpgo.db` to map the `preferred_username` claim to `/srv/home`, sbox-pack seeds the master account with an unprinted random password (so password login is unusable and `sudo sbox install sftpgo` never prompts for your master password). It also sets `filters.web_client` (`mfa-disabled`, `password-change-disabled`, `password-reset-disabled`, `publickey-change-disabled`, `tls-cert-change-disabled`, `api-key-auth-change-disabled`) so the WebClient hides its own **2FA** sidebar item, **Change password** menu entry, and unused SSH key / TLS certificate / API key controls on **Profile** — Authelia owns login and 2FA, and the other protocols are disabled.

**TLS & internal routing:** SFTPGo talks to Authelia's OIDC discovery/token endpoints over HTTPS via `extra_hosts` (`<host>:host-gateway`), going straight to host nginx on port 443 (so Cloudflare proxies, NAT without hairpinning, and `.local` hostnames work). Its CA bundle (`~/docker/sftpgo/ca-bundle.pem`, `SSL_CERT_FILE`) combines Debian's system CAs with nginx's current certificate — so it works on a fresh server with the temporary self-signed placeholder certificate, warns you in `~/step_by_step_guide.txt` until `sudo sbox install letsencrypt` is run, and switches automatically to Let's Encrypt once installed.

Brute-force protection runs at both layers: Authelia's built-in `regulation` + fail2ban (`[authelia]` and `nginx-limit-req` on share paths), plus SFTPGo's built-in Defender (`SFTPGO_DEFENDER__ENABLED=true`) per real client IP (`X-Forwarded-For`).

## Public share endpoints

Only the paths needed for public share links bypass Authelia; everything else under `/sftpgo` stays behind `snippets/auth.conf`:

| Location (config file) | Purpose | Methods | Rate limit |
|---|---|---|---|
| `^~ /sftpgo/static/` (`sftpgo-static.conf`) | Static CSS/JS, fonts, icons, i18n JSON (no user data) | `GET`, `HEAD` | No |
| `~ ^/sftpgo/web/client/pubshares/[^/]+/(?:dirs\|login)$` (`sftpgo-shares.conf`) | Share folder listings and password unlock form | `GET`, `HEAD`, `POST` (≤ 64 KB) | Yes (10 req/s, burst 60) |
| `/sftpgo/web/client/pubshares/` (`sftpgo-shares.conf`) | Share browser, direct file downloads / streams, and uploads on Write / Read-Write shares | `GET`, `HEAD`, `POST` (unbuffered, no nginx size cap) | No (unbuffered, 1 h timeout) |

Guardrails on these public paths:
- **Enforced by SFTPGo per share:** unknown or expired share IDs return `404`; passworded shares require unlocking first; **Read**-scoped shares refuse uploads (`403`). SFTPGo checks the share ID, scope, expiry, password, IP mask, and path containment before reading an upload body.
- **Upload scopes (`Write` and `Read/Write`):** nginx streams `POST` uploads straight to SFTPGo (`client_max_body_size 0`, `proxy_request_buffering off`, 1 h timeout) so nothing is spooled to disk by nginx if SFTPGo rejects the request. Anyone with a Write or Read/Write link (and its password, if set) can upload into that shared folder up to available disk space, so set an expiration date, password, or IP mask on upload shares. `PUT`/`PATCH`/`DELETE` stay denied (`403`).
- **No credential forwarding:** nginx strips `Authorization` before proxying.
- **Smooth media seeking:** file downloads and streams are unbuffered with `proxy_read_timeout 1h` and no rate limit, so `mpv` can send rapid HTTP `206` Range requests.

## Creating shares and playing in MPV

1. Open `https://<host>/sftpgo/` and click **Sign in with OpenID** (uses your active Authelia session).
2. Go to **Shares → Add** (or click the share icon on a folder/file), choose the scope (**Read** for downloads/streaming, **Write** for a dropbox, or **Read/Write** for both), plus optional expiry, password, max tokens, or allowed IP/mask.
3. Click the share's link icon and copy the **Single directory** link (`.../web/client/pubshares/<id>/browse`).
4. Open that share link in any browser (no server login needed). Right-click any file → **Copy Link Address** and pass it directly to `mpv`:
   ```bash
   mpv 'https://box.example.com/sftpgo/web/client/pubshares/<id>/browse?path=%2Fepisode01.mkv'
   ```
   *(Manage or revoke shares anytime under **Shares**.)*

Verify a direct file link without credentials:

```bash
curl -I 'https://box.example.com/sftpgo/web/client/pubshares/<id>/browse?path=%2F<filename>'
curl -s -o /dev/null -w '%{http_code}\n' -r 0-99 'https://box.example.com/sftpgo/web/client/pubshares/<id>/browse?path=%2F<filename>'
```

Expect `200` with `Accept-Ranges: bytes` on the first command and `206` on the second.

## Files and OIDC refresh

| Path | Role |
|---|---|
| `~/docker/sftpgo/sftpgo.db` | SQLite database (master account record with random unused password + share links); existing shares are preserved across updates |
| `~/docker/sftpgo/oidc.env` | Mode `0600` Compose `env_file` with OIDC client secret, endpoints, and `SSL_CERT_FILE` |
| `~/docker/sftpgo/ca-bundle.pem` | System CAs + current nginx cert for SFTPGo's OIDC HTTPS calls (refreshed on `sbox update` and `sbox install letsencrypt`) |
| `/etc/authelia/oidc-jwks.pem` | Authelia RSA-2048 OIDC signing key (`0440 authelia:authelia`) |
| `/etc/nginx/apps/sftpgo*.conf`, `/etc/nginx/conf.d/sbox-sftpgo.conf` | Managed nginx locations and rate-limit zone |

Re-sync SFTPGo's OIDC config, CA bundle, and user record anytime with `sudo sbox logins sftpgo`. Rotating your master password (`sudo sbox passwd <master>`) updates Authelia directly and requires no SFTPGo password change.

## Switching from copyparty or FileBrowser

Remove the older file browser app before updating to the SFTPGo release:

```bash
sudo sbox remove copyparty --purge   # or: sudo sbox remove filebrowser --purge
sudo sbox update
sudo sbox install sftpgo
```

Your home directory files are never touched. Optionally clean up the old Docker image afterwards (`docker image rm copyparty/min:latest`).
