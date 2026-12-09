# OpenSpeedTest (`/speedtest/`)

The `openspeedtest` app serves [OpenSpeedTest](https://github.com/openspeedtest/Speed-Test) as static files from `/srv/openspeedtest` directly through nginx — no container or PHP required. The endpoint is public (no basic auth) and rate/connection-limited.

## Version pin

Because upstream does not publish releases or tags, `scripts/install/openspeedtest.sh` pins a commit hash and the SHA-256 of GitHub's tarball archive:

```bash
OST_COMMIT=<40-hex commit>
OST_SHA256=<sha256 of https://codeload.github.com/openspeedtest/Speed-Test/tar.gz/<commit>>
```

To bump the pin:

```bash
curl -fsSL -o st.tar.gz https://codeload.github.com/openspeedtest/Speed-Test/tar.gz/<commit>
sha256sum st.tar.gz
```

Update both values in `src/scripts/install/openspeedtest.sh` and reinstall with `sudo sbox install openspeedtest --reinstall` (`.sbox-commit` skips re-downloading when the commit hasn't changed).

## nginx configuration

| File | Purpose |
|---|---|
| `nginx/apps/speedtest.conf` | `^~ /speedtest/`: page and assets (`limit_req` 10 req/s, burst 60 per IP) |
| `nginx/apps/speedtest-download.conf` | `= /speedtest/downloading`: 30 MB payload (`limit_conn` 12 per IP) |
| `nginx/apps/speedtest-upload.conf` | `= /speedtest/upload`: proxied to local HTTP/1.1 sink `/run/nginx-sbox-speedtest.sock` (`limit_conn` 12 per IP) |
| `nginx/apps/speedtest-redirect.conf` | `= /speedtest` → `/speedtest/` |
| `nginx/snippets/speedtest.conf` | Disables caching, gzip, and access log; sets `client_max_body_size 35m` |
| `nginx/conf.d/sbox-speedtest.conf` | Rate/connection-limit zones and local upload sink server |

### Why upload proxies through HTTP/1.1

Over HTTP/2, nginx responds to a `POST` against a static file after reading only the first 64 KB, causing wildly inflated upload numbers. Proxying `/speedtest/upload` to a tiny local HTTP/1.1 server with nginx's default request buffering enabled forces nginx to receive the entire request body before answering, producing accurate upload measurements.

Requests exceeding the rate limit receive `429` and are caught by fail2ban's `nginx-limit-req` jail.
