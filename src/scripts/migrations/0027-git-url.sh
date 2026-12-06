#!/usr/bin/env bash
# 0027-git-url.sh — sbox-pack is installed and updated with git only, from
# the repository named by SBOX_GIT_URL in /etc/sbox-pack/sbox.conf. Servers
# installed up to v0.1.33 have no such line: their sbox update used a
# built-in GitHub address. This writes the line once, with the address this
# release was made for (/opt/sbox-pack/REPOSITORY, from install.sh's
# SBOX_REPO_URL), so the conf line is the one place that names the server.
# Moving to another git server later = changing that one line. A line that
# is already there (set by hand) stays as it is.
set -Eeuo pipefail
SBOX_ROOT="${SBOX_ROOT:-/opt/sbox-pack}"
export SBOX_ROOT
# shellcheck source=scripts/lib/common.sh
source "${SBOX_ROOT}/scripts/lib/common.sh"
sbox_git_url_remember
