# Your own web page

nginx serves the apps under their own paths (`/sonarr/`, `/panel/`, …). Every
other path, including the start page `https://<your host>/`, comes from the
folder **`/srv/www`**:

- The nginx app creates it **empty**. While it is empty, every such path
  answers **404 Not Found**, so nobody learns anything about the server
  from it.
- Put files there and they are your **public** web page, with the same HTTPS
  certificate as the apps. No login is asked for.
- sbox-pack never changes or deletes what is in `/srv/www`, not on update,
  not on `sbox remove nginx --purge`.

The examples use `box.example.com` as the server's host name and `you` as the
master user. Use your own names.

## What it can serve

**Static files only**: HTML, CSS, JavaScript, images, videos, PDFs, the output
of a static site generator (Hugo, Jekyll, Eleventy, …). There is no PHP and no
database. A WordPress or another program that runs on the server would be a
Docker app of its own.

**Why no PHP here:** a PHP page is a program that strangers on the internet
start on your server. Through nginx it would run as `www-data`. That user can
read the web login's password file, and the web login's password is also
your Linux and `sudo` password. One bug in a public PHP script could leak it.
A program that needs PHP belongs in its own Docker container, which cannot see
the host's files, behind its own nginx location.

How paths map to files:

| Address | File |
|---|---|
| `https://box.example.com/` | `/srv/www/index.html` |
| `https://box.example.com/photos.html` | `/srv/www/photos.html` |
| `https://box.example.com/blog/` | `/srv/www/blog/index.html` |
| `https://box.example.com/blog` | redirects to `/blog/` |
| a folder without `index.html` | 404, unless you turn on its file list ([Download folders](#download-folders-with-a-file-list)) |
| anything starting with a dot (`/.git/`, `.env`) | 404 (only `/.well-known/` is served) |

**The apps win.** `/sonarr/`, `/panel/` and every other app path are never
read from `/srv/www`, even if a folder there has the same name.

## Your first page

As the master user on the server (no `sudo` needed, the folder is yours):

```bash
cat > /srv/www/index.html <<'HTML'
<!doctype html>
<html lang="en">
<meta charset="utf-8">
<title>Hello</title>
<h1>Hello from my server</h1>
HTML
```

Open `https://box.example.com/`: it shows your page. Delete the file and the
start page is a 404 again.

## Uploading a site

Any of these works. Each writes the files as the master user, which is what
nginx needs (see [Permissions](#permissions)).

- **scp** from your computer (the SSH port is the one you chose at install):

  ```bash
  scp -P <ssh port> -r ./site/. you@box.example.com:/srv/www/
  ```

- **rsync** from your computer, which also deletes files you removed locally.
  Use `-rlt`, not `-a`: `-a` would copy your computer's file group, and nginx
  could not read the files.

  ```bash
  rsync -rlt --delete -e 'ssh -p <ssh port>' ./site/ you@box.example.com:/srv/www/
  ```

- **FTP over TLS** (FileZilla on your computer), logged in as the master user:
  change to `/srv/www` and upload. The master user is not locked into its home
  folder, FTP-only users are, so they cannot reach `/srv/www`.

## Sub-folders

### Public sub-folder

Make a folder in `/srv/www`. That is all: `/srv/www/blog/index.html` is
`https://box.example.com/blog/`.

### Private sub-folder, behind the web login

A page only you should see, with the same login as the apps. Add a small
location file to nginx. Name it `my-<something>.conf`: removing an app deletes
`/etc/nginx/apps/<app>.conf` and `<app>-*.conf`, and no app is called `my`.

```bash
sudo tee /etc/nginx/apps/my-private.conf >/dev/null <<'NGINX'
# Authenticated: yes, the web login (my private pages in /srv/www/private/)
location /private/ {
    include snippets/auth.conf;
    root /srv/www;
    index index.html;
}
NGINX
sudo nginx -t && sudo systemctl reload nginx
```

Now `/srv/www/private/` asks for the web login. Everything else in `/srv/www`
stays public.

Two rules for your own location files:

- Don't use `return` in a location that includes `snippets/auth.conf`. nginx
  runs `return` before it checks the login, so the login would be skipped.
- Always run `sudo nginx -t` before the reload. It finds typos while the old
  config is still running.

### Download folders with a file list

Every file in `/srv/www` can be downloaded by its exact address, with no
extra setup: `/srv/www/tools/edgesetup.exe` is
`https://box.example.com/tools/edgesetup.exe`. Only the folder itself,
`https://box.example.com/tools/`, is a 404. Someone needs the full link.

To let a folder also show nginx's plain file list (click a file to download
it), name it in a location file of your own. One file can hold one folder or
several. Call it `my-website.conf` (or any `my-<name>.conf`), so no app's
remove ever deletes it.

**Example 1: one folder.** `/srv/www/tools` gets a public file list:

```bash
sudo tee /etc/nginx/apps/my-website.conf >/dev/null <<'NGINX'
# Authenticated: no, public on purpose (tools for colleagues)
location /tools/ {
    root /srv/www;
    autoindex on;              # list the folder (and its sub-folders)
    autoindex_exact_size off;  # sizes as 12K, 3M, 1G
    autoindex_localtime on;    # times in the server's time zone

    # Hidden files are not listed by autoindex; this also refuses them
    # when someone types their name.
    location ~ /\. {
        return 404;
    }
}
NGINX
sudo nginx -t && sudo systemctl reload nginx
```

**Example 2: several folders in the same file.** One block per folder.
Here `/srv/www/tools` stays public, and `/srv/www/transfer` asks for the web
login (`include snippets/auth.conf;` as the first line of its block):

```bash
sudo tee /etc/nginx/apps/my-website.conf >/dev/null <<'NGINX'
# Authenticated: no, public on purpose (tools for colleagues)
location /tools/ {
    root /srv/www;
    autoindex on;
    autoindex_exact_size off;
    autoindex_localtime on;
    location ~ /\. {
        return 404;
    }
}

# Authenticated: yes, the web login (my own transfers)
location /transfer/ {
    include snippets/auth.conf;
    root /srv/www;
    autoindex on;
    autoindex_exact_size off;
    autoindex_localtime on;
    location ~ /\. {
        return 404;
    }
}
NGINX
sudo nginx -t && sudo systemctl reload nginx
```

A third folder is one more block of the same shape. Change both the path
after `location` and the comment.

What visitors get with example 2:

| Address | Answer |
|---|---|
| `https://box.example.com/` | 404 (no `index.html` in `/srv/www`) |
| `https://box.example.com/tools/` | the file list |
| `https://box.example.com/tools/.env` | 404 (hidden file) |
| `https://box.example.com/transfer/` and its files | the web login first, then the list or the file |
| `https://box.example.com/other/` | 404 (not named in the file) |
| `https://box.example.com/other/file.txt` | the file (a direct link always works) |

A public list shows everything in that folder to anyone who has the address,
and scanners try common names like `/files/` or `/download/`. Pick a name that
is hard to guess for a public folder, and keep only what may be public in it.
For one-off private transfers, FileBrowser's share links can expire and have a
password of their own.

### A sub-folder from somewhere else

Files that live outside `/srv/www`, for example `/srv/docs`, use `alias` (both
paths end with `/`):

```bash
sudo install -d -m 2750 -o you -g www-data /srv/docs
sudo tee /etc/nginx/apps/my-docs.conf >/dev/null <<'NGINX'
# Authenticated: no, public on purpose (my documentation)
location /docs/ {
    alias /srv/docs/;
    index index.html;
}
NGINX
sudo nginx -t && sudo systemctl reload nginx
```

Add `include snippets/auth.conf;` inside the braces to put it behind the web
login.

## A second domain

To serve a site under its own name, such as `www.example.com`, next to the
apps on `box.example.com`:

1. **DNS:** point `www.example.com` at the server (the same A/AAAA record as
   `box.example.com`). Ports 80 and 443 are already open.

2. **A folder for it:**

   ```bash
   sudo install -d -m 2750 -o you -g www-data /srv/www.example.com
   ```

3. **A certificate.** sbox-pack's port 80 answers Let's Encrypt's check for
   every name, so ask certbot for one with the same webroot. Then copy it into
   place once with sbox-pack's deploy hook. certbot runs the hook by itself on
   every renewal, but not after this first `certonly`.

   ```bash
   sudo certbot certonly --webroot -w /var/www/acme --key-type ecdsa \
     -d www.example.com --cert-name www.example.com
   sudo RENEWED_LINEAGE=/etc/letsencrypt/live/www.example.com RENEWED_DOMAINS=www.example.com \
     /etc/letsencrypt/renewal-hooks/deploy/sbox-deploy
   ```

   The certificate now sits in `/etc/nginx/ssl/www.example.com/`. The
   dashboard's Health page lists it, and it warns before it expires.

4. **A site for it** in its own file. sbox-pack never touches other files in
   `sites-available/`:

   ```bash
   sudo tee /etc/nginx/sites-available/www.example.com.conf >/dev/null <<'NGINX'
   # Public site for www.example.com, files in /srv/www.example.com.
   # http:// is redirected to https:// by sbox-pack's port 80 server.
   server {
       listen 443 ssl;
       listen [::]:443 ssl;   # remove this line if the server has no IPv6
       http2 on;
       server_name www.example.com;
       server_tokens off;

       ssl_certificate     /etc/nginx/ssl/www.example.com/fullchain.pem;
       ssl_certificate_key /etc/nginx/ssl/www.example.com/key.pem;
       include snippets/ssl-params.conf;

       root /srv/www.example.com;
       index index.html;

       location ~ /\.(?!well-known/) {
           return 404;
       }
   }
   NGINX
   sudo ln -s ../sites-available/www.example.com.conf /etc/nginx/sites-enabled/
   sudo nginx -t && sudo systemctl reload nginx
   ```

The apps stay on `box.example.com` only. `www.example.com/sonarr/` is a 404.

To take the domain down again: remove the link in `sites-enabled/`, reload
nginx, and delete the certificate with
`sudo certbot delete --cert-name www.example.com` and
`sudo rm -r /etc/nginx/ssl/www.example.com`.

## Permissions

`/srv/www` belongs to the master user, with group `www-data` (the group nginx
runs as) and mode `2750`. The `2` (setgid) makes every new file and folder
inside get group `www-data` too, so nginx can read it, even an FTP upload
(FTP creates files as `0660`). Other users on the server cannot read the
folder.

If a page shows **403 Forbidden** or **404**, check the file:

```bash
ls -l /srv/www/index.html     # group must be www-data, and it must be readable for the group
```

Files copied with `sudo cp` belong to root, and `rsync -a` copies keep the
group from your computer. Fix both with:

```bash
sudo chown -R you:www-data /srv/www
sudo chmod -R g+rX,g-w,o-rwx /srv/www
sudo find /srv/www -type d -exec chmod g+s {} +
```

## Security

- Everything in `/srv/www` is **public**. Don't put backups, `.env` files,
  keys or passwords there. Hidden files are refused, but a `backup.zip` is
  not.
- Search engines and scanners will find a page at `/`. fail2ban keeps
  banning the scanners that probe for `.env`, `.git/`, `wp-login.php` and the
  like, whether or not you have a page.
- The apps stay behind the web login. Your page doesn't change that.
