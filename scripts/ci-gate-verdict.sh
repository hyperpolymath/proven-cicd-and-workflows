#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
#
# ci-gate-verdict.sh — the pure verdict of the interim CI/gate. No network, no clock
# (the caller passes `now`), no writes except an optional summary file.
#
# Usage:
#   ci-gate-verdict.sh --profile F --repository OWNER/REPO --jobs F --workflow-runs F \
#     --gate-name NAME --context CTX --now EPOCH --timeout-minutes N [--summary FILE]
#
#   --profile        profiles/ci-gate/<owner>/<repo>.json (validated here, fail closed)
#   --jobs           JSON ARRAY of the jobs (filter=latest) of the kept workflow runs of the
#                    head SHA; each job carries `.run = {id, name, status}` of its run
#   --workflow-runs  JSON ARRAY of every workflow run of the head SHA (all pages); the kept
#                    runs are chosen here by profiles/ci-gate/select-runs.jq
#   --gate-name      the gate's own workflow name; its runs are ignored
#   --context        the commit-status context the gate publishes (may not be in the list)
#   --summary FILE   write a longer markdown account (the step summary) there
#
# Output (stdout, two lines):   state=<success|pending|failure>   description=<=140 chars>
# Exit code:  0 success · 3 pending · 1 failure (and EVERY error: bad usage, unreadable or
# invalid input, jq failure). There is no code for "cannot tell"; cannot tell is failure.
#
# Rules (A3 law: no pass on absence). Only GitHub Actions jobs are read; third-party checks
# (SonarCloud, CodeRabbit, ...) are out of scope. Kept runs: the gate's own runs dropped,
# the newest run per (workflow_id, event). A profile entry is an identity {job, workflow}: it
# is satisfied only if a kept run with that workflow `path` exists (an `@<ref>` suffix after the
# .yml/.yaml file name of a run path is ignored) and EVERY job of that exact
# name in those runs is completed/success; never one picked by max id. Two producers of one
# display name are two entries, both required. A missing run or job is reported as
# `<workflow file>:<job>`.
#  a. A required-name job completed with any conclusion but success (failure, cancelled,
#     timed_out, skipped, neutral, action_required, stale, null, ...) => failure at once.
#  b. Else if ANY workflow run of the commit but the gate's own (kept or superseded, so a
#     rerun of an older run counts) is still queued/in_progress/waiting/requested/pending
#     => pending (even if every name already has a passing job: a later producer of the same
#     name may still fail), and failure once any ACTIVE run is older than the timeout, each run
#     measured from its OWN start (`run_started_at`, else `created_at`), never from the oldest run
#     of the commit: a head that stays unchanged for days must not time out a scheduled run that
#     started minutes ago (owner ruling 2026-12-16). Completed runs never time out. Job verdicts
#     still come only from the kept runs' latest-attempt jobs.
#  c. Else nothing is active: a required name with no job => failure ("never reported");
#     a required name with a job that never completed => failure; otherwise success.
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)

fail() { # <description> — print a failure verdict and stop
  local d=$1
  ((${#d} > 140)) && d="${d:0:139}…"
  printf 'state=failure\ndescription=%s\n' "$d"
  exit 1
}

profile='' repository='' jobs='' wruns='' gate='' context='' now='' timeout='' summary='' baseev=''
while [[ $# -gt 0 ]]; do
  [[ $# -ge 2 ]] || fail 'ci-gate: usage error (option without a value)'
  case $1 in
    --profile) profile=$2 ;; --repository) repository=$2 ;; --jobs) jobs=$2 ;;
    --workflow-runs) wruns=$2 ;; --gate-name) gate=$2 ;; --context) context=$2 ;;
    --now) now=$2 ;; --timeout-minutes) timeout=$2 ;; --summary) summary=$2 ;; --base-evidence) baseev=$2 ;;
    *) fail 'ci-gate: usage error (unknown option)' ;;
  esac
  shift 2
done
command -v jq >/dev/null || fail 'ci-gate: jq is unavailable'
for v in profile repository jobs wruns gate context now timeout; do
  [[ -n ${!v} ]] || fail "ci-gate: usage error (missing --$v)"
done
[[ $now =~ ^[0-9]+$ && $timeout =~ ^[1-9][0-9]*$ ]] || fail 'ci-gate: usage error (now/timeout must be integers)'
[[ -f $profile && -f $jobs && -f $wruns ]] || fail 'ci-gate: an input file is missing'
bash "$ROOT/scripts/validate-ci-gate-profile.sh" "$profile" "$repository" "$context" >/dev/null 2>&1 \
  || fail 'ci-gate: profile missing, malformed, for another repository, or names the gate itself'
jq -es 'length == 1 and (.[0] | type == "array")' "$jobs" >/dev/null 2>&1 || fail 'ci-gate: jobs are not a JSON array'
jq -es 'length == 1 and (.[0] | type == "array")' "$wruns" >/dev/null 2>&1 || fail 'ci-gate: workflow runs are not a JSON array'

keptf=$(mktemp) || fail 'ci-gate: cannot create a temporary file'
trap 'rm -f "$keptf"' EXIT

