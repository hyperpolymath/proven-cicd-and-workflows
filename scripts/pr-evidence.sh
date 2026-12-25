#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
#
# pr-evidence.sh - read-only evidence record for ONE pull request (CI programme W49, work package S1;
# docs/design/CI-PROGRAMME-2026-W49.adoc sections 3.2 and Appendix A). It collects facts. It derives
# NO verdict: the verdict function (S3, squabble-core) reads this record and nothing else.
#
# Usage: bash scripts/pr-evidence.sh OWNER/REPO PR_NUMBER [--producers FILE] [--profile FILE] [--head-only]
# Output: one JSON document on stdout, valid against docs/design/pr-verdict/evidence.schema.json.
# Exit: 0 record written; 2 usage or tool error; 3 evidence could not be read (API refusal, rate limit
# past the retry budget, malformed answer). A partial record is never printed: absence of evidence is
# not evidence of health.
#
# Read-only by construction: every request is a GET through ci-gate-api.sh (conditional reads, Link
# page walking, bounded rate-limit back-off), except the single review-thread read, a GraphQL query
# (a POST that cannot change anything). No log, no artifact and no job log text is fetched: logs can
# hold secrets. Annotation MESSAGES are kept (masked), never log lines.
#
# Optional inputs:
#   --producers FILE   JSON {"<context>": {"workflow": ".github/workflows/x.yml", "exists": true,
#                      "conditional": false}} built from a checkout of the base (Appendix A step 9).
#                      Without it `producers` is null and the verdict cannot say Phantom or TriggerGap.
#   --profile FILE     a profiles/ci-gate profile (default: this repository's profile for REPO, if any).
#   --head-only        omit base-side workflow observations for advisory readiness. Keep base identity and policy.
# Environment:
#   PROVEN_CICD_SHA      the proven-cicd commit whose profile and template were used (recorded)
#   EVIDENCE_NOW         test hook: the evidence_at timestamp (default: now, UTC)
#   TIMEOUT_MINUTES      Pending older than this is Infra Timeout (default 180, the gate's default)
#   RELEASE_BRANCHES     comma list of declared release branches (default none)
#   MERGEABLE_RETRY_SLEEP seconds between the two re-reads of a null `mergeable` (default 10)
#   BASE_WALK_LIMIT      commits walked back from the base tip for the nearest completed observation (default 30)
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
usage() { echo 'usage: pr-evidence.sh OWNER/REPO PR_NUMBER [--producers FILE] [--profile FILE] [--head-only]' >&2; exit 2; }
[[ $# -ge 2 && $1 =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ && $2 =~ ^[1-9][0-9]*$ ]] || usage
repo=$1 number=$2; shift 2
producers_file='' profile_file='' head_only=false
while (($#)); do
  case $1 in
    --producers) [[ $# -ge 2 && -f $2 ]] || usage; producers_file=$2; shift 2 ;;
    --profile) [[ $# -ge 2 && -f $2 ]] || usage; profile_file=$2; shift 2 ;;
    --head-only) head_only=true; shift ;;
    *) usage ;;
  esac
done
for tool in gh jq; do command -v "$tool" > /dev/null || { echo "$tool is required" >&2; exit 2; }; done

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
# shellcheck source=scripts/ci-gate-api.sh
source "$ROOT/scripts/ci-gate-api.sh"

TIMEOUT_MINUTES=${TIMEOUT_MINUTES:-180}
BASE_WALK_LIMIT=${BASE_WALK_LIMIT:-30}
[[ $TIMEOUT_MINUTES =~ ^[1-9][0-9]{0,5}$ && $BASE_WALK_LIMIT =~ ^[1-9][0-9]?$ ]] || { echo 'TIMEOUT_MINUTES / BASE_WALK_LIMIT malformed' >&2; exit 2; }
now=${EVIDENCE_NOW:-$(date -u +%FT%TZ)}
enc() { jq -rn --arg v "$1" '$v|@uri'; }

die3() { echo "pr-evidence: $*" >&2; exit 3; }
# get PATH -> $API_BODY. Rate limit (2) and any other failure end the run with exit 3.
get() { local rc=0; api_request GET "$1" || rc=$?; ((rc == 0)) || die3 "cannot read $1 (rc $rc, HTTP ${API_CODE:-?})"; }
# list PATH(with ?query) SELECTOR -> array on stdout
list() { api_list "$1" "$2" || die3 "cannot read $1"; }
# get_opt PATH -> prints body, or "null" on HTTP 404 (a legitimate absence, e.g. deleted base branch).
get_opt() {
  local rc=0; api_request GET "$1" || rc=$?
  if ((rc == 0)); then cat "$API_BODY"; return 0; fi
  if [[ ${API_CODE:-} == 404 ]]; then echo null; return 0; fi
  die3 "cannot read $1 (rc $rc, HTTP ${API_CODE:-?})"
}

# ---- repository, pull request, mergeability (null is re-read twice, then recorded as null) ----
get "repos/$repo"
default_branch=$(jq -er '.default_branch' "$API_BODY")
get "repos/$repo/pulls/$number"
cp "$API_BODY" "$WORK/pr.json"
for _ in 1 2; do
  [[ $(jq -r '.mergeable' "$WORK/pr.json") == null && $(jq -r '.state' "$WORK/pr.json") == open ]] || break
  "${CI_GATE_SLEEP:-sleep}" "${MERGEABLE_RETRY_SLEEP:-10}"
  # A conditional re-read would answer 304 with the same null: bypass the cache for this one path.
  rm -f "$API_CACHE"/*.etag
  get "repos/$repo/pulls/$number"; cp "$API_BODY" "$WORK/pr.json"
done
jq -e '.state == "open"' "$WORK/pr.json" > /dev/null || die3 "pull request $number is not open"
head=$(jq -er '.head.sha' "$WORK/pr.json")
base_ref=$(jq -er '.base.ref' "$WORK/pr.json")
ebase=$(enc "$base_ref")

base_commit=$(get_opt "repos/$repo/commits/$ebase")
if [[ $base_commit == null ]]; then
  base_exists=false tip='' tip_tree=''
else
  base_exists=true
  tip=$(jq -er '.sha' <<< "$base_commit")
  tip_tree=$(jq -er '.commit.tree.sha' <<< "$base_commit")
fi
get "repos/$repo/commits/$head"
head_tree=$(jq -er '.commit.tree.sha' "$API_BODY")

merge_base='' ahead=null behind=null cmp_status=null
if [[ $base_exists == true ]]; then
  get "repos/$repo/compare/$tip...$head?per_page=1"
  merge_base=$(jq -er '.merge_base_commit.sha' "$API_BODY")
  ahead=$(jq -er '.ahead_by' "$API_BODY") behind=$(jq -er '.behind_by' "$API_BODY")
  cmp_status=$(jq -c '.status' "$API_BODY")
fi

list "repos/$repo/pulls/$number/files?per_page=100" '.' | jq '[.[] | {filename, status}]' > "$WORK/files.json"
list "repos/$repo/pulls/$number/reviews?per_page=100" '.' > "$WORK/reviews.json"
list "repos/$repo/pulls?state=open&per_page=100" '.' > "$WORK/open-prs.json"

# ---- required set: ruleset contexts and classic protection (intent), plus the profile ----
list "repos/$repo/rules/branches/$ebase?per_page=100" '.' > "$WORK/rules.json"
get "repos/$repo/branches/$ebase"
# The branch response distinguishes explicitly disabled classic protection
# from an unavailable protection read. Rulesets are read separately above.
if jq -e '.protection.enabled == false' "$API_BODY" >/dev/null; then
  echo null > "$WORK/classic.json"
else
  summary_requires_checks=$(jq -c '
    .protection.required_status_checks // {} |
    ((.enforcement_level // "off") != "off" or
      ((.contexts // []) | length) > 0 or ((.checks // []) | length) > 0)
  ' "$API_BODY")
  get "repos/$repo/branches/$ebase/protection"
  jq -e --argjson expects_checks "$summary_requires_checks" '
    (.url | type == "string" and startswith("https://api.github.com/repos/") and endswith("/protection")) and
    (($expects_checks | not) or
      ((.required_status_checks.checks // []) | length) > 0 or
      ((.required_status_checks.contexts // []) | length) > 0) and
    (.required_status_checks | . == null or
      (type == "object" and ((.checks // []) | type == "array" and all(.[]; .context | type == "string")) and
        ((.contexts // []) | type == "array" and all(.[]; type == "string")))) and
    (.required_pull_request_reviews | . == null or
      (type == "object" and ((.required_approving_review_count // 0) | type == "number" and . >= 0 and floor == .))) and
    (.required_conversation_resolution | . == null or
      (type == "object" and (.enabled | type == "boolean")))
  ' "$API_BODY" >/dev/null || die3 'classic branch protection response malformed'
  cp "$API_BODY" "$WORK/classic.json"
fi
jq -n --slurpfile rules "$WORK/rules.json" --slurpfile classic "$WORK/classic.json" '
  $rules[0] as $rules | ($classic[0].required_status_checks // {}) as $prot |
  { contexts: ([ $rules[] | select(.type == "required_status_checks") as $r
        | $r.parameters.required_status_checks[]?
        | {context, source: "ruleset", ruleset_id: ($r.ruleset_id // null), integration_id: (.integration_id // null)} ]
      + [ ($prot.checks // [])[] | {context, source: "classic", ruleset_id: null, integration_id: (.app_id // null)} ]
      + [ $prot | select((.checks // []) == []) | (.contexts // [])[] | {context: ., source: "classic", ruleset_id: null, integration_id: null} ]),
    requires_thread_resolution: (($classic[0].required_conversation_resolution.enabled // false) or
      any($rules[]; .type == "required_review_thread_resolution" or
        (.type == "pull_request" and .parameters.required_review_thread_resolution == true))),
    required_approvals: ([($classic[0].required_pull_request_reviews.required_approving_review_count // 0),
      ($rules[] | select(.type == "pull_request") | .parameters.required_approving_review_count // 0)] | max) }' > "$WORK/policy.json"
if [[ -z $profile_file && -f $ROOT/profiles/ci-gate/$repo.json ]]; then profile_file=$ROOT/profiles/ci-gate/$repo.json; fi
if [[ -z $profile_file ]]; then
  # GitHub names are case-insensitive: with no exact-case file, exactly one case-insensitive match is used; two or more are not guessed between.
  shopt -s nullglob dotglob; ci_hits=()
  for ci_f in "$ROOT"/profiles/ci-gate/*/*.json; do
    ci_rel=${ci_f#"$ROOT"/profiles/ci-gate/}; ci_rel=${ci_rel%.json}
    [[ ${ci_rel,,} == "${repo,,}" ]] && ci_hits+=("$ci_f")
  done
  shopt -u nullglob dotglob
  [[ ${#ci_hits[@]} -ne 1 ]] || profile_file=${ci_hits[0]}
fi
if [[ -n $profile_file ]]; then
  jq -c '[.checks[] | {context: .job, source: "profile", ruleset_id: null, integration_id: null, workflow: .workflow}]' "$profile_file" > "$WORK/profile-ctx.json"
else echo '[]' > "$WORK/profile-ctx.json"; fi
jq -n --slurpfile pol "$WORK/policy.json" --slurpfile prof "$WORK/profile-ctx.json" '
  # A context is one entry; ruleset beats classic beats profile for provenance, and the sources are kept.
  ($pol[0].contexts + $prof[0]) | group_by(.context)
  | map({context: .[0].context, sources: (map(.source) | unique),
         ruleset_id: (map(.ruleset_id) | map(select(. != null)) | first // null),
         integration_id: (map(.integration_id) | map(select(. != null)) | first // null),
         profile_workflow: (map(.workflow // null) | map(select(. != null)) | first // null)})' > "$WORK/required.json"
jq -c '.[].context' "$WORK/required.json" > "$WORK/required.names"

# ---- observations: check runs (latest per name and app), statuses, workflow runs ----
# observe SHA -> $WORK/obs-SHA.json {check_runs:[], statuses:[], workflow_runs:[]}; cached per SHA.
observe() {
  local sha=$1 f="$WORK/obs-$1.json"
  [[ -f $f ]] && return 0
  # Large lists go through files, never argv (ARG_MAX).
  list "repos/$repo/commits/$sha/check-runs?filter=latest&per_page=100" '.check_runs' > "$f.cr"
  list "repos/$repo/commits/$sha/status?per_page=100" '.statuses' > "$f.st"
  list "repos/$repo/actions/runs?head_sha=$sha&per_page=100" '.workflow_runs' > "$f.wr"
  jq -n --slurpfile cr "$f.cr" --slurpfile st "$f.st" --slurpfile wr "$f.wr" '{check_runs: $cr[0], statuses: $st[0], workflow_runs: $wr[0]}' > "$f"
}
# failure_signature RUN_ID APP_SLUG -> JSON {strength, steps, messages, tests, zero_steps, infra} (masked).
failure_signature() {
  local id=$1 app=$2 out=${3:-} ann steps='[]' zero=null rc=0
  ann=$(api_list "repos/$repo/check-runs/$id/annotations?per_page=100" '.' 2> /dev/null) || rc=$?
  if ((rc != 0)); then echo '{"unreadable":true}'; return 0; fi
  if [[ $app == github-actions ]]; then
    if api_request GET "repos/$repo/actions/jobs/$id"; then
      steps=$(jq -c '[.steps[]? | select(.conclusion == "failure") | .name]' "$API_BODY")
      zero=$(jq -c '(.steps // []) | length == 0' "$API_BODY")
    fi
  fi
  jq -n --argjson ann "$ann" --argjson steps "$steps" --argjson zero "$zero" --arg out "$out" -f "$ROOT/profiles/ci-gate/signature.jq"
}
# observation_for SHA CONTEXT -> one obs object. Worst of the check runs / statuses of that name.
observation_for() {
  local sha=$1 ctx=$2 f="$WORK/obs-$1.json" cand sig id app state out
  cand=$(jq -c --arg c "$ctx" --arg now "$now" --argjson to "$TIMEOUT_MINUTES" '
    def ts: sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601;
    [ (.check_runs[] | select(.name == $c) | {kind: "check_run", id, app: (.app.slug // null), out: ((.output.title // "") + " " + (.output.summary // "")),
         s: (if .status != "completed" then "Pending"
             elif (.conclusion == "success" or .conclusion == "neutral") then "Pass"
             elif (.conclusion == "failure" or .conclusion == "timed_out") then "Fail"
             elif (.conclusion == "skipped" or .conclusion == "cancelled" or .conclusion == "action_required" or .conclusion == "stale") then "NotRun"
             else "Fail" end),
         since: (.started_at // null), conclusion}),
      (.statuses[] | select(.context == $c) | {kind: "status", id: null, app: null,
         s: (if .state == "success" then "Pass" elif .state == "pending" then "Pending" else "Fail" end),
         since: (.created_at // null), conclusion: .state}) ]
    | if length == 0 then null else . end' "$f")
  if [[ $cand == null ]]; then echo '{"state":"Absent"}'; return 0; fi
  # priority: Fail > Pending > NotRun > Pass
  state=$(jq -r 'map(.s) | if any(. == "Fail") then "Fail" elif any(. == "Pending") then "Pending" elif any(. == "NotRun") then "NotRun" else "Pass" end' <<< "$cand")
  case $state in
    Pass | NotRun)
      jq -c --arg s "$state" '{state: $s, source: (.[0].kind), conclusions: (map(.conclusion) | unique)}' <<< "$cand" ;;
    Pending)
      jq -c --arg now "$now" --argjson to "$TIMEOUT_MINUTES" '
        (map(select(.s == "Pending" and .since != null) | .since) | sort | first) as $since
        | if $since != null and (($now | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601) - ($since | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601)) > ($to * 60)
          then {state: "Infra", infra_kind: "Timeout", since: $since}
          else {state: "Pending", since: $since} end' <<< "$cand" ;;
    Fail)
      id=$(jq -r '[.[] | select(.s == "Fail" and .kind == "check_run")][0].id // empty' <<< "$cand")
      out=$(jq -r '[.[] | select(.s == "Fail" and .kind == "check_run")][0].out // ""' <<< "$cand")
      app=$(jq -r '[.[] | select(.s == "Fail" and .kind == "check_run")][0].app // ""' <<< "$cand")
      if [[ -z $id ]]; then echo '{"state":"Fail","source":"status","signature":{"failed_count":null,"strength":"weak","steps":[],"messages":[],"tests":[]}}'; return 0; fi
      sig=$(failure_signature "$id" "$app" "$out")
      if [[ $(jq -r '.unreadable // false' <<< "$sig") == true ]]; then
        jq -nc --argjson id "$id" '{state: "Infra", infra_kind: "RateLimited", check_run_id: $id}'
      elif [[ $(jq -r '.infra // ""' <<< "$sig") != "" ]]; then
        jq -nc --argjson id "$id" --argjson sig "$sig" '{state: "Infra", infra_kind: $sig.infra, check_run_id: $id}'
      else
        jq -nc --argjson id "$id" --argjson sig "$sig" '{state: "Fail", source: "check_run", check_run_id: $id, signature: ($sig | del(.zero_steps, .infra, .unreadable))}'
      fi ;;
  esac
}
# observations_at SHA -> {context: obs}
observations_at() {
  local sha=$1 ctx out='{}' o
  observe "$sha"
  while IFS= read -r ctx; do
    o=$(observation_for "$sha" "$(jq -r . <<< "$ctx")")
    out=$(jq -c --argjson k "$ctx" --argjson o "$o" '. + {($k): $o}' <<< "$out")
  done < "$WORK/required.names"
  printf '%s\n' "$out"
}
# workflow_runs_at SHA -> compact list; a startup_failure run has no check run, so it is kept here.
workflow_runs_at() {
  observe "$1"
  # A completed failed run with ZERO jobs never started (standards PRR-1): ask the jobs endpoint, one item.
  local runs id n zero='[]'
  runs=$(jq -c '[.workflow_runs | group_by(.workflow_id, .event) | .[] | max_by(.run_number, .run_attempt)]' "$WORK/obs-$1.json")
  while IFS= read -r id; do
    [[ -n $id ]] || continue
    get "repos/$repo/actions/runs/$id/jobs?per_page=1"
    n=$(jq -r '.total_count // (.jobs | length)' "$API_BODY")
    if [[ $n == 0 ]]; then zero=$(jq -c --argjson i "$id" '. + [$i]' <<< "$zero"); fi
  done < <(jq -r '.[] | select(.status == "completed" and .conclusion == "failure") | .id' <<< "$runs")
  jq -c --argjson zero "$zero" '[.[] | {id, name, path, event, status, conclusion, run_attempt, created_at,
             startup_failure: (.conclusion == "startup_failure" or (.id as $i | $zero | index($i) != null))}]' <<< "$runs"
}

head_obs=$(observations_at "$head")
head_runs=$(workflow_runs_at "$head")
tip_obs='null' tip_runs='[]' mb_obs='null' nearest='{}'
if [[ $base_exists == true && $head_only == false ]]; then
  tip_obs=$(observations_at "$tip"); tip_runs=$(workflow_runs_at "$tip")
  mb_obs=$(observations_at "$merge_base")
  # Nearest commit on the base chain tip..merge-base (bounded) with a COMPLETED observation of each context.
  # The commits list is not first-parent-only; for squash/rebase merge flows (this estate) it is the same chain.
  commits=$(api_list "repos/$repo/commits?sha=$tip&per_page=$BASE_WALK_LIMIT" '.' 2> /dev/null | jq -c --argjson n "$BASE_WALK_LIMIT" '.[:$n] | map(.sha)') || die3 'cannot walk base commits'
  while IFS= read -r ctx; do
    c=$(jq -r . <<< "$ctx"); found=null
    while IFS= read -r sha; do
      observe "$sha"
      o=$(observation_for "$sha" "$c")
      if [[ $(jq -r '.state' <<< "$o") =~ ^(Pass|Fail)$ ]]; then found=$(jq -nc --arg sha "$sha" --argjson o "$o" '{sha: $sha, obs: $o}'); break; fi
      [[ $sha == "$merge_base" ]] && break
    done < <(jq -r '.[]' <<< "$commits")
    nearest=$(jq -c --argjson k "$ctx" --argjson f "$found" '. + {($k): $f}' <<< "$nearest")
  done < "$WORK/required.names"
fi

# ---- review state and threads ----
jq -n --slurpfile rv "$WORK/reviews.json" '
  ($rv[0] | map(select(.state != "COMMENTED" and .state != "PENDING")) | group_by(.user.login) | map(max_by(.submitted_at)))
  | {changes_requested: any(.[]; .state == "CHANGES_REQUESTED"), approvals: ([.[] | select(.state == "APPROVED")] | length),
     reviewers: ([.[] | {login: .user.login, state}] | sort_by(.login))}' > "$WORK/review.json"
threads=null threads_error='"graphql read not attempted"'
owner=${repo%%/*} name=${repo##*/}
if gql=$(gh api graphql -f query='query($o:String!,$n:String!,$p:Int!){repository(owner:$o,name:$n){pullRequest(number:$p){reviewThreads(first:100){totalCount nodes{isResolved}}}}}' -f o="$owner" -f n="$name" -F p="$number" 2> "$WORK/gql.err"); then
  if jq -e '.data.repository.pullRequest.reviewThreads.nodes' <<< "$gql" > /dev/null 2>&1; then
    threads=$(jq -c '.data.repository.pullRequest.reviewThreads | {total: .totalCount, unresolved: ([.nodes[] | select(.isResolved | not)] | length), truncated: (.totalCount > (.nodes | length))}' <<< "$gql")
    threads_error=null
  else threads_error='"graphql answer lacked reviewThreads"'; fi
else threads_error=$(jq -Rsc '. | .[0:200]' "$WORK/gql.err"); fi

# ---- superseded inputs, gate-file contact ----
mapfile -t changed < <(jq -r '.[].filename' "$WORK/files.json")
touched_gate='[]'
if ((${#changed[@]})); then touched_gate=$({ bash "$ROOT/scripts/ci-gate-tamper-guard.sh" --match "${changed[@]}" 2> /dev/null || true; } | jq -Rsc 'split("\n") | map(select(length > 0))'); fi
[[ -n $touched_gate ]] || touched_gate='[]'

if [[ -n $producers_file ]]; then producers=$(jq -c . "$producers_file"); else producers=null; fi

jq -n \
  --arg schema 'proven/pr-evidence/v1' --arg repo "$repo" --argjson pr "$number" --arg now "$now" \
  --arg cicd "${PROVEN_CICD_SHA:-}" --arg default_branch "$default_branch" --arg release "${RELEASE_BRANCHES:-}" \
  --arg head "$head" --arg head_tree "$head_tree" --arg tip "$tip" --arg tip_tree "$tip_tree" --arg mb "$merge_base" \
  --argjson base_exists "$base_exists" --argjson ahead "$ahead" --argjson behind "$behind" --argjson cmp "$cmp_status" \
  --slurpfile prj "$WORK/pr.json" --slurpfile files "$WORK/files.json" --slurpfile review "$WORK/review.json" \
  --slurpfile policy "$WORK/policy.json" --slurpfile required "$WORK/required.json" --slurpfile open "$WORK/open-prs.json" \
  --argjson threads "$threads" --argjson threads_error "$threads_error" --argjson touched "$touched_gate" \
  --argjson head_obs "$head_obs" --argjson head_runs "$head_runs" --argjson tip_obs "$tip_obs" --argjson tip_runs "$tip_runs" \
  --argjson mb_obs "$mb_obs" --argjson nearest "$nearest" --argjson producers "$producers" --argjson to "$TIMEOUT_MINUTES" '
  # A start-failed workflow has no check run: its contexts are Absent. Say StartupFailure when the producer is known.
  def attr($runs): . as $m | ($required[0] | map({key: .context, value: (.producer.workflow // .profile_workflow)}) | from_entries) as $wf
    | reduce ($m | keys[]) as $c ($m; if .[$c].state == "Absent" and $wf[$c] != null and any($runs[]; .path == $wf[$c] and .startup_failure)
        then .[$c] = {state: "Infra", infra_kind: "StartupFailure"} else . end);
  $prj[0] as $p
  | ($p.title // "" | capture("(?i)\\bbump\\s+(?<dep>\\S+)").dep? // null) as $dep
  | ($p.user.type == "Bot" or (($p.user.login // "") | test("\\[bot\\]$"))) as $is_bot
  | { schema: $schema, repo: $repo, pr: $pr, evidence_at: $now,
      proven_cicd_sha: (if $cicd == "" then null else $cicd end),
      timeout_minutes: $to,
      head: {sha: $head, tree: $head_tree, ref: $p.head.ref, repo: ($p.head.repo.full_name // null)},
      base: {ref: $p.base.ref, exists: $base_exists, default_branch: $default_branch,
             is_default: ($p.base.ref == $default_branch),
             declared_release_branch: (($release | split(",")) | index($p.base.ref) != null),
             tip: (if $tip == "" then null else $tip end), tip_tree: (if $tip_tree == "" then null else $tip_tree end),
             merge_base: (if $mb == "" then null else $mb end), ahead_by: $ahead, behind_by: $behind, compare_status: $cmp},
      pull: {draft: $p.draft, author: $p.user.login, author_is_bot: $is_bot, title: $p.title,
             labels: ([$p.labels[].name] | sort), mergeable: $p.mergeable, mergeable_state: $p.mergeable_state,
             changes_requested: $review[0].changes_requested, approvals: $review[0].approvals, reviewers: $review[0].reviewers,
             required_approvals: $policy[0].required_approvals, requires_thread_resolution: $policy[0].requires_thread_resolution,
             review_threads: $threads, review_threads_error: $threads_error,
             files: $files[0], touches_gate_files: $touched, owner_acts: []},
      superseded_inputs: {
        head_is_ancestor_of_tip: (if $cmp == null then null else ($cmp == "behind" or $cmp == "identical") end),
        tree_equals_base: (if $tip_tree == "" then null else ($head_tree == $tip_tree) end),
        newer_duplicate_prs: [ $open[0][] | select(.number > $pr and .state == "open"
            and .head.ref == $p.head.ref and (.head.repo.full_name // "") == ($p.head.repo.full_name // "")) | .number ],
        newer_same_head_sha_prs: [ $open[0][] | select(.number > $pr and .head.sha == $head) | .number ],
        newer_bump_prs: (if $is_bot and $dep != null then [ $open[0][] | select(.number > $pr
            and ((.user.type == "Bot") or ((.user.login // "") | test("\\[bot\\]$")))
            and ((.title // "") | test("(?i)\\bbump\\s+" + ($dep | gsub("[^A-Za-z0-9]"; ".")) + "(\\s|$)"))) | .number ] else [] end)},
      required: ($required[0] | map(. + {producer: (if $producers == null then null else ($producers[.context] // {exists: false, conditional: false, workflow: null}) end)})),
      obs: {head: ($head_obs | attr($head_runs)), base_tip: (if $tip_obs == null then null else ($tip_obs | attr($tip_runs)) end), merge_base: $mb_obs, base_nearest: $nearest},
      workflow_runs: {head: $head_runs, base_tip: $tip_runs},
      producers: $producers,
      limitations: [
        "Evidence only; never permission to merge or bypass a required context.",
        "Head Absent means no check run or status of that name exists on the SHA: the verdict treats it as NotRun on the head and as no completed observation on the base.",
        "base_nearest walks the commits list from the base tip (bounded), not strictly first-parent; identical under squash and rebase merges.",
        "newer_same_head_sha_prs detects the same head SHA (hence tree); same tree under a different SHA is not detected.",
        "A signature message is the masked annotation text of failure-level annotations; boilerplate (exit code, cancelled) is never an identity.",
        "Snapshot is not atomic; re-fetch after any head, policy or upstream change."] }' > "$WORK/record.json"

jq -e . "$WORK/record.json" > /dev/null || die3 'assembled record is not valid JSON'
cat "$WORK/record.json"
