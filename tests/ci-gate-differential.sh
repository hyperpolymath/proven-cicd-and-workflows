#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# Offline controls for the differential CI/gate verdict (W49 S6, design 3.8 Option 1). They drive the pure
# verdict script with hand-built jobs, runs and base evidence; no network. The PUBLISHER is not exercised
# here: the builder and the publisher chain have their own controls in tests/ci-gate-base-evidence.sh. Example-based
# regression controls, not formally proven tests.
set -uo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
V=$root/scripts/ci-gate-verdict.sh
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
pass=0 bad=0
ok() { pass=$((pass + 1)); echo "ok   $*"; }
no() { bad=$((bad + 1)); echo "FAIL $*"; }
NOW=1796000000
BASE=$(printf 'b%.0s' {1..40})
profile() { # <differential true|false|omit>
  local d=''; [[ $1 == omit ]] || d=",\"differential\":$1"
  printf '{"checks":[{"job":"lint","workflow":".github/workflows/l.yml"},{"job":"test","workflow":".github/workflows/t.yml"}],"repository":"o/r","schema_version":2%s}\n' "$d" > "$work/profile.json"
}
# jobs: test <conclusion>, lint success; one completed run per workflow
mk() { # <test conclusion>
  jq -n --arg c "$1" '[{name:"test",status:"completed",conclusion:$c,run:{id:1,name:"T",status:"completed"}},{name:"lint",status:"completed",conclusion:"success",run:{id:2,name:"L",status:"completed"}}]' > "$work/jobs.json"
  jq -n '[{id:1,workflow_id:10,event:"pull_request",name:"T",path:".github/workflows/t.yml",status:"completed",conclusion:"x",created_at:"2026-11-30T12:00:00Z"},
          {id:2,workflow_id:11,event:"pull_request",name:"L",path:".github/workflows/l.yml",status:"completed",conclusion:"success",created_at:"2026-11-30T12:00:00Z"}]' > "$work/runs.json"
}
# evidence: <head tests json> <head count> <base state> <base tests json> <base count> <red_since offset sec> [strict] [unreadable]
ev() {
  jq -n --argjson ht "$1" --argjson hc "$2" --arg bs "$3" --argjson bt "$4" --argjson bc "$5" --argjson off "$6" \
        --argjson strict "${7:-true}" --argjson unr "${8:-false}" --arg base "$BASE" --argjson now "$NOW" '
    {base_ref:"main", base_sha:$base, strict:$strict, unreadable:$unr,
     entries:{"t.yml:test":{head:{failed_count:$hc,tests:$ht}, base:{state:$bs, sig:{failed_count:$bc,tests:$bt}, red_since:($now - $off)}}}}' > "$work/ev.json"
}
run() { # extra args to the verdict; sets OUT, RC
  OUT=$(bash "$V" --profile "$work/profile.json" --repository o/r --jobs "$work/jobs.json" --workflow-runs "$work/runs.json" \
        --gate-name Gate --context "CI/gate" --now "$NOW" --timeout-minutes 180 "$@" 2>&1); RC=$?
}
expect() { # <name> <state> <rc> [description fragment]
  local st; st=$(sed -n 's/^state=//p' <<< "$OUT" | head -1)
  if [[ $st == "$2" && $RC == "$3" && ( -z ${4:-} || $OUT == *"$4"* ) ]]; then ok "$1"; else no "$1 (state=$st rc=$RC: $(tr '\n' ' ' <<< "$OUT" | cut -c1-200))"; fi
}
DAY=86400

