#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
#
# ci-gate-sweep.sh — re-evaluate the CI/gate status of every open pull request head and of the
# default branch head, by running the guarded publisher (scripts/ci-gate-publish.sh) once per
# distinct head SHA. It is the body of the `schedule` and `workflow_dispatch` events of the
# reusable; the `workflow_run` event runs the publisher directly on one SHA. It talks to GitHub
# only through `gh` on PATH, so a stub can drive it (tests/ci-gate.sh).
#
# Environment (values arrive through env:, never interpolated into a script):
#   REPO CONTEXT TIMEOUT_MINUTES GATE_NAME SUITE   as for the publisher
#   CI_GATE_STATUS_LIB   the REST layer (scripts/ci-gate-api.sh): the sweep's own reads, the default branch,
#                     its head and the open pull requests, go through it, so an unavailable answer is told
#                     from a real error
#   WORK              scratch directory (default: a fresh mktemp -d)
#   SERVER_URL RUN_ID WF_REPO WF_SHA                 passed through to the publisher
#   CI_GATE_SWEEP_MAX test hook: the cap on SHAs (default 100)
#   GITHUB_STEP_SUMMARY                              optional; the table is appended to it
#
# What it does:
#  1. Lists the open pull requests (`pulls?state=open&per_page=100`, all pages) and the head of
#     the default branch.
#  2. De-duplicates the head SHAs. Above the cap (100) it keeps the most recently updated and
#     prints a ::warning:: naming how many were skipped. The default branch head counts as the
#     most recently updated. It never skips silently.
#  3. Runs the publisher for each SHA, with no early in_progress pending. A failure on one SHA
#     does not stop the others, except an UNAVAILABLE API (the publisher exits 75: HTTP 429 or a
#     rate-limit 403 past the shared budget, a 5xx, no answer, an incomplete snapshot): the rest would
#     meet the same trouble, so the sweep stops at once, stays red, lists the heads not evaluated (the
#     tamper guard for that head too) and the next sweep takes them. This bounds the sweep: one head,
#     not one per head. The same holds for an unavailable listing: nothing further is read. The
#     publisher writes pending, never failure, for that head; the row says "pending not confirmed"
#     unless the pending was written or GitHub is known to have rejected it ("pending refused").
#  3b. For a SHA that heads open pull requests, runs scripts/ci-gate-tamper-status.sh (when the suite
#     has it), which publishes `CI/gate-tamper-guard`. This is how a label change reaches the guard:
#     labels trigger no workflow_run, so the guard sees one at the next sweep, or at a manual dispatch.
#  4. Writes a table (SHA, source, state, description) to the step summary and exits non-zero if
#     any SHA ended in failure or error, or if a listing could not be read.
#
# Because the publisher skips a write that repeats the standing status (the 1000-status cap per SHA
# and context), an unchanged head costs this sweep no new status.
# The sweep is itself an evaluator: it writes a commit status, last-writer-wins like every other
# evaluator (docs/CI-GATE.adoc, "Residual limit"). It does not remove that limit.
set -uo pipefail
SUITE=${SUITE:-}; WORK=${WORK:-}
SERVER_URL=${SERVER_URL:-https://github.com}; RUN_ID=${RUN_ID:-0}; WF_REPO=${WF_REPO:-}; WF_SHA=${WF_SHA:-}
MAX=${CI_GATE_SWEEP_MAX:-100}
for v in REPO CONTEXT TIMEOUT_MINUTES GATE_NAME SUITE; do
  [[ -n ${!v:-} ]] || { echo "::error::ci-gate-sweep: $v is not set; NO VERDICT WAS PRODUCED"; exit 1; }
done
[[ $REPO =~ ^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9_.-]+$ && ${REPO#*/} != . && ${REPO#*/} != .. ]] \
  || { echo "::error::ci-gate-sweep: REPO is not an owner/name coordinate; NO VERDICT WAS PRODUCED"; exit 1; }
[[ $MAX =~ ^[1-9][0-9]*$ ]] || { echo "::error::ci-gate-sweep: the cap is not a positive integer"; exit 1; }
[[ -n $WORK ]] || WORK=$(mktemp -d) || exit 1
mkdir -p "$WORK" || exit 1
PUBLISH="$SUITE/scripts/ci-gate-publish.sh"
TAMPER="$SUITE/scripts/ci-gate-tamper-status.sh"   # optional: absent in a suite that predates it
[[ -f $PUBLISH ]] || { echo "::error::ci-gate-sweep: $PUBLISH is missing; NO VERDICT WAS PRODUCED"; exit 1; }
TAB=$'\t'
errors=0
# One rate-limit retry budget for the whole sweep (scripts/ci-gate-api.sh), not one per commit: this
# process's own reads, and every publisher it starts, draw on the same ledger.
: > "$WORK/api-retry-ledger" || exit 1
# shellcheck disable=SC2034
API_RETRY_LEDGER="$WORK/api-retry-ledger"
: "${API_CACHE:=$WORK/api-cache-sweep}"
[[ -n ${CI_GATE_STATUS_LIB:-} ]] || { echo "::error::ci-gate-sweep: CI_GATE_STATUS_LIB is not set; NO VERDICT WAS PRODUCED"; exit 1; }
# shellcheck source=/dev/null
source "$CI_GATE_STATUS_LIB" && declare -F api_request api_list > /dev/null \
  || { echo "::error::ci-gate-sweep: the REST layer $CI_GATE_STATUS_LIB is unreadable; NO VERDICT WAS PRODUCED"; exit 1; }
rows="$WORK/rows.tsv"; : > "$rows"        # sha<TAB>source<TAB>state<TAB>description
cand="$WORK/candidates.tsv"; : > "$cand"  # updated_at<TAB>sha<TAB>source
: > "$WORK/pulls.tsv"
stopped=''                                 # set to the reason when the GitHub API is unavailable: nothing further is read or evaluated

# An unavailable read (the REST layer's code 2: 429, a rate-limit 403 past the budget, a 5xx, no answer) is not a
# verdict and not a failure of the repository: the sweep stops at once and says what it did not read. Real errors
# (a permissions 403, a malformed body) are recorded and the sweep goes on, as before.
read_unavailable() { # <what>
  echo "::warning::ci-gate-sweep: $1: GitHub API rate-limited or unavailable (${API_ERR:-no answer}); the sweep STOPS, nothing further is read or evaluated, the next sweep takes it"
  printf '%s\t%s\tskipped\t%s\n' '-' 'GitHub API unavailable' "$1; nothing further read or evaluated" >> "$rows"
  stopped=$1
  errors=$((errors + 1))
}

# 1. the default branch head, first: it sorts above every pull request
rc=0; api_request GET "repos/$REPO" || rc=$?
branch=''; dsha=''
if ((rc == 0)); then branch=$(jq -r '.default_branch // empty' "$API_BODY" 2> /dev/null) || branch=''; fi
if ((rc == 2)); then
  read_unavailable 'the repository lookup'
elif [[ $branch =~ ^[A-Za-z0-9._/-]+$ ]]; then
  rc=0; api_request GET "repos/$REPO/branches/$branch" || rc=$?
  if ((rc == 0)); then dsha=$(jq -r '.commit.sha // empty' "$API_BODY" 2> /dev/null) || dsha=''; fi
  ((rc != 2)) || read_unavailable 'the default branch lookup'
fi
if [[ -n $stopped ]]; then
  :
elif [[ $dsha =~ ^[0-9a-f]{40}$ ]]; then
  printf '9999-12-31T23:59:59Z\t%s\tdefault branch\n' "$dsha" >> "$cand"
else
  echo "::error::ci-gate-sweep: could not read the default branch head of $REPO; that head was NOT evaluated"
  printf '%s\tdefault branch\terror\tdefault branch head unreadable\n' '-' >> "$rows"
  errors=$((errors + 1))
fi

# open pull requests, every page
if [[ -z $stopped ]]; then
  rc=0; api_list "repos/$REPO/pulls?state=open&per_page=100" '.' > "$WORK/pulls.json" 2> "$WORK/pulls.err" || rc=$?
  if ((rc == 0)); then
    jq -r '.[] | [.updated_at, .head.sha, "PR #\(.number)"] | @tsv' "$WORK/pulls.json" > "$WORK/pulls.tsv" 2>> "$WORK/pulls.err" || rc=1
  fi
  if ((rc == 0)); then
    while IFS=$'\t' read -r upd sha src; do
      if [[ $sha =~ ^[0-9a-f]{40}$ && -n $upd ]]; then
        printf '%s\t%s\t%s\n' "$upd" "$sha" "$src" >> "$cand"
      else
        echo "::error::ci-gate-sweep: $src has an unusable head SHA or date; it was NOT evaluated"
        printf '%s\t%s\terror\tunusable head SHA\n' '-' "$src" >> "$rows"
        errors=$((errors + 1))
      fi
    done < "$WORK/pulls.tsv"
  elif ((rc == 2)); then
    read_unavailable 'the open pull request listing'
  else
    echo "::error::ci-gate-sweep: could not list the open pull requests of $REPO; they were NOT evaluated"
    printf '%s\tpull requests\terror\tlisting failed\n' '-' >> "$rows"
    errors=$((errors + 1))
  fi
fi

# 2. most recently updated first, one line per SHA, then the cap
sort -s -r -t "$TAB" -k1,1 "$cand" | awk -F'\t' '!seen[$2]++' > "$WORK/distinct.tsv"
total=$(grep -c . "$WORK/distinct.tsv" || true)
head -n "$MAX" "$WORK/distinct.tsv" > "$WORK/todo.tsv"
if (( total > MAX )); then
  skipped=$((total - MAX))
  echo "::warning::ci-gate-sweep: $total distinct head SHAs in $REPO exceed the cap of $MAX; $skipped (the least recently updated) were NOT evaluated by this sweep"
  printf '%s\t%s\tskipped\t%s over the cap of %s, not evaluated\n' '-' 'over the cap' "$skipped" "$MAX" >> "$rows"
fi
if [[ -n $stopped ]]; then
  # name the heads that were known and will not be evaluated
  while IFS=$'\t' read -r _ lsha lsrc; do
    printf '%s\t%s\tskipped\t%s\n' "$lsha" "$lsrc" 'not evaluated: API unavailable' >> "$rows"
  done < "$WORK/todo.tsv"
  : > "$WORK/todo.tsv"
  echo "::warning::ci-gate-sweep: stopped before evaluating any head ($stopped); $total known head SHA(s) NOT evaluated"
fi
echo "ci-gate-sweep: $REPO: evaluating $(grep -c . "$WORK/todo.tsv" || true) of $total distinct head SHAs"

# 3. one publisher run per SHA; a failure never stops the others
n=0
while IFS=$'\t' read -r _ sha src; do
  n=$((n + 1))
  dir="$WORK/sha-$n"; mkdir -p "$dir"
  echo "::group::$CONTEXT for $sha ($src)"
  rc=0
  env -u GITHUB_OUTPUT HEAD_SHA="$sha" WORK="$dir/work" GITHUB_STEP_SUMMARY="$dir/summary.md" \
    SERVER_URL="$SERVER_URL" RUN_ID="$RUN_ID" WF_REPO="$WF_REPO" WF_SHA="$WF_SHA" API_RETRY_LEDGER="$WORK/api-retry-ledger" \
    bash "$PUBLISH" > "$dir/out.txt" 2>&1 || rc=$?
  cat "$dir/out.txt"
  echo "::endgroup::"
  line=$(grep -F -- "$CONTEXT = " "$dir/out.txt" | tail -n 1)
  state=''; desc=''
  if [[ $line =~ ^"$CONTEXT = "([a-z]+):\ (.*)$ ]]; then state=${BASH_REMATCH[1]}; desc=${BASH_REMATCH[2]}; fi
  # An unavailable API: the publisher exits 75 after writing pending (or after failing to), never failure. The
  # older text of the REST layer is read too, for a publisher whose own failure write met the same trouble.
  unavail=0
  { (( rc == 75 )) || grep -qE 'rate limited, no verdict|GitHub API unavailable, no verdict' "$dir/out.txt"; } && unavail=1
  if (( unavail )); then
    if [[ $state != pending ]]; then
      # no pending was written: GitHub said no (a 4xx), or nothing is known
      if grep -q 'pending refused' "$dir/out.txt"; then state=error; desc='API unavailable; pending refused by GitHub, nothing written'
      else state=error; desc='API unavailable; pending not confirmed'; fi
    fi
    errors=$((errors + 1))
  elif (( rc != 0 )); then
    # the publisher exits 1 for a failure verdict and for any error; only a printed failure is a verdict
    [[ $state == failure ]] || { state=error; desc=$(grep -h '^::error::' "$dir/out.txt" | tail -n 1 | cut -c1-140); }
    errors=$((errors + 1))
  elif [[ -z $state ]]; then
    state=error; desc='no verdict line in the publisher output'; errors=$((errors + 1))
  fi
  printf '%s\t%s\t%s\t%s\n' "$sha" "$src" "$state" "$desc" >> "$rows"
  # The tamper guard for every open pull request with this head (a SHA can head several). It publishes
  # its own context and never changes the CI/gate row; a guard that could not publish is an error.
  prs=$(awk -F'\t' -v s="$sha" '$2 == s && $3 ~ /^PR #[0-9]+$/ {sub(/^PR #/, "", $3); print $3}' "$WORK/pulls.tsv" 2> /dev/null | sort -un | paste -sd' ' -)
  if (( unavail )); then
    stopped="the publisher for $sha"
    left=$(($(grep -c . "$WORK/todo.tsv") - n))
    if ((left > 0)); then
      echo "::warning::ci-gate-sweep: GitHub API rate-limited or unavailable; the sweep STOPS: the $left remaining head SHA(s) were NOT evaluated by this sweep"
      printf '%s\t%s\tskipped\t%s not evaluated: API unavailable\n' '-' 'API unavailable' "$left" >> "$rows"
      # name them: the heads left for the next sweep
      sed -n "$((n + 1)),\$p" "$WORK/todo.tsv" | while IFS=$'\t' read -r _ lsha lsrc; do
        printf '%s\t%s\tskipped\t%s\n' "$lsha" "$lsrc" 'not evaluated: API unavailable' >> "$rows"
      done
    fi
    [[ -z $prs ]] || printf '%s\t%s\tskipped\t%s\n' "$sha" "$src (tamper guard)" 'not evaluated: API unavailable' >> "$rows"
    break
  fi
  if [[ -n $prs && -f $TAMPER ]]; then
    trc=0
    env -u GITHUB_OUTPUT HEAD_SHA="$sha" PR_NUMBERS="$prs" SERVER_URL="$SERVER_URL" RUN_ID="$RUN_ID" \
      bash "$TAMPER" > "$dir/tamper.txt" 2>&1 || trc=$?
    cat "$dir/tamper.txt"
    if (( trc != 0 )); then
      tdesc=$(grep -h '^::error::' "$dir/tamper.txt" | tail -n 1 | cut -c1-140)
      printf '%s\t%s\terror\t%s\n' "$sha" "$src (tamper guard)" "${tdesc:-the tamper guard published no status}" >> "$rows"
      errors=$((errors + 1))
    fi
  fi
done < "$WORK/todo.tsv"

# 4. the table, and the exit code
{
  echo "### $CONTEXT sweep of $REPO"
  echo
  echo "$n of $total distinct head SHAs evaluated (cap $MAX). Profile \`$REPO\` at \`${WF_REPO:-?}@${WF_SHA:-?}\`."
  echo
  echo '| Commit | Source | State | Description |'
  echo '|---|---|---|---|'
  while IFS=$'\t' read -r sha src state desc; do
    desc=${desc//|/\\|}
    printf '| `%s` | %s | %s | %s |\n' "${sha:0:12}" "$src" "$state" "$desc"
  done < "$rows"
} >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
if (( errors > 0 )); then
  echo "::error::ci-gate-sweep: $errors head(s) ended in failure or error; see the table in the step summary"
  exit 1
fi
exit 0
