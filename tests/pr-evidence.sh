#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# Controls for scripts/pr-evidence.sh (S1) and scripts/json-schema-lite.jq, driven by a fake `gh`.
# Covered: startup_failure attribution, zero-job run, billing annotation, runner-unavailable, strong
# and weak signatures (masking, boilerplate never an identity), 304 revalidation, pagination (Link),
# null mergeable (two re-reads, then recorded as null), unreadable evidence (exit 3, nothing printed),
# rate limit past the budget (exit 3), read-only calls, schema validity, and the validator's own
# negative controls. Example-based regression controls, not formally proven tests.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fx=$work/fx; mkdir -p "$fx" "$work/bin"
H=$(printf 'a%.0s' {1..40}); T=$(printf 'b%.0s' {1..40}); M=$(printf 'c%.0s' {1..40}); B1=$(printf 'd%.0s' {1..40})
TH=$(printf '1%.0s' {1..40}); TT=$(printf '2%.0s' {1..40})
pass=0
ok() { pass=$((pass + 1)); echo "ok: $*"; }
key() { sed -E 's#[/?&=]#_#g' <<< "$1"; }
put() { jq -c . > "$fx/$(key "$1").json"; }          # put PATH <<< JSON
puthdr() { printf '%s\n' "$2" > "$fx/$(key "$1").hdr"; } # extra headers for a path

# ---- the fake gh: GET fixtures, ETag/304, Link, per-path call counters, 404 for unknown paths ----
cat > "$work/bin/gh" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "$CALLS"
[[ $1 == api ]] || { echo "unexpected: $*" >&2; exit 1; }
shift
if [[ $1 == graphql ]]; then
  if [[ ${GRAPHQL:-ok} == refused ]]; then echo 'gh: GitHub GraphQL is not available' >&2; exit 1; fi
  echo '{"data":{"repository":{"pullRequest":{"reviewThreads":{"totalCount":3,"nodes":[{"isResolved":true},{"isResolved":false},{"isResolved":false}]}}}}}'; exit 0
fi
method=GET inm='' path=''
while (($#)); do
  case $1 in
    -i) shift ;;
    -X) method=$2; shift 2 ;;
    -H) [[ $2 == If-None-Match:* ]] && inm=${2#If-None-Match: }; shift 2 ;;
    -*) shift ;;
    *) path=$1; shift ;;
  esac
done
[[ $method == GET ]] || { echo "WRITE ATTEMPT $method $path" >> "$CALLS"; exit 1; }
k=$(sed -E 's#[/?&=]#_#g' <<< "$path")
n=$(($(cat "$FX/$k.n" 2>/dev/null || echo 0) + 1)); echo "$n" > "$FX/$k.n"
f=$FX/$k.json
[[ -f $FX/$k.$n.json ]] && f=$FX/$k.$n.json
if [[ -n ${RATE_LIMIT_ALL:-} ]]; then
  printf 'HTTP/2.0 429 Too Many Requests\r\nretry-after: 400\r\n\r\n{"message":"rate limit"}\n'; echo 'gh: rate limit (HTTP 429)' >&2; exit 1
fi
if [[ ${UNREADABLE:-} == "$path" ]]; then printf 'HTTP/2.0 500 Server Error\r\n\r\n{}\n'; echo 'gh: boom (HTTP 500)' >&2; exit 1; fi
if [[ ! -f $f ]]; then printf 'HTTP/2.0 404 Not Found\r\n\r\n{"message":"Not Found"}\n'; echo "gh: Not Found (HTTP 404)" >&2; exit 1; fi
etag="\"$(sha256sum "$f" | cut -c1-12)\""
if [[ -n $inm && $inm == "$etag" ]]; then printf 'HTTP/2.0 304 Not Modified\r\netag: %s\r\n\r\n' "$etag"; exit 0; fi
printf 'HTTP/2.0 200 OK\r\netag: %s\r\n' "$etag"
[[ -f $FX/$k.hdr ]] && sed 's/$/\r/' "$FX/$k.hdr"
printf '\r\n'; cat "$f"
MOCK
chmod +x "$work/bin/gh"
export PATH="$work/bin:$PATH" FX="$fx" CALLS="$work/calls" CI_GATE_SLEEP=true MERGEABLE_RETRY_SLEEP=0
: > "$CALLS"