profile true; mk failure
ev '["a"]' 1 failure '["a","b"]' 2 $((1 * DAY)); run --base-evidence "$work/ev.json"
expect 'complete subset (head {a} within base {a,b}) is inherited: success' success 0 "inherited: t.yml:test red on main@bbbbbbb"
ev '["a","b"]' 2 failure '["a","b"]' 2 $((1 * DAY)); run --base-evidence "$work/ev.json"
expect 'equal complete sets are inherited' success 0 "inherited:"
ev '["a","c"]' 2 failure '["a","b"]' 2 $((1 * DAY)); run --base-evidence "$work/ev.json"
expect 'a NEW failing test inside a red check blocks' failure 1 "failed: t.yml:test"
ev '["a"]' 2 failure '["a","b"]' 2 $((1 * DAY)); run --base-evidence "$work/ev.json"
expect 'head count 2 but one identity (count != identities) blocks' failure 1 "failed: t.yml:test"
ev '[]' null failure '["a","b"]' 2 $((1 * DAY)); run --base-evidence "$work/ev.json"
expect 'generic annotation only (no count, no identities: weak) blocks' failure 1 "failed: t.yml:test"
ev '["a"]' 1 failure '[]' null $((1 * DAY)); run --base-evidence "$work/ev.json"
expect 'a weak base signature never establishes inheritance' failure 1 "failed: t.yml:test"
ev '["a"]' 1 failure '["a","a"]' 2 $((1 * DAY)); run --base-evidence "$work/ev.json"
expect 'duplicate identities do not count as distinct (base {a,a}, count 2): blocks' failure 1 "failed: t.yml:test"
ev '["a"]' 1 failure '["a","a"]' 1 $((1 * DAY)); run --base-evidence "$work/ev.json"
expect 'a non-canonical list (the same test twice for count 1) is not a complete signature: blocks' failure 1 "failed: t.yml:test"
ev '["a"]' 1 failure '["a"]' 1 $((7 * DAY)); run --base-evidence "$work/ev.json"
expect 'base red for exactly 7 days is still inside the budget' success 0 "inherited:"
ev '["a"]' 1 failure '["a"]' 1 $((7 * DAY + 1)); run --base-evidence "$work/ev.json"
expect 'base red for 7 days + 1 s: budget expired, blocks again' failure 1 "failed: t.yml:test"
ev '["a"]' 1 failure '["a"]' 1 -60; run --base-evidence "$work/ev.json"
expect 'a red_since in the future (clock skew or forgery) blocks' failure 1 "failed: t.yml:test"
ev '["a"]' 1 success '["a"]' 1 $((1 * DAY)); run --base-evidence "$work/ev.json"
expect 'base now GREEN while the head is red: the inherited pass flips to failure' failure 1 "failed: t.yml:test"
ev '["a"]' 1 failure '["a"]' 1 $((1 * DAY)) false; run --base-evidence "$work/ev.json"
expect 'ruleset not strict: differential is refused, the gate stays absolute' failure 1 "failed: t.yml:test"
ev '["a"]' 1 failure '["a"]' 1 $((1 * DAY)) true true; run --base-evidence "$work/ev.json"
expect 'base unreadable: fail closed' failure 1 "failed: t.yml:test"
printf '{"nonsense":true}\n' > "$work/ev.json"; run --base-evidence "$work/ev.json"
expect 'malformed evidence: fail closed with its own reason' failure 1 "base evidence is malformed"
# --- planted-bad evidence (review fixes): each of these was ACCEPTED by the first version of the gate ---
ev '[null]' 1 failure '[null]' 1 $((1 * DAY)); run --base-evidence "$work/ev.json"
expect 'null test names on both sides (count 1): refused as malformed evidence' failure 1 "base evidence is malformed"
ev '[1]' 1 failure '[1]' 1 $((1 * DAY)); run --base-evidence "$work/ev.json"
expect 'a non-string test name: refused as malformed evidence' failure 1 "base evidence is malformed"
ev '["a"]' 1 failure '["a"]' 1 $((1 * DAY)); run --base-evidence "$work/ev.json"
expect 'control: the valid ["a"] signature still inherits' success 0 "inherited:"
cp "$work/ev.json" "$work/good.json"
{ jq -c '.base_sha = "x"' "$work/good.json"; jq -c . "$work/good.json"; } > "$work/ev.json"; run --base-evidence "$work/ev.json"
expect 'two evidence documents (invalid first, valid last) are refused, not read as the first' failure 1 "base evidence is malformed"
{ jq -c . "$work/good.json"; jq -c . "$work/good.json"; } > "$work/ev.json"; run --base-evidence "$work/ev.json"
expect 'two valid evidence documents are refused too (exactly one document)' failure 1 "base evidence is malformed"
mk success; jq -c '.entries = {"t.yml:test": 17}' "$work/good.json" > "$work/ev.json"; run --base-evidence "$work/ev.json"
expect 'an entry that is a number is malformed evidence even when every job passed' failure 1 "base evidence is malformed"
jq -c '.entries["t.yml:test"].base = "failure"' "$work/good.json" > "$work/ev.json"; run --base-evidence "$work/ev.json"
expect 'an entry whose base is not an object is malformed evidence' failure 1 "base evidence is malformed"
jq -c '.entries["t.yml:test"].base.red_since = "yesterday"' "$work/good.json" > "$work/ev.json"; run --base-evidence "$work/ev.json"
expect 'a red_since that is neither a number nor null is malformed evidence' failure 1 "base evidence is malformed"
jq -c '.entries = {}' "$work/good.json" > "$work/ev.json"; run --base-evidence "$work/ev.json"
expect 'control: empty entries are valid evidence (all jobs green: success)' success 0 "all 2 required checks passed"
ev '[]' null failure '[]' null $((1 * DAY)); run --base-evidence "$work/ev.json"
expect 'control: valid weak signatures (null count, no tests) are accepted as evidence (all green: success)' success 0 "all 2 required checks passed"
mk failure
# --- end planted-bad evidence ---
run --base-evidence "$work/missing.json"
expect 'missing evidence file: fail closed' failure 1 "missing"
ev '["a"]' 1 failure '["a"]' 1 $((1 * DAY)); run
expect 'differential profile but NO evidence passed: absolute (red blocks), never a silent pass' failure 1 "failed: t.yml:test"
profile false; ev '["a"]' 1 failure '["a"]' 1 $((1 * DAY)); run --base-evidence "$work/ev.json"
expect 'differential false: evidence is ignored, the gate is absolute' failure 1 "failed: t.yml:test"
profile omit; run --base-evidence "$work/ev.json"
expect 'no differential member: evidence is ignored, the gate is absolute' failure 1 "failed: t.yml:test"
profile true
for c in cancelled timed_out skipped neutral; do
  mk "$c"; ev '["a"]' 1 failure '["a"]' 1 $((1 * DAY)); run --base-evidence "$work/ev.json"
  expect "a $c job is never inherited (only conclusion failure can be a red base)" failure 1 "t.yml:test"
