# Development: how the repository is laid out, tested and released

## Layout

```
sbox-pack/
├── README.md        short overview (start here)
├── LICENSE          MIT
├── install.sh       the installer; https://raw.githubusercontent.com/pat-e/sbox-pack/main/install.sh points here
├── docs/            documentation (index: docs/README.md)
└── src/             the program: everything a server gets in /opt/sbox-pack
    ├── scripts/         the sbox command, install/remove/update scripts per app, migrations, the shared library, tests
    ├── dashboard/       the dashboard (Python server, one HTML page, sample data)
    ├── docker/          Compose fragments (one per app), daemon.json, .env.example
    ├── nginx/           the site, snippets and one location file per app
    ├── nftables/, fail2ban/, vsftpd/, ssh/, wireguard/, letsencrypt/, mdadm/, systemd/, ...
    └── bootstrap/, cli-tools/, rclone/, speedtest/
```

### Why src/ is not in a release

On `main` the program lives in `src/`. A release tag has it **at the top** instead
(`scripts/…`, `nginx/…`), next to `install.sh`: `src/scripts/release.sh` moves
`src/*` up in the release commit. That is the layout every release has had, and
what `install.sh`, `sbox update` (also the copy on servers installed with an
older release) and `/opt/sbox-pack` read. So `src/<path>` in the repository is
`/opt/sbox-pack/<path>` on a server, and the repository's layout can change
without breaking any installed server.

`install.sh --local` (a test install from a checkout) copies the same way:
`src/<path>` becomes `/opt/sbox-pack/<path>`.

## Checks

```bash
src/scripts/check.sh                     # shellcheck, unit tests, registry, release, container dry runs, scans
SBOX_CHECK_FULL=1 src/scripts/check.sh   # + a real install, sbox update between two scratch releases, the apps' logins
```

Every pull request runs the full check first. The scans make sure no secret and
no private name (patterns in the git-ignored `private/scan-patterns.txt`) is in a
public file.

The dashboard runs locally with fake data:

```bash
python3 src/dashboard/sbox_dash.py --config src/dashboard/config.example.toml --sample-data src/dashboard/sample-data
```

then open http://127.0.0.1:8333/panel/.

## Releases

```bash
src/scripts/release.sh v0.1.0       # release commit on a detached HEAD + annotated tag (runs the check first)
git push origin v0.1.0
```

The release commit adds `VERSION` and `SHA256SUMS` and pins `install.sh` to the
tag and to the hash of `SHA256SUMS`; `main` keeps the placeholders. Tags are
never moved: a fix is a new release.