# ---- fixture world: repo o/r, PR 7 (head H, base main tip T, merge-base M) ----
R=repos/o/r
put $R <<< '{"default_branch":"main"}'
put $R/pulls/7 <<< "{\"number\":7,\"state\":\"open\",\"draft\":false,\"title\":\"Fix widget\",\"user\":{\"login\":\"alice\",\"type\":\"User\"},\"labels\":[{\"name\":\"b\"},{\"name\":\"a\"}],\"mergeable\":true,\"mergeable_state\":\"blocked\",\"head\":{\"sha\":\"$H\",\"ref\":\"fix\",\"repo\":{\"full_name\":\"o/r\"}},\"base\":{\"ref\":\"main\"}}"
put $R/commits/main <<< "{\"sha\":\"$T\",\"commit\":{\"tree\":{\"sha\":\"$TT\"}}}"
put $R/commits/$H <<< "{\"sha\":\"$H\",\"commit\":{\"tree\":{\"sha\":\"$TH\"}}}"
put "$R/compare/$T...$H?per_page=1" <<< "{\"status\":\"ahead\",\"ahead_by\":1,\"behind_by\":0,\"merge_base_commit\":{\"sha\":\"$M\"}}"
# pagination: files has two pages, linked by rel="next"
put "$R/pulls/7/files?per_page=100&page=1" <<< '[{"filename":"src/a.sh","status":"modified"}]'
puthdr "$R/pulls/7/files?per_page=100&page=1" 'link: <https://api.github.com/x?page=2>; rel="next"'
put "$R/pulls/7/files?per_page=100&page=2" <<< '[{"filename":".github/workflows/lint.yml","status":"modified"}]'
put "$R/pulls/7/reviews?per_page=100&page=1" <<< '[{"user":{"login":"bob"},"state":"CHANGES_REQUESTED","submitted_at":"2026-11-30T10:00:00Z"},{"user":{"login":"bob"},"state":"COMMENTED","submitted_at":"2026-11-30T11:00:00Z"}]'
put "$R/pulls?state=open&per_page=100&page=1" <<< "[{\"number\":7,\"state\":\"open\",\"title\":\"Fix widget\",\"user\":{\"login\":\"alice\",\"type\":\"User\"},\"head\":{\"sha\":\"$H\",\"ref\":\"fix\",\"repo\":{\"full_name\":\"o/r\"}}},{\"number\":9,\"state\":\"open\",\"title\":\"Fix widget again\",\"user\":{\"login\":\"alice\",\"type\":\"User\"},\"head\":{\"sha\":\"$(printf 'f%.0s' {1..40})\",\"ref\":\"fix\",\"repo\":{\"full_name\":\"o/r\"}}}]"
put "$R/rules/branches/main?per_page=100&page=1" <<< '[{"type":"required_status_checks","ruleset_id":5,"parameters":{"required_status_checks":[{"context":"build","integration_id":15368},{"context":"test","integration_id":15368},{"context":"deploy"},{"context":"slow"},{"context":"partial"}]}},{"type":"required_review_thread_resolution","ruleset_id":5},{"type":"pull_request","ruleset_id":5,"parameters":{"required_approving_review_count":1}}]'
put "$R/branches/main" <<< '{"protected":true,"protection":{"enabled":false}}'
echo '{"schema_version":2,"repository":"o/r","checks":[{"job":"lint","workflow":".github/workflows/lint.yml"}]}' > "$work/profile.json"
# head: build pass; test fail (strong); deploy fail (billing, zero steps); slow fail (weak, boilerplate only); lint absent (start failure)
put "$R/commits/$H/check-runs?filter=latest&per_page=100&page=1" <<< '{"check_runs":[
 {"id":100,"name":"build","status":"completed","conclusion":"success","app":{"slug":"github-actions"},"started_at":"2026-11-30T12:00:00Z"},
 {"id":101,"name":"test","status":"completed","conclusion":"failure","output":{"title":"Tests","summary":"1 test failed"},"app":{"slug":"github-actions"},"started_at":"2026-11-30T12:00:00Z"},
 {"id":102,"name":"deploy","status":"completed","conclusion":"failure","app":{"slug":"github-actions"},"started_at":"2026-11-30T12:00:00Z"},
 {"id":103,"name":"slow","status":"completed","conclusion":"failure","app":{"slug":"github-actions"},"started_at":"2026-11-30T12:00:00Z"},
 {"id":104,"name":"partial","status":"completed","conclusion":"failure","output":{"title":"Tests","summary":"2 tests failed"},"app":{"slug":"github-actions"},"started_at":"2026-11-30T12:00:00Z"}]}'
