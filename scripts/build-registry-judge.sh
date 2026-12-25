#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# build-registry-judge.sh OUT
#
# Builds the declared-check judge from the generated C this repository ships
# (dist/registry-judge/registry-judge.c) and the Idris2 RefC runtime vendored
# for the lock verdict (dist/proven-lock/runtime/; its provenance and licence
# are described there). No Idris2 and no network access is needed.
#
# Trusted base of the resulting binary: the reader in src/Assurance/Needs.idr
# and the IO in src/Assurance/RegistryMain.idr (no theorem covers them); string
# equality; the Idris2 compiler that generated the C; the RefC runtime; gcc and
# libgmp. What is proved is Assurance.Registry and Assurance.Verdict.
#
# Exit: 0 built; 2 NOT RUN. A build that cannot finish is never a verdict.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
notrun() { printf 'build-registry-judge: %s; NOT RUN\n' "$1" >&2; exit 2; }

out=${1:-}
[[ -n $out && $# -eq 1 ]] || notrun "usage: build-registry-judge.sh OUT"

src=$here/dist/registry-judge/registry-judge.c
refc=$here/dist/proven-lock/runtime/refc cdir=$here/dist/proven-lock/runtime/c
[[ -f $src ]] || notrun "generated C missing: $src"
compgen -G "$refc/*.c" >/dev/null && compgen -G "$cdir/*.c" >/dev/null ||
  notrun "vendored runtime sources missing under $here/dist/proven-lock/runtime"
command -v gcc >/dev/null || notrun "gcc is not installed"
printf '#include <gmp.h>\n' | gcc -x c -fsyntax-only - 2>/dev/null ||
  notrun "gmp.h not found (install libgmp-dev)"

gcc -O2 -w -I"$refc" -I"$cdir" -o "$out" "$src" "$refc"/*.c "$cdir"/*.c -lgmp -lm ||
  notrun "compile failed"
echo "built $out from $(sha256sum "$src" | cut -c1-16) with the vendored RefC runtime"
