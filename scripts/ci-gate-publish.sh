#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
#
# ci-gate-publish.sh — read the commit, decide, and publish the CI/gate commit status.
# It talks to GitHub only through `gh` on PATH, so a stub can drive it (tests/ci-gate.sh).
#
# Environment (every value arrives through env:, never interpolated into a script):
#   REPO HEAD_SHA CONTEXT TIMEOUT_MINUTES GATE_NAME   what and where to publish
#   SUITE            directory holding scripts/, profiles/ fetched from the suite at one commit
#   CI_GATE_STATUS_LIB  the REST layer, written by ci-gate.yml ("Write the REST layer") from
#                    scripts/ci-gate-api.sh: every read goes through its api_list (conditional, paged,
#                    retried when rate limited), every status through its post_status
#   WORK             scratch directory (default: a fresh mktemp -d)
#   SERVER_URL RUN_ID WF_REPO WF_SHA                    for target_url and the step summary
#   CI_GATE_NOW      test hook: epoch seconds instead of `date +%s`
#   WAIT_SECONDS POLL_SECONDS  pull_request: keep polling while the verdict only means
#                    "not finished" (pending, never reported, never completed); 0 elsewhere
#   HANDOFF          pull_request only (default 0). 1 = an event-driven evaluator is known to exist on the default
#                    branch (scripts/ci-gate-handoff.sh: a `workflow_run` completed trigger AND the schedule sweep). Then a
#                    wait that is used up while runs are merely still ACTIVE does not fail: it writes `pending` ("still
#                    running; re-evaluated when each run completes") and exits 0, and the evaluator writes the verdict
#                    when the runs conclude. Slowness is not failure. Everything else is unchanged: a red job, a missing
#                    run, a cancelled run, a stalled run (verdict `timed out` / `stalled`) and the tamper guard still fail.
#   CI_GATE_CLOCK    test hook: command returning elapsed-clock seconds (default: date +%s)
#   CI_GATE_SLEEP    test hook: the sleep command
#   GITHUB_STEP_SUMMARY, GITHUB_OUTPUT                  optional; `published=true` is written
#                                                       once a verdict status was posted
#   PR_NUMBERS, PR_NUMBER                               the pull requests the tamper guard judges (below):
#                    PR_NUMBERS SET (the sweep) = its complete listing for this SHA, empty = none; UNSET = this
#                    script lists the open pull requests itself, forks included. PR_NUMBER (the pull_request
#                    job) names that job's own pull request and AUGMENTS the listing.
#
# THE TAMPER GUARD IS PART OF THIS VERDICT. Before a `success` or `pending` is written, the guard
# (scripts/ci-gate-tamper-status.sh, which runs scripts/ci-gate-tamper-guard.sh per pull request) judges every
# open pull request whose head is HEAD_SHA, and its result is combined with the verdict here:
#   - any such pull request touches gate files without the owner's approval: `failure`, description
#     `gate files changed without owner approval: <paths>`;
#   - the guard could not judge (any error): `failure`, fail closed;
#   - otherwise the verdict is unchanged.
# No second status context is published. AGENTS MUST NEVER APPLY THE APPROVAL LABEL (docs/CI-GATE.adoc, "Tamper
# guard"). The guard returns its result through a file, never stdout, so an
# API-supplied file name cannot imitate a message. A verdict that is already `failure` keeps its own text.
#
# (The `pending` write for an admitted in_progress event, a re-run, is the FIRST STEP of the
#  workflow, before any suite file is read, and that event evaluates nothing; this script posts
#  verdicts, and the pending of an unavailable API.)
#
# Exit: 0 success or pending verdict; 1 failure verdict or error; 75 the API was unavailable or the
# snapshot incomplete: pending was written (or could not be confirmed), NEVER failure (item h).
#
# Order of work, each round (5 rounds, or the pull_request elapsed wait deadline):
#  b. Snapshot the workflow runs of the SHA, fingerprint them (id, status, conclusion,
#     run_attempt, updated_at of every run but the gate's own), read the latest check runs of the
#     commit (ONE paginated read, however many runs there are), join them to the runs on
#     check_suite.id == check_suite_id (profiles/ci-gate/join-checks.jq; a third-party check matches
#     no run), run the verdict.
#  c. Guard: just before the POST, fetch the runs again. If the fingerprint moved, do not
#     write; start the next round.
#  d. POST the status, then fetch the runs once more (post-write verification). If the
#     fingerprint moved since the snapshot, start the next round: re-evaluate and re-POST.
#     This shortens, but cannot remove, the window in which an evaluator paused between its
#     last check and its POST overwrites a newer status: the statuses API has no
#     compare-and-swap.
#  e. Still moving after 5 rounds: retry until the pull_request deadline, then fail;
#     other events leave `pending` "runs still changing", never
#     success. Every state is guarded and verified, which narrows but does not close the
#     window for a stale write of any state (statuses are last-writer-wins); see
#     docs/CI-GATE.adoc, "Residual limit".
#  f. Every write (post(), die() included) first reads the combined status of the commit and skips
#     a POST that would repeat the standing status for this context (same state, same description
#     after the clip): GitHub keeps at most 1000 statuses per SHA and context. A failed or malformed
#     read writes anyway. A head whose verdict keeps changing can still reach the cap. A rate-limited
#     POST is retried (the writer's rules); exhausted, it counts as unavailable (item h).
#  g. Fail closed: verdict exit code and state must agree; any REAL API or input error (a permissions
#     403, a 404, a malformed body, a missing total_count) posts a failure status and exits 1;
#     descriptions are at most 140 characters.
#  h. UNAVAILABLE IS NOT FAILURE. When a read or a write ends unavailable (scripts/ci-gate-api.sh
#     return code 2: 429, a rate-limit 403 past the budget, a 5xx, no answer) or the snapshot is
#     incomplete (the run list is over GitHub's 1000-result limit, more check runs than were read, or
#     check runs of 1000 or more suites), the publisher writes `pending`, never `failure`, and exits
#     75. If that pending cannot be written either, it says "pending not confirmed" (the outcome is
#     unknown) or "pending refused" (GitHub answered no), and still writes no failure. With
#     GITHUB_OUTPUT it writes `unavailable=true`, which the workflow's failure fallback honours.
set -uo pipefail
MAX_ROUNDS=5
WAIT_SECONDS=${WAIT_SECONDS:-0}; POLL_SECONDS=${POLL_SECONDS:-20}   # pull_request wait; 0 = evaluate once
HANDOFF=${HANDOFF:-0}; [[ $HANDOFF == 0 || $HANDOFF == 1 ]] || { echo "::error::ci-gate-publish: HANDOFF must be 0 or 1; NO VERDICT WAS PRODUCED"; exit 1; }
SUITE=${SUITE:-}; WORK=${WORK:-}
SERVER_URL=${SERVER_URL:-https://github.com}; RUN_ID=${RUN_ID:-0}; WF_REPO=${WF_REPO:-}; WF_SHA=${WF_SHA:-}
for v in REPO HEAD_SHA CONTEXT TIMEOUT_MINUTES GATE_NAME SUITE CI_GATE_STATUS_LIB; do
  [[ -n ${!v:-} ]] || { echo "::error::ci-gate-publish: $v is not set; NO VERDICT WAS PRODUCED"; exit 1; }
done
[[ $HEAD_SHA =~ ^[0-9a-f]{40}$ ]] || { echo "::error::ci-gate-publish: HEAD_SHA is not a 40-hex commit"; exit 1; }
[[ $WAIT_SECONDS =~ ^[0-9]+$ && $POLL_SECONDS =~ ^[1-9][0-9]*$ ]] || { echo "::error::ci-gate-publish: WAIT_SECONDS must be a non-negative and POLL_SECONDS a positive integer; NO VERDICT WAS PRODUCED"; exit 1; }
[[ -n $WORK ]] || WORK=$(mktemp -d) || exit 1
[[ $REPO =~ ^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9_.-]+$ && ${REPO#*/} != . && ${REPO#*/} != .. ]] \
  || { echo "::error::ci-gate-publish: REPO is not an owner/name coordinate; NO VERDICT WAS PRODUCED"; exit 1; }
mkdir -p "$WORK" || exit 1
# The REST layer (scripts/ci-gate-api.sh, as written by ci-gate.yml): conditional reads, page walking,
# bounded back-off on rate limits, and the one status writer.
# shellcheck source=/dev/null
source "$CI_GATE_STATUS_LIB" && declare -F post_status api_list > /dev/null \
  || { echo "::error::ci-gate-publish: the REST layer $CI_GATE_STATUS_LIB is unreadable; NO VERDICT WAS PRODUCED"; exit 1; }
PROFILE="$SUITE/profiles/ci-gate/$REPO.json"
published=0
poll_cost=10

# Shaped by the REST layer's status_description (BMP-only, 140 characters), the same text post_status writes.
clip() { status_description "$1"; }

post() { # <state> <description> — one commit status through the writer; 0 written or skipped
  # GitHub keeps at most 1000 statuses per SHA and context, after which every write fails (die()
  # included). The writer skips a write that would repeat the status already standing for this
  # context (same state, same description; target_url is not compared), which counts as published;
  # a failed or malformed read of the current status falls toward writing.
  post_status "$1" "$(clip "$2")"
}

# The gate tamper guard, folded into the verdict. Judges the open pull requests headed by HEAD_SHA through the
# suite's scripts/ci-gate-tamper-status.sh, which returns its verdict in a file; combines it with state and
# description: a pull request touching gate files without approval, or any guard error, turns success or
# pending into failure.
TAMPER_STATUS="$SUITE/scripts/ci-gate-tamper-status.sh"
apply_guard() { # sets state, description and rc (only ever towards failure)
  local res="$WORK/tamper-result.json" out grc=0 verdict
  [[ $state == success || $state == pending ]] || return 0
  rm -f "$res"
  if [[ -s $TAMPER_STATUS ]]; then
    export API_CACHE API_RETRY_LEDGER CI_GATE_STATUS_LIB
    out=$(env REPO="$REPO" HEAD_SHA="$HEAD_SHA" SUITE="$SUITE" RESULT="$res" bash "$TAMPER_STATUS" 2>&1) || grc=$?
    printf '%s\n' "$out"
    if grep -qF 'rate limited, no verdict' <<< "$out"; then
      CI_GATE_UNAVAILABLE=1
      die 'rate limited while reading the pull requests of this head'
    fi
  else
    grc=1; echo "::error::ci-gate: the tamper guard script is missing from the suite"
  fi
  verdict=$(jq -r 'if type == "object" and (.verdict | type) == "string" then .verdict else "" end' "$res" 2> /dev/null) || verdict=''
  case "$grc:$verdict" in
    0:ok) return 0 ;;
    0:unapproved)
      # The paths are API-supplied: control characters become '?', and clip() does the rest at the write.
      description=$(jq -r '"gate files changed without owner approval: " + ((.paths // []) | map(select(type == "string")) | join(", ") | explode | map(if . < 32 or . == 127 then 63 else . end) | implode)' "$res") \
        || description='gate files changed without owner approval' ;;
    *) description='tamper guard could not judge the pull requests of this head; failing closed' ;;
  esac
  state=failure; rc=1
  {
    echo "**Gate tamper guard:** $description"; echo
    cat "$WORK/summary.md" 2> /dev/null
  } > "$WORK/summary.md.new" && mv -f "$WORK/summary.md.new" "$WORK/summary.md"
}