put "$R/commits/$H/status?per_page=100&page=1" <<< '{"statuses":[]}'
put "$R/actions/runs?head_sha=$H&per_page=100&page=1" <<< '{"workflow_runs":[
 {"id":900,"workflow_id":1,"name":"Lint","path":".github/workflows/lint.yml","event":"pull_request","status":"completed","conclusion":"startup_failure","run_number":3,"run_attempt":1,"created_at":"2026-11-30T12:00:00Z"},
 {"id":901,"workflow_id":2,"name":"Zero","path":".github/workflows/zero.yml","event":"pull_request","status":"completed","conclusion":"failure","run_number":1,"run_attempt":1,"created_at":"2026-11-30T12:00:00Z"},
 {"id":902,"workflow_id":3,"name":"Ok","path":".github/workflows/ok.yml","event":"pull_request","status":"completed","conclusion":"success","run_number":1,"run_attempt":1,"created_at":"2026-11-30T12:00:00Z"}]}'
put "$R/actions/runs/901/jobs?per_page=1" <<< '{"total_count":0,"jobs":[]}'
put "$R/check-runs/101/annotations?per_page=100&page=1" <<< '[{"annotation_level":"failure","message":"not ok 3 - widget renders at /home/runner/work/r/r/src/w.rs line 42"},{"annotation_level":"failure","message":"Process completed with exit code 1."},{"annotation_level":"warning","message":"Node 16 is deprecated"}]'
put "$R/actions/jobs/101" <<< '{"steps":[{"name":"checkout","conclusion":"success"},{"name":"cargo test","conclusion":"failure"}]}'
put "$R/check-runs/102/annotations?per_page=100&page=1" <<< '[{"annotation_level":"failure","message":"The job was not started because recent account payments have failed or your spending limit needs to be increased."}]'
put "$R/actions/jobs/102" <<< '{"steps":[]}'
put "$R/check-runs/103/annotations?per_page=100&page=1" <<< '[{"annotation_level":"failure","message":"Process completed with exit code 2."}]'
put "$R/check-runs/104/annotations?per_page=100&page=1" <<< '[{"annotation_level":"failure","message":"not ok 1 - first failing case"}]'
put "$R/actions/jobs/104" <<< '{"steps":[{"name":"cargo test","conclusion":"failure"}]}'
put "$R/actions/jobs/103" <<< '{"steps":[{"name":"slow step","conclusion":"failure"}]}'
# base tip T and merge base M: test red with the same strong message at T, build green
for s in $T $M; do
  put "$R/commits/$s/check-runs?filter=latest&per_page=100&page=1" <<< '{"check_runs":[
   {"id":200,"name":"build","status":"completed","conclusion":"success","app":{"slug":"github-actions"},"started_at":"2026-11-30T09:00:00Z"},
   {"id":201,"name":"test","status":"completed","conclusion":"failure","output":{"title":"Tests","summary":"1 test failed"},"app":{"slug":"github-actions"},"started_at":"2026-11-30T09:00:00Z"}]}'
  put "$R/commits/$s/status?per_page=100&page=1" <<< '{"statuses":[]}'
  put "$R/actions/runs?head_sha=$s&per_page=100&page=1" <<< '{"workflow_runs":[]}'
done
put "$R/check-runs/201/annotations?per_page=100&page=1" <<< '[{"annotation_level":"failure","message":"not ok 17 - widget renders at /home/runner/work/r/r/src/w.rs line 99"}]'
put "$R/actions/jobs/201" <<< '{"steps":[{"name":"cargo test","conclusion":"failure"}]}'
put "$R/commits?sha=$T&per_page=30&page=1" <<< "[{\"sha\":\"$T\"},{\"sha\":\"$B1\"},{\"sha\":\"$M\"}]"
put "$R/commits/$B1/check-runs?filter=latest&per_page=100&page=1" <<< '{"check_runs":[]}'
put "$R/commits/$B1/status?per_page=100&page=1" <<< '{"statuses":[]}'
put "$R/actions/runs?head_sha=$B1&per_page=100&page=1" <<< '{"workflow_runs":[]}'

