# SFTPGo

The `sftpgo` app provides a clean web file browser over the master user's home directory at `https://<host>/sftpgo/`, with ad-hoc public folder/file share links whose files are direct HTTP URLs (ready to paste straight into `mpv` or VLC).

## Image choice & protocol hardening

sbox-pack runs **`drakkan/sftpgo:latest`** (the official image of [SFTPGo](https://github.com/drakkan/sftpgo)), configured exclusively for WebClient + public shares:
- **Disabled protocols:** SFTP (`port: 0`), FTP (`port: 0`), WebDAV (`port: 0`), WebAdmin (`ENABLE_WEB_ADMIN=false`), and Admin REST API (`ENABLE_REST_API=false`) are all turned off.
- **Isolation:** runs as the master UID/GID on the isolated `browser` Docker network (internet access only; no access to Sonarr, Prowlarr, qBittorrent, or Syncthing).

## Authentication model

Because SFTPGo can read, write, move, and delete anything in the master home directory, the WebClient (`/sftpgo/`) requires **two logins**:

1. **nginx basic auth** (`snippets/auth.conf`, master user and password).
2. **SFTPGo WebClient's own login** (same master user and password, hashed with `argon2id` in `~/docker/sftpgo/sftpgo.db`).

Brute-force protection runs at both layers: fail2ban watches nginx basic auth (`nginx-http-auth`) and rate-limited share paths (`nginx-limit-req`), while SFTPGo's built-in Defender (`SFTPGO_DEFENDER__ENABLED=true`) bans repeated wrong logins per real client IP (`X-Forwarded-For`).

## Public share endpoints

Only the paths needed for public share links bypass nginx basic auth; everything else under `/sftpgo` stays behind basic auth:

| Location (config file) | Purpose | Methods | Rate limit |
|---|---|---|---|
| `^~ /sftpgo/static/` (`sftpgo-static.conf`) | Static CSS/JS, fonts, icons, i18n JSON (no user data) | `GET`, `HEAD` | No |
| `~ ^/sftpgo/web/client/pubshares/[^/]+/(?:dirs\|login)$` (`sftpgo-shares.conf`) | Share folder listings and password unlock form | `GET`, `HEAD`, `POST` (≤ 64 KB) | Yes (10 req/s, burst 60) |
| `/sftpgo/web/client/pubshares/` (`sftpgo-shares.conf`) | Share browser and direct file downloads / streams | `GET`, `HEAD`, `POST` (≤ 64 KB) | No (unbuffered, 1 h timeout) |

Guardrails on these public paths:
- **Scoped by share ID:** unknown or expired share IDs return `404`; passworded shares require unlocking first.
- **No uploads through public shares:** `PUT`/`PATCH`/`DELETE` are denied (`403`) and `POST` is capped at 64 KB (enough for share password unlock and multi-file zip selection).
- **No credential forwarding:** nginx strips `Authorization` before proxying.
- **Smooth media seeking:** file downloads and streams are unbuffered with `proxy_read_timeout 1h` and no rate limit, so `mpv` can send rapid HTTP `206` Range requests.

## Creating shares and playing in MPV

1. Open `https://<host>/sftpgo/` and log in with your master user and password.
2. Go to **Shares → Add** (or click the share icon on a folder/file), choose **Read** scope, optional expiry, and optional password.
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

## Files and password sync

| Path | Role |
|---|---|
| `~/docker/sftpgo/sftpgo.db` | SQLite database (master account argon2id hash + share links); existing shares are preserved across password rotations |
| `/etc/nginx/apps/sftpgo*.conf`, `/etc/nginx/conf.d/sbox-sftpgo.conf` | Managed nginx locations and rate-limit zone |

Re-sync the login password with `sudo sbox logins sftpgo` (or rotate everywhere with `sudo sbox passwd <master>`).

## Switching from copyparty or FileBrowser

Remove the older file browser app before updating to the SFTPGo release:

```bash
sudo sbox remove copyparty --purge   # or: sudo sbox remove filebrowser --purge
sudo sbox update
sudo sbox install sftpgo
```

Your home directory files are never touched. Optionally clean up the old Docker image afterwards (`docker image rm copyparty/min:latest`).
