# FileBrowser (FileBrowser Quantum)

The `filebrowser` app provides a web file manager over the master user's home directory at `https://<host>/filebrowser/`, with optional public share links.

## Image choice

The original `filebrowser/filebrowser` repository was archived on 2026-09-01. sbox-pack runs **[FileBrowser Quantum](https://github.com/gtsteffaniak/filebrowser)** (`gtstef/filebrowser:stable`), an actively maintained fork suited to single-admin servers with share links. Built-in analytics and update checks are left disabled (`sbox update` handles image updates).

## Authentication model

Because FileBrowser can read, modify, and delete anything in the master home directory, the admin UI and `/filebrowser/api/` require **two logins**:

1. **nginx basic auth** (`snippets/auth.conf`, master user and password).
2. **FileBrowser's own login** (same master user and password).

fail2ban monitors both (`nginx-http-auth` for basic auth, `nginx-sbox-applogin` for `401` responses from FileBrowser's auth endpoints).

- The master user is the sole admin account; self-signup (`signup: false`) and anonymous access are off.
- WebDAV is disabled (WebDAV clients send basic-auth headers intercepted by nginx).
- The container runs as the master UID/GID, creating files with mode `0664` and directories `0775`.

## Public share endpoints

Share links must open without nginx basic auth (for browsers, media players, or casting). Only the paths below bypass `snippets/auth.conf`; everything else under `/filebrowser` — including `/filebrowser/public/` itself and `/filebrowser/api/` — stays behind basic auth:

| Location (config file) | Purpose | Methods | Rate limit |
|---|---|---|---|
| `^~ /filebrowser/public/share/` (`filebrowser-share.conf`) | Share viewer page (`/filebrowser/public/share/<hash>`) | `GET`, `HEAD` | Yes |
| `^~ /filebrowser/public/static/` (`filebrowser-static.conf`) | Static frontend assets for the share page (no user data) | `GET`, `HEAD` | No |
| `^~ /filebrowser/public/api/` (`filebrowser-api.conf`) | Share metadata, file listings, thumbnails | `GET`, `HEAD` | Yes |
| `= /filebrowser/public/api/resources/view-token` (`filebrowser-api.conf`) | Short-lived token for inline preview | `POST` only | Yes |
| `~ ^/filebrowser/public/api/(?:resources/download\|resources/view\|raw\|media/stream)$` (`filebrowser-api.conf`) | File download, direct link, inline view, media stream | `GET`, `HEAD` | No |

Guardrails on these public paths:
- **Scoped by share hash:** every public API call requires a valid, unexpired `?hash=...` (plus share password if configured); unknown/expired shares return `404`. nginx disables caching here.
- **Strictly read-only:** nginx rejects all write methods (`PUT`, `DELETE`, `PATCH`, and `POST` outside `view-token`), preventing uploads or edits even if a share is created with write permissions.
- **No credential forwarding:** nginx strips any `Authorization` header before proxying public paths.
- **Rate limiting:** the share page and metadata API allow 10 req/s per IP (burst 100 for thumbnail grids), returning `429` (watched by fail2ban `nginx-limit-req`). Downloads and streams are not rate-limited so players can issue range requests while seeking. Expired/invalid share `404`s do not trigger fail2ban.

The **Login** button shown on share pages points to `/filebrowser/login` (behind basic auth); toggle **Hide login option** in a share's settings to remove it.

## Creating and testing shares

Select a file or folder → **Share**, set an optional expiry and password, and manage active links under **Settings → Shares** (deleting a share revokes access immediately).

Each share exposes two URLs:
- **Share page:** `https://<host>/filebrowser/public/share/<hash>`
- **Direct link** *(supports HTTP `206` Range requests for seeking in MPV or casting to Chromecast)*:
  ```bash
  mpv 'https://box.example.com/filebrowser/public/api/resources/download?hash=<hash>'
  ```
  *(Append `&path=/<filename>` for a file inside a shared directory.)*

Verify a direct link without credentials:

```bash
curl -I 'https://box.example.com/filebrowser/public/api/resources/download?hash=<hash>'
curl -s -o /dev/null -w '%{http_code}\n' -r 0-99 'https://box.example.com/filebrowser/public/api/resources/download?hash=<hash>'
```

Expect `200` with `Accept-Ranges: bytes` on the first command and `206` on the second.

## Files and password sync

| Path | Role |
|---|---|
| `~/docker/filebrowser/data/config.yaml` | Seeded once from `src/docker/seed/filebrowser/config.yaml`; user-owned afterwards (`docker compose restart filebrowser` after edits) |
| `~/docker/filebrowser/data/database.sqlite` | Users, shares, and UI preferences |
| `/etc/nginx/apps/filebrowser*.conf`, `/etc/nginx/conf.d/sbox-filebrowser.conf` | Managed nginx locations and rate-limit zone |

Re-sync the login password with `sudo sbox logins filebrowser` (or rotate everywhere with `sudo sbox passwd <master>`).

## Upgrading from original FileBrowser

Servers running the original `filebrowser/filebrowser` image automatically switch to Quantum during `sudo sbox update` (v0.1.31+, migration `0025`):

1. Stops/removes the old container and `filebrowser/filebrowser` image.
2. Moves the old config/database to `~/backup/docker/filebrowser-original/` (`0700`).
3. Starts Quantum with a fresh database and installs the split nginx config.
4. Prompts for the master password to set FileBrowser's login (for unattended runs, run `sudo sbox logins filebrowser` afterwards).

Your home directory files are untouched, but **old share links and UI preferences do not carry over** (old `/filebrowser/share/<hash>` URLs now hit basic auth; recreate any needed shares). Once verified, remove the old backup with `rm -rf ~/backup/docker/filebrowser-original`.
