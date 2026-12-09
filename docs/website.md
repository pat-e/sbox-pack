# Static Website Hosting (`/srv/www`)

Paths not claimed by an installed app (`https://<host>/`, `/about/`, …) are served from **`/srv/www`**:

- Created empty by the `nginx` app. While empty, unclaimed paths return `404` so scanners learn nothing from `/`.
- Files placed in `/srv/www` are served **publicly** over HTTPS using the server's certificate, with no login.
- sbox-pack never modifies or deletes `/srv/www`, including during updates or `sbox remove nginx --purge`.

Examples below use `box.example.com` as the hostname and `you` as the master user.

## Supported content and path mapping

**Static files only** (HTML, CSS, JS, images, media, PDFs, or output from static site generators like Hugo/Eleventy). PHP is intentionally omitted: a public PHP script running through nginx as `www-data` would have read access to `/etc/htpasswd.d/htpasswd.<master>`. Dynamic apps belong in isolated Docker containers behind their own nginx location.

| URL | Result |
|---|---|
| `https://box.example.com/` | `/srv/www/index.html` |
| `https://box.example.com/photos.html` | `/srv/www/photos.html` |
| `https://box.example.com/blog/` | `/srv/www/blog/index.html` |
| `https://box.example.com/blog` | redirects to `/blog/` |
| Directory without `index.html` | `404` (unless `autoindex` is enabled below) |
| Dotfiles / dotdirs (`.git/`, `.env`) | `404` (only `/.well-known/` is allowed) |

App locations (`/sonarr/`, `/panel/`, …) always take precedence over folders with the same name in `/srv/www`.

## Uploading files

`/srv/www` is owned by `<master>:www-data` with mode `2750` (setgid), so files uploaded as the master user inherit group `www-data` and are readable by nginx without `sudo`:

- **scp:**
  ```bash
  scp -P <ssh-port> -r ./site/. you@box.example.com:/srv/www/
  ```
- **rsync** (use `-rlt`, not `-a`, so your local machine's group doesn't overwrite `www-data`):
  ```bash
  rsync -rlt --delete -e 'ssh -p <ssh-port>' ./site/ you@box.example.com:/srv/www/
  ```
- **FTPS (e.g. FileZilla):** log in as the master user (not chrooted) and upload directly to `/srv/www`. FTP-only accounts are jailed to their home directory and cannot reach `/srv/www`.

If a page returns `403` or `404` after copying files with `sudo cp` or `rsync -a`, reset permissions:

```bash
sudo chown -R you:www-data /srv/www
sudo chmod -R g+rX,g-w,o-rwx /srv/www
sudo find /srv/www -type d -exec chmod g+s {} +
```

## Custom locations

Name custom files in `/etc/nginx/apps/` with a `my-` prefix (e.g. `my-private.conf`). Removing an app deletes `<app>.conf` and `<app>-*.conf`, so `my-*.conf` files are never touched.

Rules for custom locations:
- Never use `return` inside a block that includes `snippets/auth.conf` (`return` runs in nginx's rewrite phase before `auth_basic`, bypassing authentication).
- Always validate with `sudo nginx -t` before reloading nginx.

### Private sub-folder (behind the web login)

```bash
sudo tee /etc/nginx/apps/my-private.conf >/dev/null <<'NGINX'
# Authenticated: yes, master web login (/srv/www/private/)
location /private/ {
    include snippets/auth.conf;
    root /srv/www;
    index index.html;
}
NGINX
sudo nginx -t && sudo systemctl reload nginx
```

### Directory listings (download folders)

Direct file URLs in `/srv/www` work out of the box, while directories return `404`. To enable nginx `autoindex` for specific folders (public or authenticated), put one `location` block per folder in `/etc/nginx/apps/my-website.conf`:

```bash
sudo tee /etc/nginx/apps/my-website.conf >/dev/null <<'NGINX'
# Authenticated: no, public directory listing
location /tools/ {
    root /srv/www;
    autoindex on;
    autoindex_exact_size off;
    autoindex_localtime on;
    location ~ /\. { return 404; }
}

# Authenticated: yes, master web login
location /transfer/ {
    include snippets/auth.conf;
    root /srv/www;
    autoindex on;
    autoindex_exact_size off;
    autoindex_localtime on;
    location ~ /\. { return 404; }
}
NGINX
sudo nginx -t && sudo systemctl reload nginx
```

Use hard-to-guess names for public download folders (scanners probe `/files/`, `/download/`, etc.). For expiring or password-protected shares, use FileBrowser share links instead ([apps/filebrowser.md](apps/filebrowser.md)).

### Folder outside `/srv/www`

Use `alias` (both paths ending with `/`):

```bash
sudo install -d -m 2750 -o you -g www-data /srv/docs
sudo tee /etc/nginx/apps/my-docs.conf >/dev/null <<'NGINX'
# Authenticated: no, public documentation
location /docs/ {
    alias /srv/docs/;
    index index.html;
}
NGINX
sudo nginx -t && sudo systemctl reload nginx
```

Add `include snippets/auth.conf;` inside the block to require the web login.

## Hosting a second domain

To serve a separate domain (e.g. `www.example.com`) alongside your apps without exposing apps on that domain:

1. Point `www.example.com` A/AAAA records to the server.
2. Create its web root:
   ```bash
   sudo install -d -m 2750 -o you -g www-data /srv/www.example.com
   ```
3. Issue a certificate using sbox-pack's ACME webroot and run the deploy hook once (certbot runs the hook automatically on renewals, not on initial `certonly`):
   ```bash
   sudo certbot certonly --webroot -w /var/www/acme --key-type ecdsa \
     -d www.example.com --cert-name www.example.com
   sudo RENEWED_LINEAGE=/etc/letsencrypt/live/www.example.com RENEWED_DOMAINS=www.example.com \
     /etc/letsencrypt/renewal-hooks/deploy/sbox-deploy
   ```
   The cert lands in `/etc/nginx/ssl/www.example.com/` and is monitored automatically by the dashboard's Health page.
4. Add a dedicated site config (sbox-pack ignores other files in `sites-available/`):
   ```bash
   sudo tee /etc/nginx/sites-available/www.example.com.conf >/dev/null <<'NGINX'
   server {
       listen 443 ssl;
       listen [::]:443 ssl;   # remove if the server has no IPv6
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

To remove the second domain later, delete the symlink in `sites-enabled/`, reload nginx, and run `sudo certbot delete --cert-name www.example.com && sudo rm -r /etc/nginx/ssl/www.example.com`.

## Security notes

- Everything in `/srv/www` is public unless protected by a custom `auth.conf` location. Do not drop backups, keys, or `.env` files there.
- fail2ban continues to ban scanners probing `.env`, `.git/`, `wp-login.php`, etc. regardless of whether `/srv/www` is populated.
