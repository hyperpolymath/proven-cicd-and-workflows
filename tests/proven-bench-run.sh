#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# Controls for scripts/proven-bench-run.sh (median of N >= 5 runs after a warm-up) and the noise-scaled tolerance of
# `proven-gate bench-gate` (max(20%, 3 x spread)). Offline: the baseline history is injected through
# BENCH_HISTORY_OVERRIDE, which the script honours only when GH_TOKEN is unset. Timing controls use `sleep`, so a
# heavily loaded machine can disturb them; the deterministic controls print their own numbers instead.
# Example-based regression controls, not formally proven tests.
set -uo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
gate=$(bash "$root/scripts/proven-gate-bin.sh") || { echo "FAIL proven-gate did not build"; exit 1; }
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
pass=0 bad=0
ok() { pass=$((pass + 1)); echo "ok   $*"; }
no() { bad=$((bad + 1)); echo "FAIL $*"; }
# run <name> <metric> <command> <history> [runs]; sets RC OUT REC (the recorded json)
run() {
  rm -f "$work/bench-$1.json"
  OUT=$(env -u GH_TOKEN -u GITHUB_EVENT_NAME BENCH_MODE=absolute PROVEN_GATE="$gate" RUNNER_TEMP="$work" BENCH_NAME="$1" BENCH_METRIC="$2" BENCH_COMMAND="$3" \
        BENCH_HISTORY_OVERRIDE="$4" ${5:+BENCH_RUNS=$5} bash "$root/scripts/proven-bench-run.sh" 2>&1); RC=$?
  REC=$(cat "$work/bench-$1.json" 2>/dev/null || echo '{}')
}
expect() { # <name> <rc> [output fragment]
  if [[ $RC == "$2" && ( -z ${3:-} || $OUT == *"$3"* ) ]]; then ok "$1"; else no "$1 (rc=$RC want $2: $(tr '\n' ' ' <<< "$OUT" | cut -c1-240))"; fi
}
# a command that prints the next number of a sequence on each call (the first call is the warm-up)
seqcmd() { # <name> <numbers...>
  local n=$1; shift; printf '%s\n' "$@" > "$work/seq-$n"; echo 0 > "$work/idx-$n"
  echo "i=\$(( \$(cat $work/idx-$n) + 1 )); echo \$i > $work/idx-$n; sed -n \"\${i}p\" $work/seq-$n"
}
QUIET="100,100,101,99,100,100,100,101,99,100"
NOISY="100,121,100,102,99,100,119,101,100,98"

# --- the median of N timed runs after one warm-up
c=$(seqcmd m1 9999 12 100 11 13 12); run m1 number "$c" "$QUIET"
jq -e '.value == 12 and .runs == 5 and .samples == [12,100,11,13,12]' <<< "$REC" >/dev/null 2>&1 && ok 'the value is the median (12) of 5 timed runs; the warm-up (9999) and the outlier (100) do not move it' || no "median: $REC"
c=$(seqcmd m2 9999 10 20 30 40 50 60); run m2 number "$c" "$QUIET" 6
jq -e '.value == 35' <<< "$REC" >/dev/null 2>&1 && ok 'an even N takes the mean of the two middle samples (6 runs: 35)' || no "even median: $REC"
c=$(seqcmd m3 7 1 2 3); run m3 number "$c" "$QUIET"
expect 'a command that produces fewer values than runs fails closed (not a short median)' 1
for rv in 4 0 26 abc; do run r1 number "echo 100" "$QUIET" "$rv"; expect "BENCH_RUNS=$rv is refused (5 to 25)" 1 "BENCH_RUNS must be"; done
run f1 number 'echo 100; [ -f '"$work"'/f1 ] && exit 1; touch '"$work"'/f1' "$QUIET"; expect 'a failing timed run fails the bench' 1 "failed"
run f2 number 'exit 3' "$QUIET"; expect 'a failing warm-up fails the bench' 1 "warm-up run failed"
run f3 number 'echo notanumber' "$QUIET"; expect 'a non-numeric last line fails the bench' 1 "not a number"

# --- the noise-scaled tolerance (deterministic numbers)
run n1 number 'echo 125' "$QUIET"; expect 'quiet baseline: +25% is Acceptable and needs the label (exit 1 without it)' 1 "Acceptable"
run n2 number 'echo 125' "$NOISY"; expect 'runner-swing baseline: the same +25% is Ordinary (the tolerance widened)' 0 "Ordinary"
[[ $(jq -r .tolerance_pct <<< "$(grep -o '{.*}' <<< "$OUT" | head -1)") != 20 ]] && ok 'the verdict states the widened tolerance' || no "tolerance not stated: $OUT"
run n3 number 'echo 200' "$NOISY"; expect 'planted slowdown (2x) is Unacceptable even against a noisy baseline' 1 "Unacceptable"
run n4 number 'echo 100' "$NOISY"; expect 'an unchanged value against a noisy baseline is Ordinary' 0 "Ordinary"
run n5 number 'echo 100' "50,200,60,190,55,210,70,180,40,220"; expect 'a baseline too noisy to gate fails closed (TooNoisy, never a pass)' 1 "TooNoisy"

# --- timing: the unchanged command is Ordinary across 5 repeated runs; a planted 2x slowdown is Unacceptable
H="0.31,0.30,0.32,0.31,0.30,0.31,0.32,0.31,0.30,0.31"
allord=1; for i in 1 2 3 4 5; do run t$i seconds 'sleep 0.3' "$H"; [[ $RC == 0 && $OUT == *'"class":"Ordinary"'* ]] || { allord=0; echo "   run $i: rc=$RC $(tr '\n' ' ' <<< "$OUT" | cut -c1-160)"; }; done
(( allord )) && ok 'the unchanged command (sleep 0.3) is Ordinary across 5 repeated runs' || no 'the unchanged command was not Ordinary in all 5 runs'
run slow seconds 'sleep 0.6' "$H"; expect 'a planted 2x slowdown (sleep 0.6 vs 0.3) is Unacceptable' 1 "Unacceptable"

echo "proven-bench-run: $pass passed, $bad failed"
((bad == 0))
