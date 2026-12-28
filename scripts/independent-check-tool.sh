#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# Usage: independent-check-tool.sh DIR - puts the pinned release of cargo-mutants in DIR, by checksum.
# The version is the pin in proven/pins/toolchain.tsv. No token is used.
set -euo pipefail
[[ $# == 1 ]] || { echo 'usage: independent-check-tool.sh DIR' >&2; exit 2; }
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
version=$(awk -F'\t' '$1 == "cargo-mutants" { print $2 }' "$root/proven/pins/toolchain.tsv")
[[ $version == 27.1.0 ]] || { echo "no checksum here for cargo-mutants '$version'" >&2; exit 2; }
sum=dfe6dc37d0342c891d2829b5a695aa57c2d0edecef7e7d0399a30cc6e206411e
[[ $(uname -sm) == 'Linux x86_64' ]] || { echo 'no pinned cargo-mutants for this platform' >&2; exit 2; }
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
curl --fail --silent --show-error --location --retry 3 --connect-timeout 10 --max-time 120 --proto '=https' --output "$work/t.tar.gz" \
  "https://github.com/sourcefrog/cargo-mutants/releases/download/v$version/cargo-mutants-x86_64-unknown-linux-gnu.tar.gz"
sha256sum --check --quiet <<< "$sum  $work/t.tar.gz"
tar -xzf "$work/t.tar.gz" -C "$work"
mkdir -p "$1"
install -m 755 "$(find "$work" -type f -name cargo-mutants | head -1)" "$1/cargo-mutants"
"$1/cargo-mutants" mutants --version
