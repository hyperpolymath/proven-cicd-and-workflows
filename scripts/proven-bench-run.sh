#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# proven-bench-run.sh: measure one [bench.NAME] target (the MEDIAN of N >= 5 timed runs after one warm-up),
# classify it against the mean of the last 10 main runs with a tolerance that widens with the baseline noise
# (proven-gate bench-gate: max(20%, 3 x spread); Six Sigma, TESTING-TAXONOMY Part IV), record it.
# MODE: BENCH_MODE=relative (the default) delegates to proven-bench-relative.sh (paired base-vs-head in one job).
# This file's stored-baseline logic runs ONLY with the explicit opt-in BENCH_MODE=absolute, and says so in its output.
# Env: BENCH_MODE BENCH_NAME BENCH_COMMAND BENCH_METRIC LOWER_IS_BETTER BASELINING BENCH_RUNS (5..25, default 5)
#      GH_TOKEN GITHUB_REPOSITORY RUNNER_TEMP PR_LABELS (JSON array, may be null)
# Metric "seconds" times the command; any other metric reads the last stdout line as a number.
set -uo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
name=${BENCH_NAME:?} tmp=${RUNNER_TEMP:-/tmp}
# Approval must survive the merge: on a push to main, read the labels of the PR that produced the commit.
if [[ ${GITHUB_EVENT_NAME:-} == push && -n ${GH_TOKEN:-} ]]; then
  PR_LABELS=$(gh api "repos/$GITHUB_REPOSITORY/commits/$GITHUB_SHA/pulls" \
    --jq '[.[]|select(.merged_at!=null)|.labels[].name]' 2>/dev/null || echo null)
elif [[ ${GITHUB_EVENT_NAME:-} == merge_group && -n ${GH_TOKEN:-} ]]; then
  # A queued PR is not merged yet and the event has no pull_request labels; the PR number is in the
  # merge-group ref (refs/heads/gh-readonly-queue/BASE/pr-N-SHA).
  pr=$(sed -n 's#.*/pr-\([0-9][0-9]*\)-.*#\1#p' <<<"${GITHUB_REF:-}")
  PR_LABELS=null
  if [[ -n $pr ]]; then
    PR_LABELS=$(gh api "repos/$GITHUB_REPOSITORY/pulls/$pr" --jq '[.labels[].name]' 2>/dev/null || echo null)
  fi
fi
export PR_LABELS="${PR_LABELS:-null}"   # read by both modes: relative mode asks it when the workload changed
case ${BENCH_MODE:-relative} in
  relative) exec bash "$here/proven-bench-relative.sh" ;;
  absolute) echo "::warning::bench $name: ABSOLUTE mode (explicit opt-in): compared against stored baselines from other runners; it can be stale or machine-dependent" ;;
  *) echo "::error::bench $name: BENCH_MODE must be 'relative' or 'absolute', got '${BENCH_MODE}'"; exit 1 ;;
esac
out="$tmp/bench-$name.json"
# One warm-up run (discarded; it must succeed) and N timed runs; the value is their MEDIAN. A single run on a
# shared runner swings by more than the gate's band (rsr-template main: +0.12% and +21.41% on unrelated commits),
# and the median of N >= 5 is not moved by one or two slow outliers. BENCH_RUNS (default 5, 5 to 25) sets N;
# every bench command therefore runs N + 1 times: keep a bench that takes minutes inside the job timeout.
runs=${BENCH_RUNS:-5}
[[ $runs =~ ^[0-9]+$ ]] && (( runs >= 5 && runs <= 25 )) || { echo "::error::bench $name: BENCH_RUNS must be an integer from 5 to 25, got '$runs'"; exit 1; }
measure() { # one run -> its value on stdout; nonzero when the command failed or printed no number
  if [[ $BENCH_METRIC == seconds ]]; then
    local s e; s=$(date +%s.%N); bash -o pipefail -c "$BENCH_COMMAND" > /dev/null || return 1
    e=$(date +%s.%N); awk -v s="$s" -v e="$e" 'BEGIN{printf "%.6f", e-s}'
  else
    local res v; res=$(bash -o pipefail -c "$BENCH_COMMAND") || return 1
    v=$(tail -n1 <<<"$res")
    [[ $v =~ ^-?[0-9]+(\.[0-9]+)?$ ]] || { echo "::error::bench $name: last output line is not a number: $v" >&2; return 1; }
    printf '%s' "$v"
  fi
}
measure > /dev/null || { echo "::error::bench $name: the warm-up run failed"; exit 1; }
samples=()
for ((i = 1; i <= runs; i++)); do
  v=$(measure) || { echo "::error::bench $name: timed run $i of $runs failed"; exit 1; }
  samples+=("$v")
