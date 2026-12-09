# Migrations

Migrations update configuration on servers upgrading from an older sbox-pack release so they stay aligned with fresh installs.

- **Naming:** `NNNN-<topic>.sh` (four-digit sequence, executed in sorted order), e.g. `0027-git-url.sh`.
- **When they run:** `sudo sbox update` runs, as root from the new release tree, every migration absent from the previous release's `SHA256SUMS`. Fresh installs never run historical migrations.
- **Idempotency:** each completed migration writes a marker to `/var/lib/sbox-pack/migrations/<file>` so retries skip finished ones, but scripts should still be idempotent.
- **Library:** source `common.sh` like any other script (`source "${SBOX_ROOT:-/opt/sbox-pack}/scripts/lib/common.sh"`).
- **Failures:** a failing migration aborts `sbox update` with its error; the next `sudo sbox update` retries it.
