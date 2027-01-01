#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# proven-bench-relative.sh: the RELATIVE bench gate. Measures the change against its base IN THE SAME JOB,
# so runner speed and drift cancel (an absolute stored baseline compares different machines and goes stale).
#   Paired and interleaved: base, head, base, head, ... for N rounds (one discarded warm-up per side first).
#   Statistic: the per-round ratio (head/base for lower-is-better, base/head for higher-is-better), gated on
#   its median and a 95% bootstrap CI of that median with a FIXED seed (deterministic: same inputs, same verdict).
#   OK            CI upper <= BENCH_OK_UPPER   (default 1.10)
#   Unacceptable  CI lower >  BENCH_BAD_LOWER  (default 1.25)   -> exit 1
#   Inconclusive  otherwise: rerun ONCE with 2N rounds; still inconclusive -> ::warning:: naming the numbers
#                 and the record says Inconclusive (never a silent pass).
# FAIL CLOSED: a missing/empty base directory, or BENCH_COMMAND failing on either side, fails the lane with the
# cause. There is no silent fallback to the absolute baseline (that mode needs BENCH_MODE=absolute).
# Env: BENCH_NAME BENCH_COMMAND BENCH_METRIC LOWER_IS_BETTER BENCH_BASE_DIR BENCH_HEAD_DIR(default $PWD)
#      BENCH_ROUNDS (5..25, default 9) BENCH_OK_UPPER BENCH_BAD_LOWER BENCH_SEED RUNNER_TEMP PROVEN_GATE PR_LABELS
# WORKLOAD: when base and head declare different [bench.NAME] workload values, the ratio is measured and recorded
#   (class WorkloadChanged, measured_class) but not graded; it passes only with the bench-approved label (exit 1 otherwise).
set -uo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
name=${BENCH_NAME:?} tmp=${RUNNER_TEMP:-/tmp}
out="$tmp/bench-$name.json"
die() { echo "::error::bench $name (relative): $*"; exit 1; }
rounds=${BENCH_ROUNDS:-9}
[[ $rounds =~ ^[0-9]+$ ]] && (( rounds >= 5 && rounds <= 25 )) || die "BENCH_ROUNDS must be an integer from 5 to 25, got '$rounds'"
base_dir=${BENCH_BASE_DIR:-}; head_dir=${BENCH_HEAD_DIR:-$PWD}
[[ -n $base_dir && -d $base_dir && -n $(ls -A "$base_dir" 2>/dev/null) ]] || die "the base checkout is missing or empty (BENCH_BASE_DIR='$base_dir'); relative mode does not fall back to the absolute baseline"
[[ -d $head_dir ]] || die "the head directory is missing (BENCH_HEAD_DIR='$head_dir')"
gflags=(); [[ ${LOWER_IS_BETTER:-true} == false ]] && gflags+=(--higher-is-better)
gflags+=(${BENCH_OK_UPPER:+--ok-upper "$BENCH_OK_UPPER"} ${BENCH_BAD_LOWER:+--bad-lower "$BENCH_BAD_LOWER"} ${BENCH_SEED:+--seed "$BENCH_SEED"})
gate=${PROVEN_GATE:-$(bash "$here/proven-gate-bin.sh")} || die "proven-gate failed to build"
[[ -x $gate ]] || die "proven-gate binary missing: $gate"
# The workload each side declares ([bench.NAME] workload in its own .proven.toml; empty when undeclared). Two
# checkouts that declare different workloads run different jobs: their ratio is measured and shown, never graded,
# and the change needs a reviewer's bench-approved label. An unreadable declaration fails closed.
wl_head=$("$gate" bench-workload "$head_dir" "$name") || die "could not read the head's declared workload (above)"
wl_base=$("$gate" bench-workload "$base_dir" "$name") || die "could not read the base's declared workload (above)"
dirlabel="head/base ratio"; [[ ${LOWER_IS_BETTER:-true} == false ]] && dirlabel="base/head ratio (higher is better)"

measure() { # <dir>: one run in that checkout -> its value on stdout; nonzero when the command failed
  local d=$1
  if [[ ${BENCH_METRIC:-seconds} == seconds ]]; then
    local s e; s=$(date +%s.%N); (cd "$d" && bash -o pipefail -c "$BENCH_COMMAND" > /dev/null) || return 1
    e=$(date +%s.%N); awk -v s="$s" -v e="$e" 'BEGIN{printf "%.6f", e-s}'
  else
    local res v; res=$(cd "$d" && bash -o pipefail -c "$BENCH_COMMAND") || return 1
    v=$(tail -n1 <<<"$res"); [[ $v =~ ^[0-9]+(\.[0-9]+)?$ ]] && awk -v v="$v" 'BEGIN{exit !(v>0)}' || { echo "::error::bench $name: last output line is not a positive number: $v" >&2; return 1; }
    printf '%s' "$v"
  fi
}
side_fail() { die "BENCH_COMMAND failed on the $1 side ($2)"; }
measure "$base_dir" >/dev/null || side_fail base "warm-up"
measure "$head_dir" >/dev/null || side_fail head "warm-up"

