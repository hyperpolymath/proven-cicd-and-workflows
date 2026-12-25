#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# Tests for scripts/check-gate-name.sh: the fixtures, the parsing edges, and this repository's own callers.
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
LINT="$ROOT/scripts/check-gate-name.sh"
FX="$ROOT/tests/fixtures/gate-name"
WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT
PASS=0 FAIL=0
expect() { # <label> <exit code> <variant count, or - for none reported> PATH...
  local label=$1 rc=$2 n=$3 out got; shift 3
  out=$(bash "$LINT" "$@" 2>&1); got=$?
  if [[ $got == "$rc" ]] && { [[ $n == - ]] || grep -q "variants found: $n\$" <<<"$out"; }; then
    printf '  ok   %s\n' "$label"; PASS=$((PASS + 1))
  else
    printf '  FAIL %s: exit %s, expected %s/%s -- %s\n' "$label" "$got" "$rc" "$n" "$out"; FAIL=$((FAIL + 1))
  fi
}
put() { printf '%b' "$2" > "$WORK/$1"; }

expect 'the canonical caller and a non-gate context pass' 0 0 "$FX/valid-caller.yml"
expect 'the unspaced name is rejected' 1 1 "$FX/invalid-unspaced.yml"
expect 'half-spaced, lower case and hyphenated are each rejected' 1 3 "$FX/invalid-variants.yml"
expect 'a ruleset with one bad required context' 1 1 "$FX/invalid-ruleset.json"
expect 'a directory is searched and counted' 1 5 "$FX"
put a.yml 'context: CI/gate\n';                    expect 'a bare value' 1 1 "$WORK/a.yml"
put a.yml 'context: CI/gate';                      expect 'no final newline' 1 1 "$WORK/a.yml"
put a.yml 'context: "CI/gate"\r\n';                expect 'CRLF line ending' 1 1 "$WORK/a.yml"
put a.yml 'context: CI / gate\n';                  expect 'a bare spaced value reads as "CI", which is not gate-like' 0 0 "$WORK/a.yml"
# shellcheck disable=SC2016  # literal workflow expression
put a.yml 'context: ${{ inputs.context }}\n';      expect 'an expression is not a gate name' 0 0 "$WORK/a.yml"
put a.json '{"context":"CI / gate "}';             expect 'JSON: a trailing space is a variant' 1 1 "$WORK/a.json"
put a.json '{"a":[{"b":{"context":"ci/gate"}}]}';  expect 'JSON: nested' 1 1 "$WORK/a.json"
put a.json 'not json\ncontext: CI/gate\n';         expect 'broken JSON falls back to the text scan' 1 1 "$WORK/a.json"
put a.md 'context: CI/gate\n';                     expect 'a file named directly is read whatever its suffix' 1 1 "$WORK/a.md"
mkdir "$WORK/d"; cp "$WORK/a.md" "$WORK/d/";       expect 'a directory skips other suffixes' 0 0 "$WORK/d"
expect 'a missing path fails closed' 2 - "$WORK/nope"
expect 'no argument is a usage error' 2 -
expect "this repository's workflows and templates use only the canonical name" 0 0 "$ROOT/templates" "$ROOT/.github/workflows"

echo "check-gate-name: $PASS passed, $FAIL failed"
((FAIL == 0))
