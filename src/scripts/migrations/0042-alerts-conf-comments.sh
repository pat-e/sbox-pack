#!/usr/bin/env bash
# 0042-alerts-conf-comments.sh — updates the shipped defaults comment block in
# /etc/sbox-pack/alerts.conf so DISK_WARN_FREE (10%, WARNING) and
# DISK_CRITICAL_FREE (5%, CRITICAL) are immediately clear at a glance.
#
# Replaces only the exact two-line fallback comment shipped by earlier releases
# and never touches the user's configured DISK_WARN_FREE / DISK_CRITICAL_FREE
# values or any custom file that no longer contains that comment. Idempotent.

set -Eeuo pipefail

SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"

sbox_marker_installed base || exit 0

dst="${SBOX_ALERTS_CONF:-/etc/sbox-pack/alerts.conf}"
[[ -f "${dst}" ]] || exit 0

changed=$(python3 - "${dst}" "$(sbox_dry_run && printf 1 || printf 0)" <<'PYEOF'
import os
import sys
import tempfile
from pathlib import Path

path = Path(sys.argv[1])
dry_run = sys.argv[2] == "1"

old_block = (
    "# A value sbox-health cannot read raises its own warning on the dashboard,\n"
    "# and the default (10% and 5%) is used until it is fixed.\n"
)
new_block = (
    "# A value sbox-health cannot read raises its own warning on the dashboard,\n"
    "# and the defaults (DISK_WARN_FREE=10%, DISK_CRITICAL_FREE=5%) are used\n"
    "# until it is fixed.\n"
    "#\n"
    "# Defaults:\n"
    "#   DISK_WARN_FREE=10%       WARNING  (yellow bar)\n"
    "#   DISK_CRITICAL_FREE=5%    CRITICAL (red bar)\n"
)

text = path.read_text()
if old_block not in text:
    print("no")
    sys.exit(0)

if not dry_run:
    updated = text.replace(old_block, new_block, 1)
    fd, tmp = tempfile.mkstemp(prefix=".alerts.conf.", dir=path.parent)
    try:
        with os.fdopen(fd, "w") as handle:
            handle.write(updated)
        os.chmod(tmp, 0o644)
        os.replace(tmp, path)
    except BaseException:
        Path(tmp).unlink(missing_ok=True)
        raise

print("yes")
PYEOF
)

if [[ "${changed}" == yes ]]; then
  if sbox_dry_run; then
    log "Would update the defaults comment in ${dst} (keeping configured values)."
  else
    log "Updated the defaults comment in ${dst} (your configured values are unchanged)."
  fi
fi