# Differential evidence (S6, design 3.8 Option 1): OPTIONAL and used only when the profile says
# "differential": true. Absent, the gate stays absolute. Present but malformed: failure (fail closed),
# never silently ignored. Shape (written by the publisher from the API, never by a PR):
#   {"base_ref":"main","base_sha":<40 hex>,"strict":true|false,"unreadable":true|false,
#    "entries":{"<workflow file>:<job>": {"head":SIG,"base":{"state":"failure|success|...","sig":SIG,"red_since":EPOCH|null}}}}
#   SIG = {"failed_count":int|null,"tests":[string]}
evf=$(mktemp) || fail 'ci-gate: cannot create a temporary file'
trap 'rm -f "$keptf" "$evf"' EXIT
if [[ -n $baseev ]]; then
  [[ -f $baseev ]] || fail 'ci-gate: base evidence file is missing'
  # ONE document, validated whole and then used as that same document: slurped, so a second document (valid or
  # not) is refused instead of being read by -e as the last and by the evaluator as the first. Every entry must
  # have the schema shape: a SIG has a numeric-or-null failed_count and a tests array of strings; anything else is
  # malformed evidence, never silently ignored. Absent entries and weak signatures (failed_count null) are valid.
  jq -s -e 'def sig: type == "object" and (.failed_count | . == null or type == "number") and (.tests | type == "array" and all(.[]; type == "string"));
            def entry: type == "object" and (.head | sig) and (.base | type == "object" and (.state | type == "string") and (.sig | sig) and (.red_since | . == null or type == "number"));
            length == 1 and (.[0] | type == "object" and (.base_sha | type == "string" and test("^[0-9a-f]{40}$")) and (.base_ref | type == "string" and length > 0)
              and (.strict | type == "boolean") and (.unreadable | type == "boolean") and (.entries | type == "object" and all(.[]; entry)))' "$baseev" >/dev/null 2>&1 \
    || fail 'ci-gate: base evidence is malformed; no inheritance can be shown'
  jq -c . "$baseev" > "$evf" || fail 'ci-gate: cannot read the base evidence'
else
  echo null > "$evf"
fi
# A file, not an argument: real workflow runs are large and would overflow the argument list.
jq --arg gate "$gate" -f "$ROOT/profiles/ci-gate/select-runs.jq" "$wruns" > "$keptf" 2>/dev/null \
  || fail 'ci-gate: workflow runs are malformed'

