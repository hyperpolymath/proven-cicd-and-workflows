#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
#
# ci-gate-base-evidence.sh - the evidence the differential verdict needs (W49 S6 part 2; docs/CI-GATE.adoc,
# "Differential mode"). Called by ci-gate-publish.sh each round, only for a profile with "differential": true.
# READ-ONLY: every request is a GET through the gate's REST layer (conditional, paged, rate-limit aware); no
# log, no artifact. It writes $WORK/base-evidence.json for `ci-gate-verdict.sh --base-evidence`.
#
# Environment: REPO HEAD_SHA CONTEXT GATE_NAME PROFILE SUITE WORK CI_GATE_STATUS_LIB
#   WORK holds jobs.json, kept-runs.json and check-runs.json of the head (the publisher wrote them this round).
#   CI_GATE_NOW (test hook), BASE_WALK_LIMIT (default 30).
# Exit: 0 evidence written (it may say unreadable:true, which the verdict treats as "gate stays absolute");
#       3 nothing to do (not a differential profile, no failed identity, or the head IS the base tip);
#       2 the API was unavailable or rate limited (the publisher writes pending, never failure);
#       1 usage or tool error (the publisher proceeds WITHOUT evidence: absolute, fail closed).
#
# What it decides, and what it refuses to guess:
#  * The base is the DEFAULT branch tip. A head that is the tip itself, or a repository whose ruleset does not
#    require CONTEXT with strict_required_status_checks_policy=true, gets strict=false: no inheritance.
#  * Per failed identity {workflow, job}: head and base-tip signatures from the check run's title and summary
#    and its failure annotations, by profiles/ci-gate/signature.jq (the ONE rule, shared with pr-evidence.sh).
#    More than one failing job in one identity on either side (a matrix) is an incomplete signature: no
#    inheritance.
#  * red_since is the completion time of the OLDEST consecutive failing observation of the identity walking back
#    from the tip, at most BASE_WALK_LIMIT commits. If the walk meets no passing or absent commit, or meets an
#    unfinished, cancelled or skipped one, red_since is null: the base-red age counts as EXPIRED (owner ruling
#    2026-11-30: fail closed).
set -uo pipefail
for v in REPO HEAD_SHA CONTEXT GATE_NAME PROFILE SUITE WORK CI_GATE_STATUS_LIB; do
  [[ -n ${!v:-} ]] || { echo "ci-gate-base-evidence: $v is not set" >&2; exit 1; }
done
command -v jq > /dev/null || { echo 'ci-gate-base-evidence: jq is required' >&2; exit 1; }
# shellcheck source=/dev/null
source "$CI_GATE_STATUS_LIB" && declare -F api_list api_request > /dev/null || { echo 'ci-gate-base-evidence: the REST layer is unreadable' >&2; exit 1; }
LIMIT=${BASE_WALK_LIMIT:-30}
[[ $LIMIT =~ ^[1-9][0-9]?$ ]] || { echo 'ci-gate-base-evidence: BASE_WALK_LIMIT must be 1 to 99' >&2; exit 1; }
out=$WORK/base-evidence.json
rm -f "$out"
jq -e '.differential == true' "$PROFILE" > /dev/null 2>&1 || exit 3
mkdir -p "$WORK/base" || exit 1
SEL=$SUITE/profiles/ci-gate/select-runs.jq JOIN=$SUITE/profiles/ci-gate/join-checks.jq SIG=$SUITE/profiles/ci-gate/signature.jq
[[ -f $SEL && -f $JOIN && -f $SIG ]] || { echo 'ci-gate-base-evidence: a suite jq file is missing' >&2; exit 1; }

unreadable() { # <why>: evidence that says so; the verdict then stays absolute
  echo "ci-gate-base-evidence: $1; no inheritance" >&2
  jq -n --arg base_sha "${T:-$(printf '0%.0s' {1..40})}" --arg ref "${default:-unknown}" \
    '{base_ref: $ref, base_sha: $base_sha, strict: false, unreadable: true, entries: {}}' > "$out"
  exit 0
}
rd() { # <path with ?query> <selector> <file>: all pages into the file; 2 unavailable (exit), other error -> unreadable
  local rc=0
  api_list "$1" "$2" > "$3" 2> "$WORK/base/err" || rc=$?
  ((rc != 2)) || { cat "$WORK/base/err" >&2; exit 2; }
  ((rc == 0)) || unreadable "cannot read $1"
}

