#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# tests/estate-gate-table.sh: scripts/check-estate-gate-table.sh and the
# shipped A3 check table (profiles/estate-gate/estate-gate_praxis.deed).
#
#   * the shipped table passes `table` against the pinned capability terms
#     and the catalogue;
#   * ten mutant tables, one per rule, each FAIL (or exit 2), and each mutant
#     is confirmed to differ from the valid table;
#   * `required` gives the exact required set for two fixture repositories:
#     declared, detected, declared+detected and baseline, with drift reported.
#
# Needs bun and standards' deed parser. STANDARDS_DIR names a standards
# checkout; when unset, standards is cloned at STANDARDS_PIN. A missing tool
# is exit 2 (not run), never a pass.
# The mutant substitutions below are perl: $1 there is a back-reference,
# not a shell expansion, so the single quotes are intended.
# shellcheck disable=SC2016
set -euo pipefail

HERE="$(cd "$(dirname "$0")/.." && pwd)"
CHECK="$HERE/scripts/check-estate-gate-table.sh"
TABLE="$HERE/profiles/estate-gate/estate-gate_praxis.deed"
STANDARDS_PIN="209320ab9c16f56893bc713fb4df29c2131d183e"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

command -v bun >/dev/null 2>&1 || { echo "estate-gate-table: not_run: bun is not installed" >&2; exit 2; }
if [[ -z "${STANDARDS_DIR:-}" ]]; then
  git init -q "$WORK/standards"
  git -C "$WORK/standards" fetch -q --depth 1 https://github.com/metadatastician/standards "$STANDARDS_PIN" \
    || { echo "estate-gate-table: not_run: cannot fetch standards at $STANDARDS_PIN" >&2; exit 2; }
  git -C "$WORK/standards" checkout -q FETCH_HEAD
  STANDARDS_DIR="$WORK/standards"
fi
export STANDARDS_DIR
GATES="$STANDARDS_DIR/.machine_readable/template-capability-gates.toml"
[[ -f "$GATES" ]] || { echo "estate-gate-table: not_run: no $GATES" >&2; exit 2; }
CAPS="$WORK/caps.txt"
# The `known = [...]` array may wrap onto a second line.
awk '/^known *=/{on=1} on{print} on && /\]/{exit}' "$GATES" | grep -oE '"[a-z0-9-]+"' | tr -d '"' > "$CAPS"
[[ -s "$CAPS" ]] || { echo "estate-gate-table: not_run: no capability terms read from $GATES" >&2; exit 2; }
CAT="$HERE/catalogue/capabilities.json"

pass=0; fail=0
ok() { local name=$1; pass=$((pass+1)); printf "ok   %s\n" "$name"; }
no() { local name=$1 detail=${2:-}; fail=$((fail+1)); printf "FAIL %s\n" "$name"; if [[ -n "$detail" ]]; then printf "     %s\n" "$detail"; fi; }

# 1. The shipped table passes.
if out="$(bash "$CHECK" table "$TABLE" "$CAPS" "$CAT" 2>&1)"; then ok "the shipped table passes"
else no "the shipped table passes" "$(tr '\n' ' ' <<<"$out" | cut -c1-300)"; fi
if grep -q "^REPORT G22 no-home zig-ci$" <<<"$out"; then ok "a check with no catalogue home is reported (G22)"
else no "a check with no catalogue home is reported (G22)"; fi