schema=$root/docs/design/pr-verdict/evidence.schema.json
validate() { jq -r --slurpfile schema "$schema" -f "$root/scripts/json-schema-lite.jq" "$1"; }
run() { bash "$root/scripts/pr-evidence.sh" o/r 7 --profile "$work/profile.json" "$@"; }
export EVIDENCE_NOW=2026-11-30T13:00:00Z PROVEN_CICD_SHA=feedface

rc=0; API_CACHE=$work/cache run > "$work/ev.json" 2> "$work/ev.err" || rc=$?
[[ $rc == 0 ]] || { cat "$work/ev.err"; echo "FAIL: extractor rc=$rc"; exit 1; }
[[ -z $(validate "$work/ev.json") ]] || { validate "$work/ev.json"; echo 'FAIL: record violates its schema'; exit 1; }
ok 'record is schema-valid'
e() { jq -e "$1" "$work/ev.json" > /dev/null || { jq "${2:-.}" "$work/ev.json" | head -40; echo "FAIL: $1"; exit 1; }; }

e '.pull.files|length==2' && ok 'pagination: both pages of files read (Link rel=next)'
e '.pull.touches_gate_files|length==0' && ok 'a PR touching only a non-gate workflow reports no gate files'
e '.obs.head.build.state=="Pass" and .obs.base_tip.build.state=="Pass"' && ok 'pass observations on head and base tip'
e '.obs.head.test.state=="Fail" and .obs.head.test.signature.failed_count==1 and .obs.head.test.signature.strength=="strong" and .obs.head.test.signature.tests==["widget renders at <path> line <n>"] and (.obs.head.test.signature.messages|index("Process completed with exit code <n>.")|not)' '.obs.head.test' && ok 'strong signature: test identity masked (path, numbers), boilerplate and warnings excluded'
e '(.obs.head.test.signature.tests == .obs.base_tip.test.signature.tests) and (.obs.base_tip.test.signature.tests|length==1)' '.obs' && ok 'same failure on base tip masks to the SAME identity (17 vs 3, line 99 vs 42)'
e '.obs.head.test.signature.steps==["cargo test"]' && ok 'failing step name recorded'
e '.obs.head.partial.signature=={"failed_count":2,"strength":"weak","steps":["cargo test"],"messages":["not ok <n> - first failing case"],"tests":["first failing case"]}' '.obs.head.partial' && ok "incomplete signature: count 2 but one identity => weak (7208a2e: count must equal identities)"
e '.obs.head.slow.state=="Fail" and .obs.head.slow.signature.strength=="weak" and .obs.head.slow.signature.messages==[]' '.obs.head.slow' && ok 'weak signature: exit-code boilerplate alone is never an identity'
e '.obs.head.deploy=={"state":"Infra","infra_kind":"Billing","check_run_id":102}' '.obs.head.deploy' && ok 'billing annotation with zero steps => Infra Billing'
e '.obs.head.lint=={"state":"Infra","infra_kind":"StartupFailure"}' '.obs.head.lint' && ok 'startup_failure run attributes its (profile) context => Infra StartupFailure'
e '(.workflow_runs.head|map(select(.startup_failure)|.id)|sort)==[900,901]' '.workflow_runs.head' && ok 'zero-job failed run is treated as start failure (PRR-1), as is conclusion startup_failure'
e '.obs.base_nearest.build.sha=="'"$T"'" and .obs.base_nearest.test.obs.state=="Fail"' '.obs.base_nearest' && ok 'nearest completed base observation found (walk from tip)'
e '.obs.base_nearest.slow==null and .obs.base_tip.slow.state=="Absent"' '.obs.base_nearest' && ok 'a context never observed on the base is null/Absent, not Pass (NeverOnBase evidence)'
e '.pull.changes_requested==true and .pull.approvals==0 and .pull.required_approvals==1 and .pull.requires_thread_resolution==true' '.pull' && ok 'review state: latest non-comment review per user, ruleset approval and thread-resolution rules'
e '.pull.review_threads=={"total":3,"unresolved":2,"truncated":false}' '.pull.review_threads' && ok 'review threads counted via the read-only GraphQL query'
e '.superseded_inputs.newer_duplicate_prs==[9] and .superseded_inputs.head_is_ancestor_of_tip==false and .superseded_inputs.tree_equals_base==false' '.superseded_inputs' && ok 'superseded inputs: newer PR from the same head branch, not ancestor, trees differ'
e '(.required|map(.context)|sort)==["build","deploy","lint","partial","slow","test"] and (.required[]|select(.context=="lint")|.sources)==["profile"]' '.required' && ok 'required set = ruleset contexts union profile entries, sources kept'
e '.evidence_at=="2026-11-30T13:00:00Z" and .proven_cicd_sha=="feedface"' && ok 'evidence_at and proven-cicd pin recorded'

