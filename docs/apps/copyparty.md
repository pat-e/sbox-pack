# copyparty

The `copyparty` app provides a lightweight web file server over the master user's home directory at `https://<host>/copyparty/`, with ad-hoc public share links whose files are plain direct HTTP URLs (ready to paste straight into `mpv` or VLC).

## Image choice

sbox-pack runs **`copyparty/min:latest`** (the official minimal image of [copyparty](https://github.com/9001/copyparty)), replacing FileBrowser Quantum. It runs as the master UID/GID on the isolated `browser` Docker network (internet access only; no access to Sonarr, Prowlarr, qBittorrent, or Syncthing).

## Authentication model

Because copyparty can read, write, move, and delete anything in the master home directory, the admin UI (`/copyparty/`) requires **two logins**:

1. **nginx basic auth** (`snippets/auth.conf`, master user and password).
2. **copyparty's own login** (same master user and password, stored as a salted `scrypt` hash in `accounts.conf`; `no-bauth` ensures Basic Auth headers are never accepted by copyparty directly).

Brute-force protection runs at both layers: fail2ban watches nginx basic auth (`nginx-http-auth`) and rate-limited share paths (`nginx-limit-req`), while copyparty's built-in `--ban-pw` bans repeated wrong passwords per real client IP.

## Public share endpoints

Only the paths needed for public share links bypass nginx basic auth; everything else under `/copyparty` stays behind basic auth:

| Location (config file) | Purpose | Methods | Rate limit |
|---|---|---|---|
| `^~ /copyparty/.cpr/` (`copyparty-static.conf`) | Static CSS/JS/icons for share pages (no user data) | `GET`, `HEAD` | No |
| `~ ^/copyparty/shares/(?:.*/)?$` (`copyparty-shares.conf`) | Share folder listings and password unlock form | `GET`, `HEAD`, `POST` (≤ 64 KB) | Yes (10 req/s, burst 60) |
| `/copyparty/shares/` (`copyparty-shares.conf`) | Direct file downloads and media streams inside a share | `GET`, `HEAD` | No (unbuffered, 1 h timeout) |

Guardrails on these public paths:
- **Scoped by share key:** unknown or expired share keys return `404` (`vague-403`); passworded shares require unlocking first.
- **No uploads through public shares:** individual share file paths allow `GET`/`HEAD` only, and directory `POST` is capped at 64 KB (enough for the unlock form).
- **No credential forwarding:** nginx strips `Authorization` before proxying.
- **Smooth media seeking:** file transfers inside shares are unbuffered with `proxy_read_timeout 1h` and no rate limit, so `mpv` can send rapid HTTP `206` Range requests.

## Creating shares and playing in MPV

1. Open `https://<host>/copyparty/` and log in.
2. Browse to the folder (or select files) you want to share and click the **Share** button in the bottom-right corner.
3. Choose **read** permission, optional expiry, and optional password — copyparty creates a link such as:
   ```
   https://box.example.com/copyparty/shares/<key>/
   ```
4. Open that share link in any browser (no server login needed). Every file listed is a direct HTTP link — right-click a file → **Copy Link Address** and pass it directly to `mpv`:
   ```bash
   mpv 'https://box.example.com/copyparty/shares/<key>/episode01.mkv'
   ```
   *(Manage or revoke shares anytime from copyparty's share panel.)*

Verify a direct file link without credentials:

```bash
curl -I 'https://box.example.com/copyparty/shares/<key>/<filename>'
curl -s -o /dev/null -w '%{http_code}\n' -r 0-99 'https://box.example.com/copyparty/shares/<key>/<filename>'
```

Expect `200` with `Accept-Ranges: bytes` on the first command and `206` on the second.

## Files and password sync

| Path | Role |
|---|---|
| `~/docker/copyparty/cfg/copyparty.conf` | Seeded once from `src/docker/seed/copyparty/copyparty.conf`; user-owned afterwards (`cd ~/docker && docker compose restart copyparty` after edits) |
| `~/docker/copyparty/cfg/accounts.conf` | Managed by `sudo sbox logins copyparty` / `sudo sbox passwd <master>` (mode `0600`, scrypt hash only) |
| `~/docker/copyparty/cfg/shares.db` | Active share links |
| `/etc/nginx/apps/copyparty*.conf`, `/etc/nginx/conf.d/sbox-copyparty.conf` | Managed nginx locations and rate-limit zone |

## Upgrading from FileBrowser Quantum

Servers with `filebrowser` installed switch to `copyparty` automatically during `sudo sbox update` (migration `0032-filebrowser-to-copyparty.sh`):

1. Stops and removes the `filebrowser` container, its nginx files, and unused FileBrowser Docker images.
2. Moves `~/docker/filebrowser` to `~/backup/docker/filebrowser-quantum/` (`0700`).
3. Installs and starts `copyparty`, refreshes dashboard links, and sets the master login (if unattended without `SBOX_MASTER_PASSWORD_FILE`, run `sudo sbox logins copyparty` afterwards).

Your home directory files are untouched, and old FileBrowser share links do not carry over. Once satisfied, remove the backup with `rm -rf ~/backup/docker/filebrowser-quantum`.
