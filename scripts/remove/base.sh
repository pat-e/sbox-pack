#!/usr/bin/env bash
# remove/base.sh — the base app cannot be removed.
#
# sbox remove already refuses base before it gets here (sbox_remove_app in
# common.sh). This file exists because apps.conf lists a remove script for
# every app; it refuses as well, in case it is ever run by hand.
#
# Exit codes: 1 always (2 for --help misuse is not needed).

set -Eeuo pipefail

case "${1:-}" in
  -h | --help)
    printf '%s\n' "Usage: remove/base.sh   (refuses: base is part of every sbox-pack install)"
    exit 0
    ;;
esac
printf '%s\n' "sbox-pack: base cannot be removed: SSH settings, RAID/SMART alerts and the health timer are part of every install." >&2
exit 1
