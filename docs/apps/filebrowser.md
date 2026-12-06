# FileBrowser (FileBrowser Quantum)

The `filebrowser` app is a web file manager for the master user's whole home
(`https://<host>/filebrowser/`), with share links for other people.

## Why Quantum

The original FileBrowser (`filebrowser/filebrowser`) was archived on
2026-09-01: no more releases, no more security fixes. sbox-pack therefore
runs **FileBrowser Quantum** (`gtstef/filebrowser:stable`), its maintained
fork. Other file managers were checked (Filestash, FileRise, copyparty,
SFTPGo, Cloud Commander); none fits a single admin with share links better.

Quantum's analytics are off unless an admin turns them on (Settings);
sbox-pack leaves them off and switches off its update check (`sbox update`
keeps the image current).

## Two logins for the admin part

FileBrowser can delete or change anything in the home, so the admin web page
and its API sit behind **two** logins:

1. nginx's web login (basic auth), the master user and password, like every
   other app (`snippets/auth.conf`);
2. FileBrowser's own login behind it: the same master user and password.

A browser shows the web login popup first, then FileBrowser's login page.
fail2ban watches both: `nginx-http-auth` the web login, `nginx-sbox-applogin`
FileBrowser's (a 401 from its login API).

The master is FileBrowser's only user and its admin. Nobody can sign up
(`signup: false`), there is no anonymous access, and WebDAV is off (its
clients send a basic-auth login, which nginx's web login takes for itself).
New files are 664 and folders 775, owned by the master (the container runs
as the master user), like every other app's files.

## What is public: share links

A share link must open for anyone who has it, without a login (family and
friends, or a video player). So exactly these paths skip the web login; all
other paths under `/filebrowser`, including `/filebrowser/public/` itself and
anything else under it, need the web login:

| Location (nginx file) | What | Methods | Rate limit |
|---|---|---|---|
| `^~ /filebrowser/public/share/` (`filebrowser-share.conf`) | the share page, `/filebrowser/public/share/<hash>` | GET, HEAD | yes |
| `^~ /filebrowser/public/static/` (`filebrowser-static.conf`) | the scripts, styles, fonts and icons the share page loads: FileBrowser's published program files, no user data | GET, HEAD | no |
| `^~ /filebrowser/public/api/` (`filebrowser-api.conf`) | the share API: the share's details, file list, thumbnails | GET, HEAD | yes |
| `= /filebrowser/public/api/resources/view-token` (in `filebrowser-api.conf`) | a short-lived token the share page asks for to show a file inline | POST only | yes |
| `~ ^/filebrowser/public/api/(resources/download\|resources/view\|raw\|media/stream)$` (in `filebrowser-api.conf`) | the file itself: download, direct link, inline view, video/audio stream | GET, HEAD | no |

Why this is safe:

- **Every public API call names a share** (`?hash=...`). FileBrowser answers
  only for a valid, unexpired share, and only inside the shared file or
  folder. An unknown, expired or deleted share gets 404 and no file; its
  page shows FileBrowser's "This location can't be reached". A password
  share also needs its password. nginx caches nothing here, so FileBrowser
  decides on every request.
- **The admin API is not public.** It lives under `/filebrowser/api/`; the
  public one under `/filebrowser/public/api/`. FileBrowser serves only
  `api/`, `share/` and `static/` under `public/`.
- **Shares are read only.** nginx lets only GET and HEAD through (plus the
  view-token POST), so no share can upload, delete, rename or move,
  whatever was ticked when it was made (FileBrowser refuses those too
  unless a share was made with such rights).
- **No password leaks.** A browser that logged in to `/filebrowser` may send
  that login along to the public paths too; nginx drops it there.
- **Rate limit.** The share page and share API allow 10 requests a second
  per address, with a burst of 100 (a folder of thumbnails); more get 429,
  which fail2ban's `nginx-limit-req` jail counts. It slows down anyone
  guessing share links or share passwords. Downloads and streams are not
  limited: a player sends many range requests while seeking.
- A family member with an expired link is not banned: 404s and 401s on
  share links match no fail2ban filter.

The share page's **Login** button leads to `/filebrowser/login`, behind the
web login; for anyone but you it only shows the login popup. "Hide login
option" in a share's settings hides it.

## Sharing files

In FileBrowser, select a file or folder → Share. Set an expiry (minutes,
hours or days) for links you give to others; leave it empty for a link that
never expires. A password is optional. FileBrowser lists your shares under
Settings → Shares, where you can delete one; the link stops working at once
(as it does when it expires).

Each share has two links:

- the **share link**, `https://<host>/filebrowser/public/share/<hash>`: the
  page with the file or folder, a player for videos, a Download button;
- the **direct link**, `https://<host>/filebrowser/public/api/resources/download?hash=<hash>`
  (for a file in a shared folder add `&path=/<name>`): the file itself. It
  answers HTTP Range requests (206), with the file's type, so a player can
  seek. MPV plays it as is:

  ```
  mpv 'https://box.example.com/filebrowser/public/api/resources/download?hash=<hash>'
  ```

  The same link works for casting to a Chromecast.

To check a link from a shell (no login needed):

```
curl -I 'https://box.example.com/filebrowser/public/api/resources/download?hash=<hash>'
curl -s -o /dev/null -w '%{http_code}\n' -r 0-99 'https://box.example.com/filebrowser/public/api/resources/download?hash=<hash>'
```

The first shows `200`, `Accept-Ranges: bytes` and the file's
`Content-Type`; the second prints `206`.

## Files and settings

| Path | What |
|---|---|
| `~/docker/filebrowser/data/config.yaml` | Quantum's settings, written once before its first start (`src/docker/seed/filebrowser/config.yaml`); yours from then on. `cd ~/docker && docker compose restart filebrowser` after a change |
| `~/docker/filebrowser/data/database.sqlite` | users, shares and the settings made in the web page |
| `/etc/nginx/apps/filebrowser*.conf`, `/etc/nginx/conf.d/sbox-filebrowser.conf` | the locations above and the rate limit; sbox-pack's files, put back by every reinstall and by migrations that change them |

`sudo sbox logins filebrowser` sets the master password in FileBrowser again;
`sudo sbox passwd <master>` changes it everywhere.

## Servers that had the original FileBrowser

`sudo sbox update` to v0.1.31 or later switches to Quantum (migration 0025):

1. stops and removes the old container, then its image
   (`filebrowser/filebrowser`);
2. moves the old settings and database to
   `~/backup/docker/filebrowser-original/` (yours only, 0700); nothing is
   deleted;
3. starts Quantum with a fresh database and installs the nginx files above
   (the admin part behind the web login again);
4. sets the master password as FileBrowser's login. `sudo sbox update` asks
   for it in a terminal; without one, run `sudo sbox logins filebrowser`
   afterwards (until then nobody can log in to FileBrowser).

What carries over: your files (FileBrowser never stored them; it shows the
home). What does not: **share links** and FileBrowser's own settings (view
mode, sorting). Make the shares you still need again. Old links had another
form (`/filebrowser/share/<hash>`) and now ask for the web login. Quantum can
import the old database, but the shares come out broken (without a source)
and would need a hand-made fix in Quantum's database, so sbox-pack starts
fresh. The only user was the master, whom sbox-pack sets up again.

When everything works, the backup can go:
`rm -rf ~/backup/docker/filebrowser-original`.
