# Migrations

A migration changes the configuration of servers that run an **older**
sbox-pack release, for example a renamed setting or a moved file, so that an
update brings them in line with a fresh install of the new release.

- File name: `NNNN-<topic>.sh` (four digits, run in that order), e.g.
  `0001-dashboard-config.sh`.
- `sudo sbox update` runs, as root and from the new release's tree, every
  migration that the previously installed release did not have (its
  `SHA256SUMS` does not list the file). A fresh install never runs the
  migrations that came with it or before it: its files are already new.
- Each runs once; a marker in `/var/lib/sbox-pack/migrations/<file>` keeps a
  retried update from running it twice. Still write it idempotent.
- Source the library like every other script:
  `source "${SBOX_ROOT:-/opt/sbox-pack}/scripts/lib/common.sh"`.
- A failing migration stops the update with its message; the next
  `sudo sbox update` retries it.