done
# median: the middle sample (the mean of the two middle ones for an even N)
value=$(printf '%s\n' "${samples[@]}" | sort -g | awk '{a[NR]=$1} END{ if (NR%2) printf "%.6f", a[(NR+1)/2]; else printf "%.6f", (a[NR/2]+a[NR/2+1])/2 }') \
  || { echo "::error::bench $name: could not compute the median"; exit 1; }
# History: artifacts proven-bench-NAME produced by runs on the default branch.
hist=""
if [[ -z ${GH_TOKEN:-} && -n ${BENCH_HISTORY_OVERRIDE:-} ]]; then
  hist=$BENCH_HISTORY_OVERRIDE   # offline controls only: never honoured when a token is present
elif [[ -n ${GH_TOKEN:-} ]]; then
  list=$(gh api "repos/$GITHUB_REPOSITORY/actions/artifacts?name=proven-bench-$name&per_page=30" \
    --jq '[.artifacts[]|select(.expired==false and .workflow_run.head_branch=="main")]|.[0:10]|.[]|.id' 2>/dev/null || true)
  for id in $list; do
    d=$(mktemp -d)
    if gh api "repos/$GITHUB_REPOSITORY/actions/artifacts/$id/zip" > "$d/a.zip" 2>/dev/null && unzip -qo "$d/a.zip" -d "$d"; then
      v=$(jq -r 'select(.mode != "relative") | .value // empty' "$d"/*.json 2>/dev/null | head -n1); [[ -n $v ]] && hist+="${hist:+,}$v"
    fi
  done
fi
flags=(); [[ ${LOWER_IS_BETTER:-true} == false ]] && flags+=(--higher-is-better)
[[ ${BASELINING:-false} == true ]] && flags+=(--baselining)
gate=${PROVEN_GATE:-$(bash "$here/proven-gate-bin.sh")} || { echo "::error::proven-gate failed to build"; exit 1; }
[[ -x $gate ]] || { echo "::error::proven-gate binary missing: $gate"; exit 1; }
verdict=$("$gate" bench-gate "$value" --history "$hist" ${flags[@]+"${flags[@]}"}); rc=$?
echo "$verdict"
if (( rc > 3 )) || { (( rc != 0 )) && [[ -z $verdict ]]; }; then
  echo "::error::bench $name: the gate itself failed (exit $rc); no verdict"; exit 1
fi
jq -nc --arg n "$name" --argjson v "$value" --arg m "$BENCH_METRIC" --argjson r "$runs" --arg s "$(IFS=,; echo "${samples[*]}")" '{name:$n,value:$v,metric:$m,runs:$r,samples:($s|split(",")|map(tonumber))}' > "$out" || { echo "::error::bench $name: could not write the record"; exit 1; }
{ echo "### bench $name"; echo "median of $runs runs after a warm-up: ${samples[*]}"; echo '```'; echo "$verdict"; echo '```'; } >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
case $rc in
  0) exit 0 ;;
  3) if jq -e 'index("bench-approved")' <<<"${PR_LABELS:-null}" >/dev/null 2>&1; then echo "::warning::bench $name Acceptable: approved by label bench-approved"; exit 0; fi
     echo "::error::bench $name is Acceptable (beyond the noise-scaled tolerance, up to 2.5x it): a reviewer must apply the bench-approved label"; exit 1 ;;
  *) echo "::error::bench $name blocked ($(jq -r .class <<<"$verdict" 2>/dev/null))"; exit 1 ;;
esac
