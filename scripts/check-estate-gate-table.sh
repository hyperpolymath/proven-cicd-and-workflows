#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# check-estate-gate-table.sh: the A3 check table (profiles/estate-gate/
# estate-gate_praxis.deed) and the required set it gives a repository.
#
# Usage:
#   check-estate-gate-table.sh table TABLE CAPABILITIES CATALOGUE
#     Structural tests G20 to G24 and G26 of standards
#     docs/estate-reconciliation/A3-estate-gate.adoc 13.3 (v0.2.14). CAPABILITIES is a
#     file of capability terms, one per line (today: the `known` list of
#     standards .machine_readable/template-capability-gates.toml).
#     CATALOGUE is catalogue/capabilities.json. A check id with no catalogue
#     home is REPORTED (G22), not failed.
#   check-estate-gate-table.sh required TABLE REPO_DEED REPO_ROOT
#     A3 section 6: D = the repo deed's (rsr-profile :capabilities) (owner
#     ruling 2026-12-07; A7 J39), S = capabilities whose :detect globs match a
#     tracked file of REPO_ROOT (git ls-files). Prints one line per required
#     check: `required <id> <when> <why>`, where why is baseline, declared,
#     detected or declared+detected, then `drift detected-not-declared <cap>`
#     for each capability in S and not in D (reported, still required: G4).
#
# Needs: bash, jq, git, bun, and standards' deed parser at
# $STANDARDS_DIR/1-formats/deed/tools/deed_lint.js (--ast-json).
# Exit: 0 pass; 1 a test failed; 2 usage, tool or parse error. Fail-closed.
set -euo pipefail

die() { local msg="$*"; printf "check-estate-gate-table: %s\n" "$msg" >&2; exit 2; }
fail=0
bad() { local msg="$*"; printf "FAIL %s\n" "$msg"; fail=1; }

[[ $# -ge 1 ]] || die "usage: table TABLE CAPABILITIES CATALOGUE | required TABLE REPO_DEED REPO_ROOT"
mode=$1; shift
for t in jq bun git; do command -v "$t" >/dev/null 2>&1 || die "missing tool: $t"; done
LINT="${STANDARDS_DIR:-}/1-formats/deed/tools/deed_lint.js"
if [[ -z "${STANDARDS_DIR:-}" ]] || [[ ! -f "$LINT" ]]; then die "set STANDARDS_DIR to a standards checkout (needs $LINT)"; fi

ast() { local file=$1; bun "$LINT" --ast-json "$file" 2>/dev/null || die "not a valid deed: $file"; }

# Rows of the (checks) clause as JSON objects, one per line.
# A field's value: string/symbol/integer -> scalar; list -> array of scalars.
rows_of() {
  jq -c '
    def val: if .[0] == "list" then [.[1][] | .[1]] else .[1] end;
    [.items[] | select(.[0] == "clause" and .[1] == "checks")] as $cl
    | if ($cl | length) != 1 then error("G20: \($cl | length) (checks) clauses, want exactly 1") else . end
    | $cl[0][2][]
    | if .[0] != "clause" or .[1] != "check" then error("G20: a (checks) member is not (check ...)") else . end
    | [ .[2][] | select(.[0] == "field") | {key: .[1], value: (.[2] | val), kind: .[2][0]} ]
    | {fields: ., obj: (map({(.key): .value}) | add), kinds: (map({(.key): .kind}) | add)}
  '
}

case "$mode" in
table)
  [[ $# -eq 3 ]] || die "usage: table TABLE CAPABILITIES CATALOGUE"
  table=$1; caps=$2; cat=$3
  if [[ ! -f "$caps" ]] || [[ ! -f "$cat" ]]; then die "missing CAPABILITIES or CATALOGUE"; fi
  a="$(ast "$table")"
  # G20: head and one (checks) clause.
  [ "$(jq -r .head <<<"$a")" = praxis-deed ] || bad "G20 head is $(jq -r .head <<<"$a"), want praxis-deed"
  rows="$(rows_of <<<"$a" 2>&1)" || { printf "FAIL %s\n" "${rows#jq: error*: }"; exit 1; }
  [[ -n "$rows" ]] || bad "G20 the (checks) clause is empty"
  catids="$(jq -r '(.capabilities // .) | .[] | (.id // .name)' "$cat" 2>/dev/null)" || die "catalogue is not JSON: $cat"
  inline="governance secret-scan hypatia-scan"   # A3 5.3 inline-job rows
  timed_github="$inline workflow-integrity"     # A3 v0.2.14 G24 (E14)
  declare -A seen=()
  n=0
  while IFS= read -r r; do
    n=$((n+1))
    id=$(jq -r '.obj.id // ""' <<<"$r"); w=$(jq -r '.obj.when // ""' <<<"$r")
    ob=$(jq -r '.obj.obligation // ""' <<<"$r"); ro=$(jq -r '.obj["runs-on"] // ""' <<<"$r")
    to=$(jq -r '.obj.timeout // ""' <<<"$r"); rule=$(jq -r '.obj.rule // ""' <<<"$r")
    det=$(jq -r '(.obj.detect // null) | if . == null then "" else tostring end' <<<"$r")
    # Field set and kinds (5.1).
    extra=$(jq -r '.fields | map(.key) - ["id","when","obligation","runs-on","timeout","detect","rule"] | join(" ")' <<<"$r")
    [[ -z "$extra" ]] || bad "row $n ($id): unknown field(s) $extra"
    dup=$(jq -r '.fields | map(.key) | group_by(.) | map(select(length > 1) | .[0]) | join(" ")' <<<"$r")
    [[ -z "$dup" ]] || bad "row $n ($id): repeated field(s) $dup"
    if [ -z "$id" ] || [ "$(jq -r ".kinds.id" <<<"$r")" != string ]; then bad "row $n: :id missing or not a string"; fi
    [ "$(jq -r '.kinds.when // ""' <<<"$r")" = symbol ] || bad "row $n ($id): :when missing or not a symbol"
    case "$ob" in required|advisory) ;; *) bad "row $n ($id): :obligation '$ob' is not required|advisory";; esac
    case "$ro" in github|owned|either) ;; *) bad "row $n ($id): :runs-on '$ro' is not github|owned|either";; esac
    # G21: :when is baseline or a capability term.
    if [[ "$w" != baseline ]] && ! grep -qxF -- "$w" "$caps"; then bad "G21 row $n ($id): :when '$w' is not baseline or a capability term"; fi
    # :detect only on a capability row, as a list of strings.
    if [[ -n "$det" ]]; then
      [[ "$w" != baseline ]] || bad "row $n ($id): a baseline row has no :detect"
      [ "$(jq -r '.kinds.detect' <<<"$r")" = list ] || bad "row $n ($id): :detect is not a list"
    fi
    # G22: catalogue home, reported.
    grep -qxF -- "$id" <<<"$catids" || printf 'REPORT G22 no-home %s\n' "$id"
    # G23: (:id, :when) unique.
    k="$id|$w"; [[ -z "${seen[$k]:-}" ]] || bad "G23 (:id, :when) = ($id, $w) appears twice"; seen[$k]=1
    # G24: timeouts.
    if [[ -n "$to" ]]; then
      [ "$(jq -r '.kinds.timeout' <<<"$r")" = integer ] || bad "row $n ($id): :timeout is not an integer"
      if [[ "$ro" = github ]] && [[ " $timed_github " != *" $id "* ]]; then
        bad "G24 row $n ($id): a github row other than the inline-job rows and workflow-integrity has :timeout"
      fi
    elif [[ "$ro" = owned ]] || [[ "$ro" = either ]] || [[ " $inline " == *" $id "* ]]; then
      printf 'REPORT G24 default-timeout %s 900\n' "$id"
    fi
    # G26: :rule is check/<id>.
    [[ "$rule" = "check/$id" ]] || bad "G26 row $n ($id): :rule '$rule' is not 'check/$id'"
  done <<<"$rows"
  [[ "$fail" -eq 0 ]] && printf 'check-estate-gate-table: table PASS (%d rows)\n' "$n"
  exit "$fail"
  ;;
