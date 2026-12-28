#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# Usage: independent-check-clone.sh OUT CLONE - anonymous clone of the public repository named in
# OUT/change.json, with exactly the two commits to compare. No token is used or stored.
set -euo pipefail
[[ $# == 2 && -f $1/change.json ]] || { echo 'usage: independent-check-clone.sh OUT CLONE' >&2; exit 2; }
IFS=$'\t' read -r repo base head < <(jq -er '[.repo, .base, .head] | @tsv' "$1/change.json")
[[ $repo =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ && $base =~ ^[0-9a-f]{40}$ && $head =~ ^[0-9a-f]{40}$ ]] || { echo 'change.json is malformed' >&2; exit 2; }
git init --quiet "$2"
git -C "$2" remote add origin "https://github.com/$repo"
git -C "$2" fetch --quiet --depth 1 origin "$base" "$head"