die() { # <description> — no verdict could be produced: failure status, red job
  echo "::error::ci-gate: $1; NO VERDICT WAS PRODUCED"
  ((CI_GATE_UNAVAILABLE == 0)) || exit 1
  post failure "ci-gate: $1" && finish_output
  exit 1
}

finish_output() { [[ -z ${GITHUB_OUTPUT:-} ]] || echo "published=true" >> "$GITHUB_OUTPUT"; published=1; }

# The API could not be used, or could not be read completely: that says nothing about the checks, so the
# answer is pending, never failure. Exit 75. If even the pending cannot be written, no failure is written
# either: a rejected write is named as such, any other outcome is "not confirmed" (it may have landed).
UNAVAILABLE_DESC='ci-gate: GitHub API rate-limited or unavailable; re-evaluating later'
INCOMPLETE_DESC='ci-gate: the commit has more runs or checks than one read returns; re-evaluating later'
unavailable() { # <what failed> [<pending description>]
  local what=$1 desc=${2:-$UNAVAILABLE_DESC} prc
  echo "::warning::ci-gate: $what: ${API_ERR:-no answer}; writing pending, NOT failure"
  [[ -z ${GITHUB_OUTPUT:-} ]] || echo "unavailable=true" >> "$GITHUB_OUTPUT"
  post pending "$desc"; prc=$?
  case $prc in
    0)
      write_summary pending "$desc" 0
      echo "$CONTEXT = pending: $desc" ;;
    1)
      echo "::error::ci-gate: pending refused: GitHub rejected the pending write ($what); NOTHING was written and NO FAILURE WAS POSTED (the API, not the checks, was the problem)" ;;
    *)
      echo "::error::ci-gate: pending not confirmed: the pending write ($what) got no answer, so it may or may not have landed; NO FAILURE WAS POSTED (the API, not the checks, was the problem)" ;;
  esac
  exit 75
}