attempt() { # <rounds>: sets VERDICT RC BASE HEAD
  local n=$1 b h bs=() hs=() i
  for ((i = 1; i <= n; i++)); do
    b=$(measure "$base_dir") || side_fail base "round $i of $n"; bs+=("$b")
    h=$(measure "$head_dir") || side_fail head "round $i of $n"; hs+=("$h")
  done
  BASE=$(IFS=,; echo "${bs[*]}"); HEAD=$(IFS=,; echo "${hs[*]}")
  VERDICT=$("$gate" bench-compare --base "$BASE" --head "$HEAD" ${gflags[@]+"${gflags[@]}"}); RC=$?
  echo "bench $name rounds=$n base=[$BASE] head=[$HEAD]"; echo "$VERDICT"
  if (( RC > 4 )) || { (( RC != 0 )) && [[ -z $VERDICT ]]; }; then die "the gate itself failed (exit $RC); no verdict"; fi
}
echo "bench $name: RELATIVE mode (paired, interleaved, base vs head in this job)"
attempt "$rounds"
if [[ $wl_base != "$wl_head" ]]; then
  from=${wl_base:-(undeclared)} to=${wl_head:-(undeclared)} measured=$(jq -r .class <<<"$VERDICT")
  printf '%s\n' "$VERDICT" | jq -c --arg n "$name" --arg l "$dirlabel" --arg b "$wl_base" --arg h "$wl_head" \
    '{name:$n, mode:"relative", value:.median_ratio, metric:$l} + . + {class:"WorkloadChanged", measured_class:.class, workload:{base:$b, head:$h}}' > "$out" || die "could not write the record"
  { echo "### bench $name (relative)"; echo "workload changed from \`$from\` to \`$to\`: $dirlabel $(jq -r .median_ratio <<<"$VERDICT") measured ($measured), **not graded**"; echo '```'; echo "$VERDICT"; echo '```'; } >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
  if jq -e 'index("bench-approved")' <<<"${PR_LABELS:-null}" >/dev/null 2>&1; then
    echo "::warning::bench $name: workload changed from '$from' to '$to'; measured $dirlabel $(jq -r .median_ratio <<<"$VERDICT") ($measured), not graded; approved by label bench-approved"; exit 0
  fi
  echo "::error::bench $name: workload changed from '$from' to '$to' ([bench.$name] workload in .proven.toml): the two sides run different jobs, so the measured $dirlabel $(jq -r .median_ratio <<<"$VERDICT") ($measured) is not graded; a reviewer must apply the bench-approved label"; exit 1
fi
FIRST=""
if (( RC == 4 )); then
  FIRST=$VERDICT
  echo "::notice::bench $name Inconclusive at $rounds rounds; rerunning once with $((2 * rounds)) rounds"
  attempt $((2 * rounds))
fi
class=$(jq -r .class <<<"$VERDICT")
printf '%s\n' "$VERDICT" | jq -c --arg n "$name" --arg l "$dirlabel" --arg f "$FIRST" '{name:$n, mode:"relative", value:.median_ratio, metric:$l} + . + (if $f == "" then {} else {first_attempt: ($f|fromjson)} end)' > "$out" || die "could not write the record"
{ echo "### bench $name (relative)"; echo "median base $(jq -r .base_median <<<"$VERDICT"), head $(jq -r .head_median <<<"$VERDICT"), $dirlabel $(jq -r .median_ratio <<<"$VERDICT"), 95% CI $(jq -c .ci95 <<<"$VERDICT"): **$class**"; echo '```'; echo "$VERDICT"; echo '```'; } >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
case $RC in
  0) exit 0 ;;
  4) echo "::warning::bench $name INCONCLUSIVE after rerun: median ratio $(jq -r .median_ratio <<<"$VERDICT"), 95% CI $(jq -c .ci95 <<<"$VERDICT") (OK needs upper <= $(jq -r .ok_upper <<<"$VERDICT"), Unacceptable needs lower > $(jq -r .bad_lower <<<"$VERDICT")); base=[$BASE] head=[$HEAD]"; exit 0 ;;
  *) echo "::error::bench $name Unacceptable: $dirlabel (median) $(jq -r .median_ratio <<<"$VERDICT"), 95% CI $(jq -c .ci95 <<<"$VERDICT") lower bound > $(jq -r .bad_lower <<<"$VERDICT")"; exit 1 ;;
esac