done
mk success; ev '["a"]' 1 failure '["a"]' 1 $((1 * DAY)); run --base-evidence "$work/ev.json"
expect 'all green with evidence present: plain success' success 0 "all 2 required checks passed"
# a second required identity that fails for its own reason is not rescued by another identity's inheritance
mk failure; jq '(.[1].conclusion) = "failure"' "$work/jobs.json" > "$work/j2.json" && mv "$work/j2.json" "$work/jobs.json"
ev '["a"]' 1 failure '["a"]' 1 $((1 * DAY)); run --base-evidence "$work/ev.json"
expect 'lint fails with no base evidence: blocked although test is inherited' failure 1 "l.yml:lint"
# the profile validator
bash "$root/scripts/validate-ci-gate-profile.sh" "$work/profile.json" o/r >/dev/null 2>&1 && ok 'validator accepts "differential": true' || no 'validator rejects differential true'
printf '{"checks":[{"job":"t","workflow":".github/workflows/t.yml"}],"differential":"yes","repository":"o/r","schema_version":2}\n' > "$work/p.json"
bash "$root/scripts/validate-ci-gate-profile.sh" "$work/p.json" o/r >/dev/null 2>&1 && no 'validator accepted a string differential' || ok 'validator rejects a non-boolean differential'
printf '{"checks":[{"job":"t","workflow":".github/workflows/t.yml"}],"extra":1,"repository":"o/r","schema_version":2}\n' > "$work/p.json"
bash "$root/scripts/validate-ci-gate-profile.sh" "$work/p.json" o/r >/dev/null 2>&1 && no 'validator accepted an unknown top-level member' || ok 'validator still rejects unknown top-level members'
echo "ci-gate-differential: $pass passed, $bad failed"
[[ $bad == 0 ]]
