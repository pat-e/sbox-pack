# OpenSpeedTest at /speedtest/

The `openspeedtest` app serves [OpenSpeedTest](https://github.com/openspeedtest/Speed-Test)
as static files from `/srv/openspeedtest`. nginx does all the work; no
container, no PHP. The page is public (no basic auth) and rate-limited.

## The pin

Upstream publishes no releases or tags, so `scripts/install/openspeedtest.sh`
pins a commit and the SHA-256 of GitHub's archive of that commit:

```
OST_COMMIT=<40-hex commit>
OST_SHA256=<sha256 of https://codeload.github.com/openspeedtest/Speed-Test/tar.gz/<commit>>
```

To move it: pick the commit on GitHub, then

```
curl -fsSL -o st.tar.gz https://codeload.github.com/openspeedtest/Speed-Test/tar.gz/<commit>
sha256sum st.tar.gz
```

and put both values into the script in a pull request. A re-run of
`sudo sbox install openspeedtest --reinstall` installs it (the tree carries
`.sbox-commit`, so an unchanged pin is not downloaded again).

## nginx

| File | What |
|---|---|
| `nginx/apps/speedtest.conf` | `^~ /speedtest/`: the page and its assets; `limit_req` 10 r/s per address, burst 60 |
| `nginx/apps/speedtest-download.conf` | `= /speedtest/downloading`: the 30 MB test file; at most 12 connections per address, no request limit |
| `nginx/apps/speedtest-upload.conf` | `= /speedtest/upload`: proxied to an HTTP/1.1 server on `/run/nginx-sbox-speedtest.sock`; 12 connections per address |
| `nginx/apps/speedtest-redirect.conf` | `= /speedtest` → `/speedtest/` |
| `nginx/snippets/speedtest.conf` | no caching, no gzip, no access log, `client_max_body_size 35m` |
| `nginx/conf.d/sbox-speedtest.conf` | the rate-limit zones and the upload server |

**Upload over HTTP/2.** The 443 server speaks HTTP/2, and over HTTP/2 nginx
answers a POST to a static file after the first 64 KB: the test would show
absurd upload speeds. The upload location therefore proxies to a small
HTTP/1.1 server, **with request buffering on** (nginx's default): nginx reads
the whole body from the browser before it passes the request on. Measured on
Debian 13's nginx with a 30 MB upload throttled to 5 MB/s: with buffering
6.0 s (correct), without buffering 0.01 s after 64 KB (wrong). OpenSpeedTest's
own nginx example does the same (it does not turn buffering off).

**Abuse.** Rejected requests answer 429 and appear in nginx's error.log as
"limiting requests"; fail2ban's `nginx-limit-req` jail bans an address that
keeps hitting the limit.

Not built: the brief's fallback container (`openspeedtest/latest` on
127.0.0.1:3000). The static setup needs no container.
