# Website Container (`~/website`)

By default, host nginx returns **`404`** for `/` and every path not claimed by an installed app.

To host your own HTML or PHP pages safely without exposing the host filesystem or host nginx's `www-data` credentials, install the optional **`website`** Docker app:

```bash
sudo sbox install website
```

## How it works

- **Image:** `lscr.io/linuxserver/nginx:latest` — bundles **nginx**, **PHP-FPM**, **SQLite** (`pdo_sqlite`), and standard PHP extensions.
- **Isolation:**
  - Runs on its own dedicated Docker network (`sbox_website`) with no access to Sonarr, Prowlarr, SABnzbd, NZBGet, Syncthing, or any other container.
  - Only `~/website` (mounted at `/www`) and `~/docker/website` (`/config`) are visible inside the container — the rest of your home directory, `~/.ssh`, `/etc/htpasswd.d`, and media folders are unreachable.
  - Host nginx terminates HTTPS/TLS, strips any cached browser `Authorization` header, and proxies `location /` over plain HTTP to `127.0.0.1:8088`.
- **App precedence:** installed app paths (`/panel/`, `/sonarr/`, `/rutorrent/`, `/sftpgo/`, …) always win over `~/website`.
- **Persistence:** `sbox remove website` switches `/` back to `404` and never deletes `~/website` (even with `--purge`).

## Serving pages

Drop files into `~/website` as the master user (SSH, SCP, rsync, SFTP, or FileZilla — no `sudo` needed):

| URL | File in `~/website` |
|---|---|
| `https://box.example.com/` | `~/website/index.php` or `~/website/index.html` *(a minimal placeholder `index.html` is seeded once if `~/website` is empty; delete it to return `404` on `/` — it will not come back on restarts)* |
| `https://box.example.com/mypage` | redirects to `/mypage/` → `~/website/mypage/index.php` or `index.html` |
| `https://box.example.com/page.html` | `~/website/page.html` |
| Sub-folder without an index file | `404` (no directory listing) |
| Dotfiles / dotdirs (`.git/`, `.env`, `.htaccess`) | `404` (only `/.well-known/` is allowed) |

```bash
# Quick PHP test
mkdir -p ~/website/hello
printf '<?php echo "Hello from PHP " . PHP_VERSION; ?>\n' > ~/website/hello/index.php
```

Open `https://<host>/hello/` to verify PHP execution.

## Directory listings (`browsing.conf`)

Folders without an index file return `404` by default. To turn on clickable directory listings for specific folders inside `~/website`, edit **`~/docker/website/nginx/browsing.conf`** (seeded once with commented examples, never overwritten by updates, and included automatically by `default.conf`):

```nginx
# One folder (~/website/tools/ -> https://<host>/tools/)
location /tools/ {
    autoindex on;
    autoindex_exact_size off;  # human sizes (12K, 3M)
    autoindex_localtime on;    # container timezone
}

# Or several folders in one block
location ~ ^/(?:tools|downloads)/ {
    autoindex on;
    autoindex_exact_size off;
    autoindex_localtime on;
}
```

Validate and reload nginx inside the container (instant, no container restart needed):

```bash
docker exec website nginx -t && docker exec website nginx -s reload
```

Hidden files (`.env`, `.git/`, …) remain blocked (`404`) even inside listed folders.

## Customizing container nginx / PHP

The container's main site config is seeded once at `~/docker/website/nginx/site-confs/default.conf` (`src/docker/seed/website/default.conf`) and owned by you afterwards. Edit it for custom rewrites, or edit `~/docker/website/php/www2.conf` for PHP settings, then restart:

```bash
cd ~/docker && docker compose restart website
```

### Protecting a sub-folder behind the web login

To put a path in `~/website` (e.g. `/private/`) behind host nginx's master web login, add a `my-*.conf` location file on the host (sbox-pack never removes `my-*.conf` files):

```bash
sudo tee /etc/nginx/apps/my-private.conf >/dev/null <<'NGINX'
# Authenticated: yes, master web login (proxied to website container)
location /private/ {
    include snippets/auth.conf;
    include snippets/proxy.conf;
    proxy_pass http://127.0.0.1:8088;
}
NGINX
sudo nginx -t && sudo systemctl reload nginx
```

## Hosting a second domain

To serve a separate domain (e.g. `www.example.com`) alongside your apps without exposing apps on that domain:

1. Point `www.example.com` A/AAAA records to the server.
2. Issue a certificate using sbox-pack's ACME webroot and run the deploy hook once:
   ```bash
   sudo certbot certonly --webroot -w /var/www/acme --key-type ecdsa \
     -d www.example.com --cert-name www.example.com
   sudo RENEWED_LINEAGE=/etc/letsencrypt/live/www.example.com RENEWED_DOMAINS=www.example.com \
     /etc/letsencrypt/renewal-hooks/deploy/sbox-deploy
   ```
3. Add a dedicated host nginx site (sbox-pack ignores extra files in `sites-available/`) proxying to your `website` container (or a separate container):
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

       location / {
           include snippets/proxy.conf;
           proxy_set_header Authorization "";
           proxy_pass http://127.0.0.1:8088;
       }
   }
   NGINX
   sudo ln -s ../sites-available/www.example.com.conf /etc/nginx/sites-enabled/
   sudo nginx -t && sudo systemctl reload nginx
   ```

To remove the domain later, unlink it from `sites-enabled/`, reload nginx, and run `sudo certbot delete --cert-name www.example.com && sudo rm -r /etc/nginx/ssl/www.example.com`.

## Security notes

- Everything in `~/website` is **public** unless protected by a host `auth.conf` location. Do not put backups, keys, or `.env` files there.
- fail2ban (`nginx-sbox-probe`) continues to ban scanners probing nonexistent `.php`, `.env`, `.git/`, or `wp-login.php` paths (`404`/`403`), while valid PHP pages returning `200` pass normally.
