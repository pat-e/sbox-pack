# Development, Mirrors, and Releases

## Repository layout

```
sbox-pack/
├── README.md        concise overview and install command
├── LICENSE          MIT
├── install.sh       stage-1 installer (main picks the newest release tag)
├── docs/            user and reference documentation (index: docs/README.md)
└── src/             runtime payload installed to /opt/sbox-pack
    ├── scripts/         sbox CLI, per-app install/remove/update scripts, migrations, lib/ (common.sh + topic libraries), tests
    ├── dashboard/       Python dashboard server, UI, login form, sample data, unit tests
    ├── docker/          Compose fragments (compose.d/), seeds, daemon.json, .env.example
    ├── nginx/           site config, snippets, conf.d maps/zones, per-app locations
    ├── nftables/, fail2ban/, vsftpd/, ssh/, wireguard/, letsencrypt/, mdadm/, systemd/, sysctl/, udev/, vnstat/
    └── bootstrap/, cli-tools/, health/, rclone/, speedtest/
```

### Why `src/` is flattened in release tags

On `main`, the runtime files live under `src/` to keep the repository root clean. When cutting a release tag, `src/scripts/release.sh` moves `src/*` to the top level of the detached release commit so `/opt/sbox-pack/<path>` matches the release tree directly (and keeps `sbox update` compatible with older releases). `install.sh --local` copies a working checkout the same way.

## Running checks

```bash
src/scripts/check.sh                     # bash -n, shellcheck -x, Python unit tests, compose/registry/ssh/firewall/release/container dry-runs, secret & private-data scans
SBOX_CHECK_FULL=1 src/scripts/check.sh   # adds a real non-interactive container install, git update tests, and real-image app login tests
```

The scans verify that no secrets (keys, password hashes, tokens) and no entries from the gitignored `private/scan-patterns.txt` appear in any tracked or untracked public file.

To test the dashboard locally with sample data:

```bash
python3 src/dashboard/sbox_dash.py --config src/dashboard/config.example.toml --sample-data src/dashboard/sample-data
```

Open `http://127.0.0.1:8333/panel/`.

## Cutting a release

```bash
src/scripts/release.sh v0.1.37    # runs check.sh, builds detached release commit + annotated tag
git push origin v0.1.37
```

`release.sh` requires a clean working tree, creates `VERSION`, `REPOSITORY`, and `SHA256SUMS`, pins the tag and `SHA256SUMS` hash into the release commit's `install.sh`, verifies the exported tag with `install.sh`'s own checks, and leaves `main` unpinned. Tags are never moved — fixes ship as a new tag.

### How `install.sh` verification works

The top of `install.sh` carries three values (kept unpinned on `main`, filled in by `release.sh` on tags):

```bash
SBOX_REPO_URL="https://github.com/pat-e/sbox-pack.git"
SBOX_REF_PINNED="__SBOX_REF__"
SBOX_SUMS_PINNED="__SBOX_SHA256SUMS__"
```

*(Keep the pin lines free of inline comments — older releases' `sbox update` parses them with an exact pattern.)*

- `SHA256SUMS` hashes every file in the release except `install.sh` and `SHA256SUMS` itself. `install.sh` pins the hash of `SHA256SUMS`, giving an acyclic chain: `install.sh` → `SHA256SUMS` → all release files.
- `REPOSITORY` records `SBOX_REPO_URL` at release time as a fallback for servers whose `/etc/sbox-pack/sbox.conf` does not yet contain `SBOX_GIT_URL`.
- Install and update use only `git ls-remote`, `git fetch` of the single tag into `/var/cache/sbox-pack/git`, and `git archive` into `/var/cache/sbox-pack/releases/<tag>`. The export is accepted only if it has no symlinks or submodules, `SHA256SUMS` matches the pin, every file matches `SHA256SUMS`, and no extra files exist (`export_checked_tree` in `install.sh`, `sbox_release_tree` in `common.sh`).

Fresh installs are anchored to the downloaded `install.sh`; `sbox update` trusts the configured HTTPS git remote (signed tags are not enforced yet).

## Using another git server or forking

sbox-pack installs and updates using standard `git` over HTTPS — no GitHub API, raw URLs, or release archives are required. Any git host (Forgejo, Gitea, GitLab, GitHub, or a bare HTTPS repo) works.

### Mirroring an existing release

- **Fresh install:** edit `SBOX_REPO_URL` at the top of `install.sh` (or export `SBOX_REPO_URL=...` for a single run). Leave the pins intact so checksums are still verified against the release.
- **Installed servers:** update `SBOX_GIT_URL=...` in `/etc/sbox-pack/sbox.conf` for future `sbox update` runs.
- **Push tags:** mirrors must include release tags (`git push --mirror` or `git push <remote> --tags`).

If the remote is unreachable or fails checksum verification, the installer and `sbox update` abort without modifying the server and never fall back to another host.

### Forking and cutting your own releases

1. Push your fork to your git server.
2. Cut your first release with `--repo-url`:
   ```bash
   src/scripts/release.sh --repo-url https://git.example.com/you/sbox-pack.git v1.0.0
   ```
   This commits `SBOX_REPO_URL` into `install.sh` on your branch once (subsequent `release.sh <tag>` runs keep it), then builds the tagged release commit.
3. Push the branch and tag:
   ```bash
   git push origin main v1.0.0
   ```