# 1. the identities that failed on the head (only conclusion failure can be inherited; the verdict re-checks)
jq -c --slurpfile jobs "$WORK/jobs.json" --slurpfile kept "$WORK/kept-runs.json" '
  .checks[] as $e
  | ($kept[0] | map(select(((.path // "") | sub("(?<f>\\.ya?ml)@.*$"; "\(.f)")) == $e.workflow) | .id)) as $ids
  | [$jobs[0][] | select(.name == $e.job and (.run.id as $r | $ids | index($r) != null))] as $js
  | select(any($js[]; .status == "completed" and .conclusion == "failure"))
  | {key: (($e.workflow | sub("^.*/"; "")) + ":" + $e.job), workflow: $e.workflow, job: $e.job,
     failing: [$js[] | select(.status == "completed" and .conclusion == "failure") | .id]}' "$PROFILE" > "$WORK/base/failed.jsonl" || exit 1
[[ -s $WORK/base/failed.jsonl ]] || exit 3

# 2. the default branch, its tip, and whether the ruleset makes inheritance safe (strict)
rc=0; api_request GET "repos/$REPO" || rc=$?
((rc != 2)) || exit 2
((rc == 0)) || unreadable "cannot read the repository"
default=$(jq -r '.default_branch // empty' "$API_BODY"); [[ -n $default ]] || unreadable 'no default branch'
edef=$(jq -rn --arg v "$default" '$v|@uri')
rc=0; api_request GET "repos/$REPO/commits/$edef" || rc=$?
((rc != 2)) || exit 2
((rc == 0)) || unreadable "cannot read the tip of $default"
T=$(jq -r '.sha // empty' "$API_BODY"); [[ $T =~ ^[0-9a-f]{40}$ ]] || unreadable 'the tip of the default branch is malformed'
[[ $T != "$HEAD_SHA" ]] || exit 3
rd "repos/$REPO/rules/branches/$edef?per_page=100" '.' "$WORK/base/rules.json"
strict=$(jq -r --arg c "$CONTEXT" 'any(.[]; .type == "required_status_checks" and any(.parameters.required_status_checks[]?; .context == $c) and .parameters.strict_required_status_checks_policy == true)' "$WORK/base/rules.json") || unreadable 'the ruleset answer is malformed'

# 3. walk the default branch back from the tip
rd "repos/$REPO/commits?sha=$T&per_page=$LIMIT" '.' "$WORK/base/commits.json"
mapfile -t shas < <(jq -r --argjson n "$LIMIT" '.[:$n] | .[].sha' "$WORK/base/commits.json")
((${#shas[@]} > 0)) || unreadable 'no commits on the default branch'
classify() { # <index> -> $WORK/base/class-<index>.json {key: {state, ids, completed_at}}
  local i=$1 sha=${shas[$1]}
  rd "repos/$REPO/actions/runs?head_sha=$sha&per_page=100" '.workflow_runs' "$WORK/base/runs-$i.json"
  rd "repos/$REPO/commits/$sha/check-runs?filter=latest&per_page=100" '.check_runs' "$WORK/base/checks-$i.json"
  jq --arg gate "$GATE_NAME" -c -f "$SEL" "$WORK/base/runs-$i.json" > "$WORK/base/kept-$i.json" || unreadable 'base runs are malformed'
  jq -n -c --slurpfile runs "$WORK/base/kept-$i.json" --slurpfile checks "$WORK/base/checks-$i.json" -f "$JOIN" > "$WORK/base/jobs-$i.json" || unreadable 'base check runs are malformed'
  jq -s -c --slurpfile jobs "$WORK/base/jobs-$i.json" --slurpfile kept "$WORK/base/kept-$i.json" --slurpfile checks "$WORK/base/checks-$i.json" '
    map({(.key): (
      .workflow as $w | .job as $j
      | ($kept[0] | map(select(((.path // "") | sub("(?<f>\\.ya?ml)@.*$"; "\(.f)")) == $w) | .id)) as $ids
      | [$jobs[0][] | select(.name == $j and (.run.id as $r | $ids | index($r) != null))] as $js
      | ([$js[] | select(.status == "completed" and .conclusion == "failure")]) as $bad
      | (if ($js | length) == 0 then "absent"
         elif any($js[]; .status != "completed") then "unknown"
         elif ($js | all(.conclusion == "success")) then "passing"
         elif ($bad | length) > 0 and ($js | all(.conclusion == "success" or .conclusion == "failure")) then "failing"
         else "unknown" end) as $st
      | {state: $st, ids: [$bad[] | .id],
         completed_at: ([$bad[] | .id as $id | $checks[0][] | select(.id == $id) | .completed_at // empty] | sort | first)})}) | add' "$WORK/base/failed.jsonl" > "$WORK/base/class-$i.json" || unreadable 'cannot classify the base'
}
classify 0
declare -A onset resolved
n=${#shas[@]}
for ((i = 1; i < n; i++)); do
  # stop when every failed identity has met a non-failing commit
  all=$(jq -s -c --argjson done "$(for k in "${!resolved[@]}"; do printf '%s\n' "$k"; done | jq -R . | jq -s -c .)" '[.[].key] | all(. as $k | $done | index($k) != null)' "$WORK/base/failed.jsonl")
  [[ $all == true ]] && break
  classify "$i"
done
# per identity: tip state, and the oldest consecutive failing observation, or null (expired)
red_since() { # <key> -> epoch seconds or "null"
  local key=$1 i last='' st
  for ((i = 0; i < n; i++)); do
    [[ -f $WORK/base/class-$i.json ]] || { echo null; return; }   # the walk stopped before the identity resolved
    st=$(jq -r --arg k "$key" '.[$k].state' "$WORK/base/class-$i.json")
    case $st in
      failing) last=$(jq -r --arg k "$key" '.[$k].completed_at // empty' "$WORK/base/class-$i.json") ;;
      passing | absent) [[ -n $last ]] && { jq -rn --arg t "$last" '$t | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601' 2> /dev/null || echo null; return; }; echo null; return ;;
      *) echo null; return ;;   # unknown / cancelled / skipped: the onset cannot be shown
    esac
  done
  echo null   # all failing to the limit: the onset is older than the walk
}
sigof() { # <check run ids json> <check-runs file> -> {failed_count, tests}: complete only for exactly ONE failing job
  local ids=$1 cr=$2 id ann outstr
  [[ $(jq length <<< "$ids") == 1 ]] || { echo '{"failed_count":null,"tests":[]}'; return; }
  id=$(jq -r '.[0]' <<< "$ids")
  rd "repos/$REPO/check-runs/$id/annotations?per_page=100" '.' "$WORK/base/ann.json"
  outstr=$(jq -r --argjson id "$id" '[.[] | select(.id == $id)][0].output | ((.title // "") + " " + (.summary // ""))' "$cr")
  jq -n --argjson ann "$(cat "$WORK/base/ann.json")" --argjson steps '[]' --argjson zero null --arg out "$outstr" -f "$SIG" | jq -c '{failed_count, tests}'
}
entries='{}'
while IFS= read -r row; do
  key=$(jq -r .key <<< "$row")
  hsig=$(sigof "$(jq -c .failing <<< "$row")" "$WORK/check-runs.json")
  bstate=$(jq -r --arg k "$key" '.[$k].state' "$WORK/base/class-0.json")
  if [[ $bstate == failing ]]; then
    bsig=$(sigof "$(jq -c --arg k "$key" '.[$k].ids' "$WORK/base/class-0.json")" "$WORK/base/checks-0.json")
    since=$(red_since "$key")
  else bsig='{"failed_count":null,"tests":[]}'; since=null; fi
  [[ $bstate == failing ]] && bout=failure || bout=$bstate
  entries=$(jq -c --arg k "$key" --argjson h "$hsig" --arg bs "$bout" --argjson bsig "$bsig" --argjson since "$since" \
    '. + {($k): {head: $h, base: {state: $bs, sig: $bsig, red_since: $since}}}' <<< "$entries")
done < "$WORK/base/failed.jsonl"
jq -n -c --arg ref "$default" --arg sha "$T" --argjson strict "$strict" --argjson entries "$entries" \
  '{base_ref: $ref, base_sha: $sha, strict: $strict, unreadable: false, entries: $entries}' > "$out" || exit 1
exit 0
