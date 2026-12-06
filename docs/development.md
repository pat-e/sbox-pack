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
SBOX_CHECK_FULL=1 src/scripts/check.sh   # + a real install; install and sbox update with git (scratch releases, v0.1.33, another git server over HTTPS, a fork, tampered mirrors); the apps' logins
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

The release commit adds `VERSION`, `REPOSITORY` and `SHA256SUMS` and pins
`install.sh` to the tag and to the hash of `SHA256SUMS`; `main` keeps the
placeholders. Tags are never moved: a fix is a new release.

### How install.sh is pinned

The top of `install.sh` holds three values:

```bash
SBOX_REPO_URL="https://github.com/pat-e/sbox-pack.git"   # any git server works
SBOX_REF_PINNED="__SBOX_REF__"            # release.sh: the tag, e.g. "v1.0.0"
SBOX_SUMS_PINNED="__SBOX_SHA256SUMS__"    # release.sh: sha256 of that tag's SHA256SUMS
```

(The real pin lines carry no comment: older releases' `sbox update` reads them
with an exact pattern.)

- `SHA256SUMS` lists every file of the release **except `install.sh`** (and
  itself). `install.sh` carries the hash of `SHA256SUMS`, so it cannot be
  listed there; the chain is `install.sh` → `SHA256SUMS` → every other file,
  with no circle.
- `REPOSITORY` holds `SBOX_REPO_URL` as it was at release time. It is listed in
  `SHA256SUMS`, and `sbox_git_url` falls back to it on a server whose
  `sbox.conf` has no `SBOX_GIT_URL` line yet (migration 0027 writes the line).
- `release.sh` refuses to run on a dirty tree, verifies the result with
  `install.sh`'s own functions, and leaves `main` unpinned.

Install and update use only `git ls-remote` and `git fetch` of one tag (shallow;
a dumb HTTP server gets a full fetch of the tag), into
`/var/cache/sbox-pack/git`, then `git archive` into
`/var/cache/sbox-pack/releases/<tag>`. The export is used only when the tag
has no links or submodules, `SHA256SUMS` matches the pin, every file matches
`SHA256SUMS` and nothing unlisted is in the tree (`export_checked_tree` in
`install.sh`, `sbox_release_tree` in `common.sh`; `test-release.sh` checks
both against a tampered mirror).

What the pins protect: a fresh install is anchored to the `install.sh` the
user downloaded. `sbox update` is anchored to the configured git server (over
HTTPS): a release whose files, `SHA256SUMS` and `install.sh` were all replaced
consistently looks like a real new release. Signed tags would close that; they
are not used yet.

### Forking or moving to another git server

```bash
src/scripts/release.sh --repo-url https://git.example.com/you/sbox-pack.git v1.0.0
git push origin main v1.0.0
```

`--repo-url` sets `SBOX_REPO_URL` in `install.sh` and commits it on the current
branch (once; afterwards a plain `release.sh <tag>` keeps it). Nothing else in
the scripts names a server. The README's "Using another git server" section
covers servers that are already installed (`SBOX_GIT_URL` in `sbox.conf`).