# 2. Mutants: each must change the table and be refused.
mutant() { # name perl-substitution
  local name=$1 sub=$2 m="$WORK/m.deed"
  perl -0pe "$sub" "$TABLE" > "$m"
  if cmp -s "$TABLE" "$m"; then no "mutant $name" "the substitution did not change the table"; return; fi
  if bash "$CHECK" table "$m" "$CAPS" "$CAT" >/dev/null 2>&1; then no "mutant $name" "accepted"
  else ok "mutant $name is refused"; fi
}
mutant "G20 two (checks) clauses"   's/\)\)\)\s*\z/))\n  (checks (check :id "x" :when baseline :obligation advisory :runs-on github :rule "check\/x")))\n/'
mutant "G20 wrong head"             's/\(praxis-deed/(estate-deed/'
mutant "G21 unknown capability"     's/:when zig /:when zigzag /'
mutant "G23 duplicate (:id, :when)" 's/:id "codeql"/:id "secret-scan"/; s/"check\/codeql"/"check\/secret-scan"/'
mutant "G24 github row with timeout" 's/(:id "codeql" :when baseline :obligation advisory :runs-on github)/$1 :timeout 60/'
mutant "G26 rule not check/<id>"    's/"check\/agda"/"check\/agda2"/'
mutant "bad obligation"             's/(:id "agda" :when agda :obligation) required/$1 optional/'
mutant "bad runs-on"                's/(:id "agda" :when agda :obligation required :runs-on) github/$1 cloud/'
mutant "unknown field"              's/(:id "codeql")/$1 :owner "x"/'
mutant "baseline with detect"       's/(:id "codeql" :when baseline :obligation advisory :runs-on github)/$1 :detect ("x")/'

# 3. required: two fixture repositories.
mkrepo() { # dir capabilities-list files...
  local d=$1 caps=$2; shift 2
  mkdir -p "$d"; git -C "$d" init -q
  cat > "$d/fx_chora.deed" <<EOF
;; SPDX-License-Identifier: MPL-2.0
(repo-deed :schema-version "1.0.0" :canonical-name "fx" :repo-uuid #uuid"00000000-0000-8000-8000-000000000701" :beholding-chora #uuid"00000000-0000-8000-8000-0000000000e5"
  (identity :primary-forge github :owner "o")
  (rsr-profile :version "1.0.0" :capabilities ($caps)))
EOF
  for f in "$@"; do mkdir -p "$d/$(dirname "$f")"; : > "$d/$f"; done
  git -C "$d" add -A
}
expect() { # name dir expected-text
  local got
  got="$(bash "$CHECK" required "$TABLE" "$2/fx_chora.deed" "$2" 2>&1)" || { no "$1" "exit $?: $got"; return; }
  if [[ "$got" = "$3" ]]; then ok "$1"; else no "$1" "got: $(tr '\n' '|' <<<"$got")"; fi
}
# A: declares zig (no build.zig where :detect looks) and idris2; carries an
# undeclared .agda deep in the tree and an .ipkg.
mkrepo "$WORK/a" '"zig" "idris2" "bash"' src/ffi/deep/build.zig verification/P.agda abi.ipkg
expect "declared, detected, both, and drift" "$WORK/a" "required governance baseline baseline
required secret-scan baseline baseline
required hypatia-scan baseline baseline
required contractiles baseline baseline
required agda agda detected
required idris2-abi idris2 declared+detected
required zig-ci zig declared
drift detected-not-declared agda"
# B: declares nothing that carries a check; a root build.zig is detected.
mkrepo "$WORK/b" '"bash"' build.zig README.adoc
expect "a detected capability is required whatever is declared (G4)" "$WORK/b" "required governance baseline baseline
required secret-scan baseline baseline
required hypatia-scan baseline baseline
required contractiles baseline baseline
required zig-ci zig detected
drift detected-not-declared zig"
# C: a file untracked by git is not evidence; and a glob's "." is literal, so
# a tracked "buildXzig" is not "build.zig" (an unescaped "." would match it).
mkrepo "$WORK/c" '"bash"' README.adoc buildXzig
: > "$WORK/c/stray.agda"
expect "an untracked file is not detected" "$WORK/c" "required governance baseline baseline
required secret-scan baseline baseline
required hypatia-scan baseline baseline
required contractiles baseline baseline"
# D: an invalid repo deed is exit 2, never an empty required set.
mkdir -p "$WORK/d"; git -C "$WORK/d" init -q; echo 'key = "toml"' > "$WORK/d/fx_chora.deed"
if bash "$CHECK" required "$TABLE" "$WORK/d/fx_chora.deed" "$WORK/d" >/dev/null 2>&1; then
  no "an unreadable repo deed fails closed"
else
  rc=$?
  if [[ "$rc" -eq 2 ]]; then ok "an unreadable repo deed fails closed (exit 2)"; else no "an unreadable repo deed fails closed" "exit $rc"; fi
fi

printf '\nestate-gate-table: %d passed, %d failed\n' "$pass" "$fail"
[[ "$fail" -eq 0 ]]