result=$(jq -n --slurpfile profile "$profile" --slurpfile jb "$jobs" --slurpfile keptw "$keptf" --slurpfile wr "$wruns" --slurpfile evw "$evf" --arg gate "$gate" \
  --argjson now "$now" --argjson timeout "$timeout" '
  def active: ["queued", "in_progress", "waiting", "requested", "pending"];
  def names($a): $a | join(", ");
  $profile[0].checks as $req |
  $keptw[0] as $kept |
  # An entry is {job, workflow}: its jobs are those named `job` in the kept runs whose path is `workflow`.
  # GitHub may report a run path as `.github/workflows/build.yml@main`: a `@<ref>` after the .yml/.yaml
  # file name is stripped from the RUN side only (profile entries are validated to carry none).
  ($req | map(. as $e |
     ([$kept[] | select(((.path // "") | sub("(?<f>\\.ya?ml)@.*$"; "\(.f)")) == $e.workflow) | .id]) as $ids |
     {name: (($e.workflow | sub("^.*/"; "")) + ":" + $e.job),
      jobs: [$jb[0][] | select(.name == $e.job and (.run.id as $r | $ids | index($r) != null))]} | . + {
     bad: [.jobs[] | select(.status == "completed" and .conclusion != "success") | (.conclusion // "no conclusion")],
     open: [.jobs[] | select(.status != "completed")]
   })) as $rows |
  # --- differential inheritance (design 3.8 Option 1, 7208a2e signatures) ---------------------------------
  # A failed required identity is INHERITED only when ALL hold: the profile says differential, the evidence
  # says the ruleset is strict and the base was readable, every failed job of the identity concluded `failure`
  # (never cancelled, skipped, timed_out: those are not a red base), the identity is red at the base tip, BOTH
  # signatures are complete (a reported failing-test count n > 0 and exactly n distinct named tests), the head
  # failing tests are a SUBSET of those of the base, and the base has been red for at most 7 days (the base-red budget).
  # Anything else blocks, as before: a weak or incomplete signature never establishes inheritance.
  ($evw[0]) as $ev |
  def complete($s): $s != null and ($s.failed_count | type) == "number" and $s.failed_count > 0
    and (($s.tests | type) == "array") and ($s.tests | all(.[]; type == "string"))
    and (($s.tests // []) | length) == $s.failed_count and (($s.tests // []) | unique | length) == $s.failed_count;
  def inherits($e): $e != null and $e.base != null and $e.base.state == "failure" and complete($e.head) and complete($e.base.sig)
    and (($e.head.tests - $e.base.sig.tests) | length) == 0
    and (($e.base.red_since | type) == "number") and ($now - $e.base.red_since) >= 0 and ($now - $e.base.red_since) <= 604800;
  (($profile[0].differential == true) and ($ev != null) and ($ev.strict == true) and ($ev.unreadable == false)) as $diffOn |
  ($rows | map(select(.bad | length > 0))) as $failedAll |
  ($failedAll | map(select($diffOn and ((.bad | unique) == ["failure"]) and inherits($ev.entries[.name])))) as $inherited |
  ($failedAll | map(select(.name as $n | ($inherited | map(.name) | index($n)) == null))) as $failed |
  ($rows | map(select(.jobs | length == 0)) | map(.name)) as $missing |
  ($rows | map(select(.open | length > 0)) | map(.name)) as $unfinished |
  [$wr[0][] | select(.name != $gate) | select(.status as $s | active | index($s))] as $running |
  ($running | map(.name) | unique) as $runningNames |
  # Fail closed on malformed data: every kept or active run must carry a parseable start, even a completed one that is never aged.
  ($kept + $running | map((.run_started_at // .created_at) | fromdateiso8601) | length) as $parsedRuns |
  # Each ACTIVE run is aged from its OWN start (run_started_at, else created_at), not from the oldest run of the commit.
  ($running | map(. + {age: (($now - ((.run_started_at // .created_at) | fromdateiso8601)) / 60 | floor)})) as $aged |
  ($aged | map(select(.age >= $timeout))) as $overdue |
  ($overdue | map(select(.status != "in_progress")) | map(.name) | unique) as $overdueNotStarted |
  ($overdue | map(.name) | unique) as $overdueNames |
  (if ($aged | length) > 0 then ($aged | map(.age) | max) else null end) as $age |
  (if ($failed | length) > 0 then
     {state: "failure", description: ("failed: " + ($failed | map(.name + " (" + (.bad | unique | join("/")) + ")") | join(", ")))}
   elif ($running | length) > 0 and ($overdue | length) == 0 then
     {state: "pending", description: ("waiting for " + ($running | length | tostring) + " workflow runs: " + names($runningNames))}
   elif ($overdueNotStarted | length) > 0 then
     {state: "failure", description: ("stalled: never started within " + ($timeout | tostring) + " min: " + names($overdueNotStarted))}
   elif ($overdue | length) > 0 then
     {state: "failure", description: ("timed out after " + ($timeout | tostring) + " min: " + names($overdueNames))}
   elif ($missing | length) > 0 then
     {state: "failure", description: ("never reported: " + names($missing))}
   elif ($unfinished | length) > 0 then
     {state: "failure", description: ("never completed: " + names($unfinished))}
   elif ($inherited | length) > 0 then
     {state: "success", description: ("inherited: " + ($inherited | map(.name) | join(", ")) + " red on " + $ev.base_ref + "@" + ($ev.base_sha | .[0:7]))}
   else
     {state: "success", description: ("all " + ($req | length | tostring) + " required checks passed")}
   end) as $v |
  ($v | .description |= (if length > 140 then .[0:139] + "…" else . end)) + {summary: (
    "## " + $v.state + "\n\n" + $v.description + "\n\n| required check | jobs (workflow run: status/conclusion) |\n|---|---|\n" +
    ($rows | map("| " + .name + " | " +
      (if (.jobs | length) == 0 then "never reported"
       else (.jobs | map((.run.name // "?") + ": " + (.status) + "/" + (.conclusion // "-")) | join(", ")) end) + " |") | join("\n")) +
    (if ($inherited | length) > 0 then "\n\nInherited (red on the base, not caused by this pull request; design 3.8): " + ($inherited | map(.name) | join(", ")) + " judged against " + $ev.base_ref + "@" + $ev.base_sha + "." else "" end) +
    (if ($profile[0].differential == true) and ($diffOn | not) then "\n\nDifferential mode is on for this repository but inheritance was NOT applied (no evidence, evidence says the base was unreadable, or the ruleset is not strict): the gate is absolute." else "" end) +
    "\n\nWorkflow runs read: " + ($kept | length | tostring) + ", still active: " + ($running | length | tostring) +
    (if $age != null then "; oldest active run is " + ($age | tostring) + " min old (timeout " + ($timeout | tostring) + ")." else "." end) +
    "\n\nOnly GitHub Actions jobs of the latest attempt are counted; every job of a required identity (workflow file and job name) must succeed; skipped and neutral are not passes. Third-party checks are out of scope.\n")}
' 2>/dev/null) || fail 'ci-gate: verdict evaluation failed on malformed job or workflow run data'

state=$(jq -r .state <<<"$result") || fail 'ci-gate: verdict evaluation failed'
desc=$(jq -r .description <<<"$result") || fail 'ci-gate: verdict evaluation failed'
[[ -z $summary ]] || jq -r .summary <<<"$result" > "$summary" || fail 'ci-gate: cannot write the summary'
printf 'state=%s\ndescription=%s\n' "$state" "$desc"
case $state in success) exit 0 ;; pending) exit 3 ;; *) exit 1 ;; esac