# read-only: no non-GET call ever, no log or artifact endpoints
! grep -q 'WRITE ATTEMPT' "$CALLS"
! grep -Eq -- '-X (POST|PATCH|PUT|DELETE)|/logs|/artifacts|rerun' "$CALLS"
ok 'read-only: no write verb, no logs, no artifacts'

# 304: a second run against the same cache revalidates with If-None-Match and yields the same record
: > "$CALLS"
API_CACHE=$work/cache run > "$work/ev2.json" 2> /dev/null
cmp -s "$work/ev.json" "$work/ev2.json"
grep -q 'If-None-Match' "$CALLS"
ok '304: conditional re-run sends If-None-Match and reproduces the record byte for byte'

# null mergeable: two re-reads (10 s apart in production), then null is recorded, never guessed
put $R/pulls/7 <<< "{\"number\":7,\"state\":\"open\",\"draft\":false,\"title\":\"Fix widget\",\"user\":{\"login\":\"alice\",\"type\":\"User\"},\"labels\":[],\"mergeable\":null,\"mergeable_state\":\"unknown\",\"head\":{\"sha\":\"$H\",\"ref\":\"fix\",\"repo\":{\"full_name\":\"o/r\"}},\"base\":{\"ref\":\"main\"}}"
rm -f "$fx/$(key $R/pulls/7).n"; : > "$CALLS"
run > "$work/null.json" 2> /dev/null
jq -e '.pull.mergeable==null and .pull.mergeable_state=="unknown"' "$work/null.json" > /dev/null
[[ $(grep -c -- 'pulls/7$' "$CALLS") == 3 ]]
[[ -z $(validate "$work/null.json") ]]
ok 'null mergeable: read three times (initial + two re-reads), recorded as null, still schema-valid'
# ... and it settles when GitHub finishes computing
rm -f "$fx/$(key $R/pulls/7).n"
jq -c '.mergeable=true | .mergeable_state="clean"' "$fx/$(key $R/pulls/7).json" > "$fx/$(key $R/pulls/7).3.json"
run > "$work/settle.json" 2> /dev/null
jq -e '.pull.mergeable==true and .pull.mergeable_state=="clean"' "$work/settle.json" > /dev/null
ok 'null mergeable that settles on the second re-read is recorded as computed'

# A ruleset-only branch needs no admin-only classic protection read.
! grep -q 'branches/main/protection' "$CALLS"
ok 'explicitly disabled classic protection uses the readable rulesets'

put "$R/branches/main" <<< '{"protected":true,"protection":{"enabled":true}}'
rc=0; run > "$work/inaccessible.json" 2> "$work/inaccessible.err" || rc=$?
[[ $rc == 3 && ! -s $work/inaccessible.json ]]
grep -q 'cannot read repos/o/r/branches/main/protection' "$work/inaccessible.err"
ok 'an unavailable active classic rule refuses capture'
put "$R/branches/main/protection" <<< '{"url":"https://api.github.com/repos/o/r/branches/main/protection","required_status_checks":{"checks":[{"context":"classic-check","app_id":15368}]},"required_pull_request_reviews":{"required_approving_review_count":2},"required_conversation_resolution":{"enabled":true}}'
run > "$work/classic.json" 2> /dev/null
jq -e '(.required|any(.context=="classic-check" and .sources==["classic"])) and
  .pull.required_approvals==2 and .pull.requires_thread_resolution==true' "$work/classic.json" >/dev/null
