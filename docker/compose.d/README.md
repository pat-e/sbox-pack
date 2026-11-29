# Compose fragments

One file per Docker app, `<app>.yml`, rendered into
`~/docker/docker-compose.yml` by `scripts/sbox-compose`. Each file is a
compose file with only a `services:` key, holding one service named like the
file, with `profiles: ["<app>"]`. `sbox-compose render` refuses anything
else; `scripts/tests/lint-compose.sh` (run by `check.sh`) adds the security
rules: published ports on `127.0.0.1` (the P2P exceptions carry a
`# public:` comment), no `network_mode: host`, no `privileged`, no Docker
socket. See `docker/README.md`.
