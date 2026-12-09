# Documentation

Start with the root [README](../README.md) for the quick overview and install command.

## Guides

| Document | Covers |
|---|---|
| [guide.md](guide.md) | Requirements, installer flow, master user & SSO, `sbox` CLI, updates & rollbacks, dashboard, editing configs, security notes |
| [../src/docker/README.md](../src/docker/README.md) | Docker Engine setup, `docker` group caveat, `~/docker` Compose project, pinning versions, per-app defaults, restoring update backups |
| [website.md](website.md) | Optional isolated `website` Docker container (nginx + PHP + SQLite) serving `~/website` at `/`, custom container configs, second domains |
| [apps/filebrowser.md](apps/filebrowser.md) | FileBrowser Quantum auth split, public read-only share links, direct links for media players, migrating from original FileBrowser |
| [apps/wireguard.md](apps/wireguard.md) | WireGuard exit node, peer management, client configs & QR codes, nftables forwarding, importing an existing setup |

## Reference

| Document | Covers |
|---|---|
| [apps/nginx.md](apps/nginx.md) | App locations (`/sonarr/`, `/panel/`, …) and basic-auth exceptions |
| [apps/ports.md](apps/ports.md) | Public ports opened by nftables or published by Docker |
| [apps/network.md](apps/network.md) | Docker network isolation between container groups |
| [../src/speedtest/README.md](../src/speedtest/README.md) | OpenSpeedTest commit pin, nginx locations, HTTP/2 upload handling |

## Development

| Document | Covers |
|---|---|
| [development.md](development.md) | Repo layout (`src/` vs release tags), checks, local dashboard testing, mirroring/forking, cutting releases |
| [../src/scripts/migrations/README.md](../src/scripts/migrations/README.md) | Writing and running config migrations between releases |