ok 'active classic rules contribute status checks, approvals and conversation resolution'
put "$R/branches/main/protection" <<< '{"url":"https://api.github.com/repos/o/r/branches/main/protection","enforce_admins":{"enabled":true}}'
run --head-only > "$work/classic-admins.json" 2>/dev/null
jq -e 'all(.required[].sources[]; . != "classic")' "$work/classic-admins.json" >/dev/null
ok 'classic protection with no check or review sections preserves ruleset requirements'
put "$R/branches/main" <<< '{"protected":true,"protection":{"enabled":true,"required_status_checks":{"enforcement_level":"everyone","contexts":["classic-check"]}}}'
rc=0; run --head-only > "$work/disagreed-classic.json" 2> "$work/disagreed-classic.err" || rc=$?
[[ $rc == 3 && ! -s $work/disagreed-classic.json ]]
grep -q 'classic branch protection response malformed' "$work/disagreed-classic.err"
ok 'a full response missing enabled classic checks refuses capture'
put "$R/branches/main" <<< '{"protected":true,"protection":{"enabled":true}}'
put "$R/branches/main/protection" <<< '{"url":"https://api.github.com/repos/o/r/branches/main/protection","required_conversation_resolution":{"enabled":"unknown"}}'
rc=0; run --head-only > "$work/bad-classic.json" 2> "$work/bad-classic.err" || rc=$?
[[ $rc == 3 && ! -s $work/bad-classic.json ]]
grep -q 'classic branch protection response malformed' "$work/bad-classic.err"
ok 'malformed classic settings refuse capture'
put "$R/branches/main" <<< '{"protected":true,"protection":{"enabled":false}}'

# Advisory receipts use the current head, never historical verdict evidence.
: > "$CALLS"
run --head-only > "$work/head-only.json" 2>/dev/null
jq -e '.obs.head.build.state=="Pass" and .base.tip!=null and .obs.base_tip==null and
  .obs.merge_base==null and .obs.base_nearest=={} and .workflow_runs.base_tip==[]' "$work/head-only.json" >/dev/null
! grep -Fq "commits?sha=$T" "$CALLS"
ok 'head-only capture keeps policy but omits unrelated historical observations'

# GraphQL refused (cloud sessions): record the reason, do not guess a thread count
GRAPHQL=refused run > "$work/nogql.json" 2> /dev/null
jq -e '.pull.review_threads==null and (.pull.review_threads_error|test("not available"))' "$work/nogql.json" > /dev/null
ok 'threads unreadable => null plus the reason, never an invented zero'

# unreadable evidence: exit 3 and NOTHING on stdout (no partial record)
rc=0; UNREADABLE="$R/pulls/7/reviews?per_page=100&page=1" run > "$work/part.json" 2> /dev/null || rc=$?
[[ $rc == 3 && ! -s $work/part.json ]]
ok 'an unreadable read fails closed: exit 3, empty stdout'
rc=0; RATE_LIMIT_ALL=1 API_MAX_ATTEMPTS=2 API_RETRY_BUDGET_SECONDS=1 run > "$work/rl.json" 2> /dev/null || rc=$?
[[ $rc == 3 && ! -s $work/rl.json ]]
ok 'rate limited past the retry budget: exit 3, empty stdout'
rc=0; bash "$root/scripts/pr-evidence.sh" bad 7 2> /dev/null || rc=$?; [[ $rc == 2 ]]
rc=0; bash "$root/scripts/pr-evidence.sh" o/r 0 2> /dev/null || rc=$?; [[ $rc == 2 ]]
ok 'usage errors exit 2'

# ---- the schema validator's own negative controls (a validator that accepts everything proves nothing) ----
neg() { # <name> <jq edit>
  jq "$2" "$work/ev.json" > "$work/neg.json"
  [[ -n $(validate "$work/neg.json") ]] || { echo "FAIL: validator accepted: $1"; exit 1; }
}
neg 'missing required member' 'del(.head)'
neg 'unexpected member' '. + {verdict: "READY"}'
neg 'wrong type' '.pr = "7"'
neg 'bad sha pattern' '.head.sha = "xyz"'
neg 'bad enum' '.obs.head.build.state = "Green"'
neg 'Fail without signature' '.obs.head.test |= del(.signature)'
neg 'Infra with unknown kind' '.obs.head.deploy.infra_kind = "Gremlins"'
neg 'const mismatch' '.schema = "proven/pr-evidence/v2"'
neg 'oneOf matches none' '.obs.head.build = {state: "Pass"}'
neg 'nested extra member' '.base.junk = 1'
ok 'validator rejects: missing, extra, wrong type, bad pattern, bad enum, Fail-without-signature, bad infra kind, const, oneOf-none, nested extra'
echo "pr-evidence: $pass groups ok"