required)
  [[ $# -eq 3 ]] || die "usage: required TABLE REPO_DEED REPO_ROOT"
  table=$1; deed=$2; root=$3
  git -C "$root" rev-parse --git-dir >/dev/null 2>&1 || die "not a git checkout: $root"
  rows="$(ast "$table" | rows_of)" || die "table does not parse as an A3 table"
  # D: (rsr-profile :capabilities) of the repo deed; none means D is empty.
  D="$(ast "$deed" | jq -r '
        [.items[] | select(.[0] == "clause" and .[1] == "rsr-profile")] as $p
        | if ($p | length) > 1 then error("two (rsr-profile) clauses") else . end
        | ($p[0][2] // [])[] | select(.[0] == "field" and .[1] == "capabilities")
        | .[2][1][] | .[1]')" || die "cannot read (rsr-profile) of $deed"
  files="$(git -C "$root" ls-files)"
  # Glob to anchored ERE: **/ = any directories, * = within one segment.
  glob_re() {
    local g=$1 out="" i c
    for ((i = 0; i < ${#g}; i++)); do
      c=${g:i:1}
      if [[ "${g:i:3}" = "**/" ]]; then out+="(.*/)?"; i=$((i+2))
      elif [[ "$c" = "*" ]]; then out+="[^/]*"
      elif [[ "$c" = "?" ]]; then out+="[^/]"
      else
        # Escape ERE metacharacters with case, not [[ =~ ]]: a bracket
        # expression holding ] and { is read differently by different regex
        # libraries; on GitHub's runners it was invalid, so the test was false
        # and nothing was escaped ("build.zig" then matched "buildXzig").
        case $c in
          . | + | ^ | '$' | '(' | ')' | '[' | ']' | '{' | '}' | '|' | "\\") out+="\\$c" ;;
          *) out+="$c" ;;
        esac
      fi
    done
    printf '^%s$' "$out"
  }
  declare -A S=()
  while IFS= read -r r; do
    w=$(jq -r '.obj.when' <<<"$r")
    [[ "$w" = baseline ]] && continue
    while IFS= read -r g; do
      [[ -n "$g" ]] || continue
      grep -qE "$(glob_re "$g")" <<<"$files" && S[$w]=1
    done < <(jq -r '.obj.detect // [] | .[]' <<<"$r")
  done <<<"$rows"
  in_declared() { local cap=$1; grep -qxF -- "$cap" <<<"$D"; }
  while IFS= read -r r; do
    id=$(jq -r '.obj.id' <<<"$r"); w=$(jq -r '.obj.when' <<<"$r"); ob=$(jq -r '.obj.obligation' <<<"$r")
    [[ "$ob" = required ]] || continue
    if [[ "$w" = baseline ]]; then why=baseline
    elif in_declared "$w" && [[ -n "${S[$w]:-}" ]]; then why=declared+detected
    elif in_declared "$w"; then why=declared
    elif [[ -n "${S[$w]:-}" ]]; then why=detected
    else continue; fi
    printf 'required %s %s %s\n' "$id" "$w" "$why"
  done <<<"$rows"
  for c in "${!S[@]}"; do in_declared "$c" || printf 'drift detected-not-declared %s\n' "$c"; done | sort
  ;;
*) die "unknown mode: $mode" ;;
esac
