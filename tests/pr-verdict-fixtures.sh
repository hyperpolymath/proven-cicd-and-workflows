#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# S2 controls: the golden PR-verdict corpus (docs/design/pr-verdict/fixtures) is generated, schema-valid,
# covers every verdict arm, every BrokenCause and Infra kind and every section 3.6 property, and is
# internally consistent. It does NOT derive verdicts: the single implementation is squabble-core (S3),
# whose conformance test reads this corpus. Example-based regression controls, not formally proven tests.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
dir=$root/docs/design/pr-verdict
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
pass=0
ok() { pass=$((pass + 1)); echo "ok: $*"; }
fail() { echo "FAIL: $*" >&2; exit 1; }
lite() { jq -r --slurpfile schema "$1" -f "$root/scripts/json-schema-lite.jq" "$2"; }

shopt -s nullglob
files=("$dir"/fixtures/*.json)
(( ${#files[@]} >= 30 )) || fail "corpus has ${#files[@]} fixtures, need at least 30"
ok "${#files[@]} fixtures (at least 30)"

# 1. committed corpus == generator output (no hand edits, no stale files)
bash "$dir/gen-fixtures.sh" "$work/regen"
diff -r "$work/regen" "$dir/fixtures" > "$work/diff" || { head -20 "$work/diff"; fail 'fixtures differ from gen-fixtures.jq output; run docs/design/pr-verdict/gen-fixtures.sh'; }
ok 'committed fixtures equal the generator output byte for byte'

# 2. every fixture: envelope and evidence are schema-valid; file name = fixture name
for f in "${files[@]}"; do
  n=$(jq -r .name "$f"); [[ $(basename "$f" .json) == "$n" ]] || fail "$f: name '$n' differs from the file name"
  v=$(lite "$dir/fixture.schema.json" "$f"); [[ -z $v ]] || fail "$f envelope: $v"
  jq .evidence "$f" > "$work/e.json"
  v=$(lite "$dir/evidence.schema.json" "$work/e.json"); [[ -z $v ]] || fail "$f evidence: $v"
done
ok 'every fixture and every embedded evidence record validates against its schema'

cat "${files[@]}" | jq -s . > "$work/all.json"
jq -e 'map(.name) | length == (unique | length)' "$work/all.json" > /dev/null || fail 'duplicate fixture names'

# 3. coverage of the design's arms, causes, properties
need() { # <tag...>: every tag is covered by at least one fixture
  local t
  for t in "$@"; do
    jq -e --arg t "$t" 'any(.[]; .covers | index($t))' "$work/all.json" > /dev/null || fail "no fixture covers $t"
  done
}
need arm:READY arm:NEEDS-REVIEW arm:PR-BROKEN arm:CI-BROKEN arm:CONFLICT arm:WAITING-ON-OWNER arm:SUPERSEDED/CONFUSED arm:Unsettled
ok 'every verdict arm (7 settled + Unsettled) has a fixture'
need cause:Inherited cause:CuredOnBase cause:Phantom cause:NeverOnBase cause:TriggerGap cause:HeadNotRun \
     cause:StartupFailure cause:Billing cause:RunnerUnavailable cause:RateLimited cause:Timeout
ok 'every BrokenCause and every Infra kind has a fixture'
need prop:1 prop:2 prop:3 prop:5 prop:6 prop:7
ok 'sections 3.6 properties 1,2,3,5,6,7 each have a witness or counter-example (4, replay, is the extractor/archive test)'
for s in 1 2 3 4 5 6 7 8 9; do need "step:$s"; done
ok 'every derivation step 1-9 decides at least one fixture'
jq -e '[.[] | select(.expected.verdict == "SUPERSEDED/CONFUSED") | .expected.why] | unique | length >= 6' "$work/all.json" > /dev/null || fail 'fewer than 6 distinct SUPERSEDED reasons'
ok 'six or more distinct SUPERSEDED/CONFUSED reasons'

# 4. internal consistency of expected values (data checks, not a second implementation of the derivation)
jq -e '
  def ctxs: [.evidence.required[].context];
  all(.[];
    . as $f | ($f.expected) as $x |
    (if $x.verdict == "PR-BROKEN" then ($x.introduced | length > 0) and ($x.introduced - ($f | ctxs) | length == 0)
     elif $x.verdict == "CI-BROKEN" then ($x.checks | length > 0) and ($x.checks - ($f | ctxs) | length == 0) and ($x.cause != null)
     elif $x.verdict == "READY" then
       # prop 6, no pass on absence: READY needs every required context Pass on the head, mergeable, not draft
       all($f | ctxs[]; . as $c | $f.evidence.obs.head[$c].state == "Pass") and $f.evidence.pull.mergeable == true and ($f.evidence.pull.draft | not)
     elif $x.verdict == "Unsettled" then
       # deadline = oldest pending start + timeout_minutes, from the record alone (no clock)
       ([$f.evidence.obs.head[] | select(.state == "Pending") | .since | fromdateiso8601] | min) as $oldest
       | $x.deadline == ($oldest + $f.evidence.timeout_minutes * 60 | todateiso8601)
         and ($x.waiting_on | sort) == ([$f.evidence.obs.head | to_entries[] | select(.value.state == "Pending") | .key] | sort)
     elif $x.verdict == "CONFLICT" then ($x.reason | length > 0)
     elif $x.verdict == "WAITING-ON-OWNER" then ($x.act | length > 0)
     elif $x.verdict == "NEEDS-REVIEW" then ($x.blockers | length > 0)
     elif $x.verdict == "SUPERSEDED/CONFUSED" then ($x.why | length > 0)
     else true end))' "$work/all.json" > /dev/null || fail 'an expected value is inconsistent with its evidence'
ok 'expected values are consistent with their evidence (names are required contexts; READY needs all-Pass; deadlines from the record)'
# prop 5 as data: a fixture whose only failure is Billing, RunnerUnavailable, RateLimited or Timeout never expects PR-BROKEN
jq -e 'all(.[]; . as $f
  | ([$f.evidence.obs.head[] | select(.state == "Fail")] | length) as $realfail
  | ([$f.evidence.obs.head[] | select(.state == "Infra" and (.infra_kind | IN("Billing","RunnerUnavailable","RateLimited","Timeout")))] | length) as $infra
  | if $infra > 0 and $realfail == 0 then $f.expected.verdict != "PR-BROKEN" else true end)' "$work/all.json" > /dev/null || fail 'property 5 violated by a fixture'
ok 'property 5 holds across the corpus: pure Infra is never PR-BROKEN'
# prop 3 as data: a head failure whose base-tip observation is the same STRONG signature never expects PR-BROKEN for that check
jq -e 'all(.[]; . as $f | ($f.expected.introduced // []) as $intro
  | all($intro[]; . as $c
      | ($f.evidence.obs.head[$c]) as $h | ($f.evidence.obs.base_tip[$c]) as $t
      | if $h.state == "Fail" and $t != null and $t.state == "Fail" and $h.signature.strength == "strong" and $t.signature.strength == "strong"
           and $h.signature.failed_count == ($h.signature.tests | length) and $t.signature.failed_count == ($t.signature.tests | length)
        then ($h.signature.tests - $t.signature.tests | length) > 0 else true end))' "$work/all.json" > /dev/null || fail 'property 3 violated by a fixture'
ok 'property 3 holds across the corpus: a complete head signature that is a subset of the base signature is never listed as introduced'

# 5. the controls themselves must be able to fail
mut() { # <name> <jq edit of one fixture> <fixture file>: the check named must reject the mutation
  jq "$2" "$3" > "$work/m.json"
}
mut x '.expected.verdict = "MERGE"' "${files[0]}"
[[ -n $(lite "$dir/fixture.schema.json" "$work/m.json") ]] || fail 'envelope schema accepted an unknown verdict'
mut x 'del(.evidence.head)' "${files[0]}"; jq .evidence "$work/m.json" > "$work/me.json"
[[ -n $(lite "$dir/evidence.schema.json" "$work/me.json") ]] || fail 'evidence schema accepted a record without head'
cp -r "$dir/fixtures" "$work/mut"; echo ' ' >> "$work/mut/$(basename "${files[0]}")"
! diff -rq "$work/regen" "$work/mut" > /dev/null || fail 'generator diff did not notice a hand edit'
ok 'controls can fail: unknown verdict, missing member and a hand-edited fixture are all caught'
echo "pr-verdict-fixtures: $pass groups ok"