read_failed() { # <rc of an API read> <what> — 2 is unavailable (pending), anything else a real error (failure)
  if (($1 == 2)); then
    if ((INCOMPLETE == 1)); then unavailable "$2" "$INCOMPLETE_DESC"; fi
    unavailable "$2"
  fi
  die "$2${API_ERR:+: $API_ERR}"
}

publish_state() { # <state> <description> <what> — a verdict write; unavailable becomes pending, a refusal a failure
  local prc
  post "$1" "$2"; prc=$?
  ((prc == 0)) && return 0
  if ((prc == 2)); then unavailable "$3"; fi
  die "$3${API_ERR:+: $API_ERR}"
}

# GitHub returns at most 1000 workflow runs for a head_sha query, and the check-run listing of a commit
# is paged: a read that holds fewer items than GitHub says exist (total_count), or that reaches a limit,
# is not the commit, and a missing check in it would be a false verdict.
SNAPSHOT_LIMIT=1000
INCOMPLETE=0
snapshot_checked() { # <file> <what> <suite expression, or empty> -> 0 complete, 2 incomplete, 1 total_count missing
  local file=$1 what=$2 sel=$3 n suites=0
  [[ $API_TOTAL =~ ^[0-9]+$ ]] || { echo "::error::ci-gate: $what: total_count is missing or not a number" >&2; return 1; }
  n=$(jq length "$file") || return 1
  if ((10#$API_TOTAL > n)); then API_ERR="$what: total_count $API_TOTAL exceeds the $n items read"; return 2; fi
  if [[ -n $sel ]]; then
    suites=$(jq "[.[] | $sel] | unique | length" "$file") || return 1
  else
    suites=$n
  fi
  if ((suites >= SNAPSHOT_LIMIT)); then API_ERR="$what: $suites $([[ -n $sel ]] && echo check suites || echo runs) reach the limit of $SNAPSHOT_LIMIT"; return 2; fi
  return 0
}

fetch_runs() { # -> $WORK/workflow-runs.json (every page); 2 = unavailable or incomplete
  local rc
  INCOMPLETE=0
  api_list "repos/$REPO/actions/runs?head_sha=$HEAD_SHA&per_page=100" '.workflow_runs' \
    > "$WORK/workflow-runs.json.new" || return $?
  jq -es 'length == 1 and (.[0] | type == "array")' "$WORK/workflow-runs.json.new" > /dev/null || return 1
  snapshot_checked "$WORK/workflow-runs.json.new" 'the workflow runs' '' || { rc=$?; ((rc != 2)) || INCOMPLETE=1; return "$rc"; }
  mv "$WORK/workflow-runs.json.new" "$WORK/workflow-runs.json"
}

fetch_checks() { # -> $WORK/check-runs.json (every page, filter=latest); 2 = unavailable or incomplete
  local rc
  INCOMPLETE=0
  api_list "repos/$REPO/commits/$HEAD_SHA/check-runs?filter=latest&per_page=100" '.check_runs' \
    > "$WORK/check-runs.json.new" || return $?
  jq -es 'length == 1 and (.[0] | type == "array")' "$WORK/check-runs.json.new" > /dev/null || return 1
  snapshot_checked "$WORK/check-runs.json.new" 'the check runs' '.check_suite.id // empty' || { rc=$?; ((rc != 2)) || INCOMPLETE=1; return "$rc"; }
  mv "$WORK/check-runs.json.new" "$WORK/check-runs.json"
}


fingerprint() { # <runs file> -> one line; the gate's own runs are not part of it
  jq -c --arg gate "$GATE_NAME" \
    '[.[] | select(.name != $gate) | [.id, .status, .conclusion, .run_attempt, .updated_at]] | sort' "$1"
}

[[ -f $PROFILE ]] || die "no profile for $REPO"
bash "$SUITE/scripts/validate-ci-gate-profile.sh" "$PROFILE" "$REPO" "$CONTEXT" > /dev/null 2>&1 \
  || die 'profile invalid for this repository'

write_summary() { # <state> <description> <detail-from-summary-file: 1|0>
  {
    echo "### $CONTEXT: $1"
    echo
    echo "Commit \`$HEAD_SHA\` · profile \`$REPO\` at \`${WF_REPO:-?}@${WF_SHA:-?}\`"
    echo
    if [[ $3 == 1 ]]; then cat "$WORK/summary.md" 2> /dev/null || echo "$2"; else echo "$2"; fi
  } >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
}

clock_now() { "${CI_GATE_CLOCK:-date}" +%s; }
deadline=$(( $(clock_now) + WAIT_SECONDS ))
wait_again() {
  local remaining delay quota available reset quota_delay
  remaining=$((deadline - $(clock_now)))
  ((remaining > 0)) || return 1
  # Leave quota for the settle guard and final status. Spread estimated poll requests
  # across the reset window; a depleted budget sleeps to reset (or the deadline).
  quota=$(gh api rate_limit --jq '[.resources.core.remaining, .resources.core.reset] | @tsv') \
    || { API_ERR='the rate_limit read failed'; unavailable 'could not read the API quota'; }
  IFS=$'\t' read -r available reset <<< "$quota"
  [[ $available =~ ^[0-9]+$ && $reset =~ ^[0-9]+$ ]] || die 'API quota is malformed'
  remaining=$((deadline - $(clock_now)))
  ((remaining > 0)) || return 1
  delay=$POLL_SECONDS
  reset=$((reset - $(clock_now)))
  if ((reset > 0)); then
    if ((available <= 20)); then
      quota_delay=$reset
    else
      quota_delay=$(((reset * poll_cost + available - 21) / (available - 20)))
    fi
    ((delay >= quota_delay)) || delay=$quota_delay
  fi
  ((delay <= remaining)) || delay=$remaining
  echo "wait: $state ($description); ${remaining}s remaining, polling again in ${delay}s"
  "${CI_GATE_SLEEP:-sleep}" "$delay"
}

state='' description='' rc=1 settled=0 round=0
while :; do
  if ((round > 0 && WAIT_SECONDS > 0 && $(clock_now) >= deadline)); then break; fi
  if ((round >= MAX_ROUNDS)); then
    if ((WAIT_SECONDS > 0)) && wait_again && (($(clock_now) < deadline)); then
      round=0
    else
      break
    fi
  fi
  round=$((round + 1))
  # b. snapshot, fingerprint, check runs, join, verdict
  fetch_runs || read_failed $? 'could not read the workflow runs'
  fp_before=$(fingerprint "$WORK/workflow-runs.json") || die 'workflow runs are malformed'
  jq --arg gate "$GATE_NAME" -c -f "$SUITE/profiles/ci-gate/select-runs.jq" "$WORK/workflow-runs.json" > "$WORK/kept-runs.json" \
    || die 'workflow runs are malformed'
  # ONE read of the commit's latest check runs, joined to the kept runs by check suite: the same job
  # records the jobs endpoint gave, with no read per run.
  fetch_checks || read_failed $? 'could not read the check runs'
  jq -n -c --slurpfile runs "$WORK/kept-runs.json" --slurpfile checks "$WORK/check-runs.json" \
    -f "$SUITE/profiles/ci-gate/join-checks.jq" > "$WORK/jobs.json" || die 'check runs are malformed'
  # Headroom for the next poll's reads: the run pages, the check-run pages and the status read.
  poll_cost=$((10 + $(jq length "$WORK/check-runs.json") / 100 + $(jq length "$WORK/workflow-runs.json") / 100))
  # b1. differential profiles only: the base evidence (read-only; see docs/CI-GATE.adoc "Differential mode").
  # 0 written, 3 nothing to do, 1 tool error -> absolute (fail closed), 2 unavailable -> pending, never failure.
  base_args=()
  brc=0
  REPO="$REPO" HEAD_SHA="$HEAD_SHA" CONTEXT="$CONTEXT" GATE_NAME="$GATE_NAME" PROFILE="$PROFILE" SUITE="$SUITE" WORK="$WORK" \
    CI_GATE_STATUS_LIB="$CI_GATE_STATUS_LIB" \
    bash "$SUITE/scripts/ci-gate-base-evidence.sh" || brc=$?
  case $brc in
    0) base_args=(--base-evidence "$WORK/base-evidence.json") ;;
    2) read_failed 2 'could not read the base evidence' ;;
    *) ;;
  esac
  rc=0
  bash "$SUITE/scripts/ci-gate-verdict.sh" \
    --profile "$PROFILE" --repository "$REPO" ${base_args[@]+"${base_args[@]}"} \
    --jobs "$WORK/jobs.json" --workflow-runs "$WORK/workflow-runs.json" \
    --gate-name "$GATE_NAME" --context "$CONTEXT" --now "${CI_GATE_NOW:-$(date +%s)}" \
    --timeout-minutes "$TIMEOUT_MINUTES" --summary "$WORK/summary.md" > "$WORK/verdict.txt" || rc=$?
  state=$(sed -n 's/^state=//p' "$WORK/verdict.txt")
  description=$(sed -n 's/^description=//p' "$WORK/verdict.txt")
  # the exit code and the printed state must agree; anything else is a failure
  case "$rc:$state" in
    0:success | 3:pending | 1:failure) ;;
    *) state=failure; description="ci-gate: verdict script gave exit $rc and state '${state:-none}'"; rc=1 ;;
  esac
  # b2. pull_request wait (pull_request only; WAIT_SECONDS=0 everywhere else, so workflow_run and
  # the sweep are untouched). A pull_request run evaluates once, with no later workflow_run to
  # re-evaluate it, and it can start before the other workflows have created their runs. So a
  # verdict that only means "not finished yet" (pending, or never reported / never completed)
  # is not written: poll, and do not count the poll as a settle round. A real failure, and
  # success, are written at once. When the wait is used up, pending becomes a failure that
  # names what was still running; never reported / never completed already name theirs.
  if ((WAIT_SECONDS > 0)); then
    case "$state:$description" in
      pending:* | failure:'never reported: '* | failure:'never completed: '*)
        if wait_again; then
          round=$((round - 1))
          continue
        fi
        if [[ $state == pending ]]; then
          if [[ $HANDOFF == 1 ]]; then
            # Slow is not red: leave `pending` standing and let the default-branch evaluator (workflow_run
            # completed, plus the sweep for a run that never ends) write the verdict when the runs conclude.
            description="still running after $((WAIT_SECONDS / 60)) min; re-evaluated when each run completes: $description"
            [[ -z ${GITHUB_OUTPUT:-} ]] || echo "handed_off=true" >> "$GITHUB_OUTPUT"
          else
            state=failure; rc=1
            description="gave up after $((WAIT_SECONDS / 60)) min: $description"
          fi
        fi ;;
    esac
  fi
  # b3. the gate tamper guard: success and pending become failure for a pull request at this head that
  # touches gate files without approval, and for any guard error. Failure stays as it is.
  apply_guard
  # c. guard: did the runs move while we evaluated? Applies to every state.
  fetch_runs || read_failed $? 'could not re-read the workflow runs'
  fp_guard=$(fingerprint "$WORK/workflow-runs.json") || die 'workflow runs are malformed'
  if [[ $fp_before != "$fp_guard" ]]; then
    echo "round $round: the workflow runs changed while evaluating; evaluating again"
    continue
  fi
  # d. write, then verify the write against the runs as they are now
  write_summary "$state" "$description" 1
  publish_state "$state" "$description" 'could not publish the status'
  echo "$CONTEXT = $state: $description"
  # published=true is written only once the write is verified. Written before, a failed re-read
  # (a rate limit, say) would skip the workflow's failure step and leave this unverified status as
  # the only outcome on the commit; without it that step still gets to write a failure.
  fetch_runs || read_failed $? 'could not re-read the workflow runs after publishing'
  fp_post=$(fingerprint "$WORK/workflow-runs.json") || die 'workflow runs are malformed'
  if [[ $fp_before == "$fp_post" ]]; then finish_output; settled=1; break; fi
  # A bootstrap PR may have no default-branch evaluator to clear our stale success.
  if ((WAIT_SECONDS > 0)) && [[ $state == success ]]; then
    publish_state pending 'runs still changing' 'could not publish the status'
    finish_output
  fi
  echo "round $round: the workflow runs changed while publishing; evaluating again"
done

# e. never settled: fail at the pull_request deadline, pending for other events
if [[ $settled -ne 1 ]]; then
  state=pending; description='runs still changing'; rc=0
  if ((WAIT_SECONDS > 0)) && [[ $HANDOFF != 1 ]]; then
    state=failure; description='gave up waiting: runs still changing'; rc=1
  fi
  echo "::warning::the workflow runs of $HEAD_SHA kept changing for $MAX_ROUNDS rounds; publishing $state"
  apply_guard
  write_summary "$state" "$description" 0
  publish_state "$state" "$description" 'could not publish the status'
  finish_output
  echo "$CONTEXT = $state: $description"
fi
# A pending verdict is a normal wait for the next workflow_run; only failure is red.
if [[ $state == failure ]]; then echo "::error::$CONTEXT failed: $description"; exit 1; fi
exit 0
