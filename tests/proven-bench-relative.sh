#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# Controls for scripts/proven-bench-relative.sh (the paired, interleaved, relative bench gate) and
# `proven-gate bench-compare`. Base and head are real directories; the bench command reads a per-checkout
# `cost` file (seconds to sleep), so a "slower head" is a real, injected sleep. Example-based regression controls.
set -uo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
gate=$(bash "$root/scripts/proven-gate-bin.sh") || { echo "FAIL proven-gate did not build"; exit 1; }
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
pass=0 bad=0
ok() { pass=$((pass + 1)); echo "ok   $*"; }
no() { bad=$((bad + 1)); echo "FAIL $*"; }
mk() { mkdir -p "$work/$1"; printf '%s\n' "$2" > "$work/$1/cost"; }   # mk <dir> <sleep-seconds>
CMD='sleep "$(cat cost)"'
# run <name> <base> <head> <command> [rounds] [extra env...]; sets RC OUT REC
run() {
  local n=$1 b=$2 h=$3 c=$4 r=${5:-5}; shift 5 2>/dev/null || shift $#
  rm -f "$work/bench-$n.json"
  OUT=$(env -u GH_TOKEN PROVEN_GATE="$gate" RUNNER_TEMP="$work" BENCH_NAME="$n" BENCH_METRIC=seconds BENCH_COMMAND="$c" \
        BENCH_BASE_DIR="$b" BENCH_HEAD_DIR="$h" BENCH_ROUNDS="$r" "$@" bash "$root/scripts/proven-bench-run.sh" 2>&1); RC=$?
  REC=$(cat "$work/bench-$n.json" 2>/dev/null || echo '{}')
}
expect() { if [[ $RC == "$2" && ( -z ${3:-} || $OUT == *"$3"* ) ]]; then ok "$1"; else no "$1 (rc=$RC want $2: $(tr '\n' ' ' <<<"$OUT" | cut -c1-300))"; fi; }

mk base 0.05; mk same 0.05; mk slow 0.15; mk bad_empty ""; : > "$work/bad_empty/cost"; rm -rf "$work/empty"; mkdir "$work/empty"
echo "relative bench gate:"
run eq    "$work/base" "$work/same" "$CMD"; expect 'equal head and base is OK (exit 0)' 0
# 5 rounds, or 10 when the first attempt was Inconclusive on a busy machine (the gate then reruns once at 2N and records first_attempt)
jq -e '.class=="OK" and .mode=="relative" and ((.base|length)==5 and (.head|length)==5 and (has("first_attempt")|not) or (.base|length)==10 and (.head|length)==10 and (.first_attempt.class=="Inconclusive")) and (.ci95|length)==2 and .median_ratio>0' <<<"$REC" >/dev/null 2>&1 \
  && ok 'the record carries per-round times, both medians, the ratio, the CI and the verdict' || no "record shape: $REC"
[[ $OUT == *"RELATIVE mode"* && $OUT == *"rounds=5 base=["* ]] && ok 'the job log shows the mode and the per-round times' || no "log: $OUT"
run slowh "$work/base" "$work/slow" "$CMD"; expect 'a slower head (sleep injected, 3x) is Unacceptable (exit 1)' 1 "Unacceptable"
run slowb "$work/slow" "$work/base" "$CMD"; expect 'a FASTER head is OK' 0
# determinism: identical samples + seed -> identical verdict and CI
a=$("$gate" bench-compare --base 1,1.1,0.9,1,1.05,1,0.95,1,1.1 --head 1,1.3,0.9,1.4,1.05,1,1.2,1,1.1); b=$("$gate" bench-compare --base 1,1.1,0.9,1,1.05,1,0.95,1,1.1 --head 1,1.3,0.9,1.4,1.05,1,1.2,1,1.1)
[[ -n $a && $a == "$b" ]] && ok 'determinism: the same inputs and seed give the same verdict and CI' || no "nondeterministic: $a vs $b"
# fixed, widely dispersed literals (no awk rand(): its output differs between awk implementations)
B25=1.00,1.31,0.82,1.12,0.95,1.44,0.88,1.05,1.21,0.79,1.36,0.91,1.08,1.52,0.85,1.17,0.97,1.28,0.76,1.10,1.40,0.93,1.03,1.25,0.89
H25=1.10,0.80,1.50,0.95,1.35,0.85,1.20,1.45,0.90,1.05,1.30,0.78,1.15,1.40,0.98,1.25,0.83,1.55,1.02,1.33,0.87,1.18,1.42,0.92,1.08
c1=$("$gate" bench-compare --base "$B25" --head "$H25" --seed 1 | jq -c .ci95); c1b=$("$gate" bench-compare --base "$B25" --head "$H25" --seed 1 | jq -c .ci95)
c2=$(for sd in $(seq 2 40); do "$gate" bench-compare --base "$B25" --head "$H25" --seed $sd | jq -c .ci95; done | sort -u | wc -l)
[[ $c1 == "$c1b" && $c2 -ge 2 ]] && ok 'other seeds can move the CI (the seed is really used); the same seed never does' || no "seed ignored: $c1 $c2"
# noisy but equal: never Unacceptable
for s in 1 2 3 4 5 6 7 8; do
  b=$(awk -v s=$s 'BEGIN{srand(s); for(i=0;i<9;i++) printf "%s%.4f", (i?",":""), 1+0.15*(rand()-0.5)}'); h=$(awk -v s=$((s+100)) 'BEGIN{srand(s); for(i=0;i<9;i++) printf "%s%.4f", (i?",":""), 1+0.15*(rand()-0.5)}')
  "$gate" bench-compare --base "$b" --head "$h" >/dev/null 2>&1; r=$?
  [[ $r == 0 || $r == 4 ]] || { no "noisy-but-equal seed $s was Unacceptable/err (rc=$r)"; continue; }
done; (( bad == 0 )) && ok 'noisy-but-equal samples (8 draws, +-7.5% jitter) are OK or Inconclusive, never Unacceptable'
# Inconclusive: reruns once with 2N rounds, then warns naming the numbers, never silent. A stub gate that always
# answers Inconclusive makes this path deterministic (real timing cannot be forced onto a borderline).
mk mid0 0.0575
cat > "$work/stubgate" <<STUB
#!/usr/bin/env bash
[[ \${1:-} == bench-workload ]] && exec "$gate" "\$@"   # only the comparison is stubbed
echo '{"mode":"relative","class":"Inconclusive","rounds":0,"base_median":0.05,"head_median":0.0575,"median_ratio":1.15,"ci95":[1.05,1.22],"ok_upper":1.1,"bad_lower":1.25}'; exit 4
STUB
chmod +x "$work/stubgate"
run inc "$work/base" "$work/mid0" "$CMD" 5 PROVEN_GATE="$work/stubgate"
if [[ $RC == 0 && $OUT == *"rerunning once with 10 rounds"* && $OUT == *"::warning::bench inc INCONCLUSIVE after rerun: median ratio 1.15"* && $(jq -r .class <<<"$REC") == Inconclusive ]]; then ok 'Inconclusive reruns once with 2N rounds, then warns with the numbers and records Inconclusive (not silent)'; else no "inconclusive path: rc=$RC $(tr '\n' ' ' <<<"$OUT" | cut -c1-400)"; fi
[[ $(grep -c 'rounds=' <<<"$OUT") == 2 ]] && ok 'it reruns exactly once (two attempts, 5 then 10 rounds)' || no 'rerun count'
# configurable thresholds: with a tight OK bound a 15% slowdown is not OK; with a loose bad bound it is not Unacceptable
"$gate" bench-compare --base 1,1,1,1,1,1,1,1,1 --head 1.15,1.15,1.15,1.15,1.15,1.15,1.15,1.15,1.15 >/dev/null; [[ $? == 4 ]] && ok 'exact 1.15x with default thresholds: Inconclusive (exit 4)' || no 'default thresholds'
"$gate" bench-compare --base 1,1,1,1,1,1,1,1,1 --head 1.15,1.15,1.15,1.15,1.15,1.15,1.15,1.15,1.15 --ok-upper 1.2 >/dev/null; [[ $? == 0 ]] && ok 'configurable: --ok-upper 1.2 makes the same 1.15x OK' || no 'ok-upper'
"$gate" bench-compare --base 1,1,1,1,1,1,1,1,1 --head 1.15,1.15,1.15,1.15,1.15,1.15,1.15,1.15,1.15 --bad-lower 1.1 --ok-upper 1.05 >/dev/null; [[ $? == 1 ]] && ok 'configurable: --bad-lower 1.1 makes the same 1.15x Unacceptable' || no 'bad-lower'

echo "fail closed:"
run nob "$work/nonexistent" "$work/same" "$CMD";  expect 'a missing base checkout FAILS with the cause' 1 "base checkout is missing"
run emp "$work/empty" "$work/same" "$CMD";        expect 'an empty base checkout FAILS with the cause' 1 "missing or empty"
run nobv "" "$work/same" "$CMD";                  expect 'no BENCH_BASE_DIR FAILS (no silent absolute fallback)' 1 "does not fall back"
run cmdh "$work/base" "$work/same" 'cd . && [ "$(cat cost)" != 0.05 ] || { [ "$PWD" = "'"$work"'/same" ] && exit 7; sleep 0.01; }' ; expect 'BENCH_COMMAND failing on the HEAD side FAILS' 1 "failed on the head side"
run cmdb "$work/base" "$work/same" 'cd . && [ "$(cat cost)" != 0.05 ] || { [ "$PWD" = "'"$work"'/base" ] && exit 7; sleep 0.01; }' ; expect 'BENCH_COMMAND failing on the BASE side FAILS' 1 "failed on the base side"
run rnd "$work/base" "$work/same" "$CMD" 3;       expect 'BENCH_ROUNDS out of range (3) is refused' 1 "BENCH_ROUNDS must be"
run mode "$work/base" "$work/same" "$CMD" 5 BENCH_MODE=bogus; expect 'an unknown BENCH_MODE is refused' 1 "BENCH_MODE must be"
run abs "$work/base" "$work/same" 'echo 100' 5 BENCH_MODE=absolute BENCH_HISTORY_OVERRIDE=100,100,101,99,100,100,100,101,99,100 BENCH_METRIC=number
[[ $OUT == *"ABSOLUTE mode (explicit opt-in)"* ]] && ok 'absolute mode is only reachable by explicit opt-in and is labelled as such' || no "absolute label: $OUT"
# the default really is relative: no BENCH_MODE -> relative
[[ $(jq -r .mode <<<"$(run eq2 "$work/base" "$work/same" "$CMD"; echo "$REC")") == relative ]] && ok 'with BENCH_MODE unset the lane is relative' || no 'default mode'

echo "base resolution (scripts/proven-bench-base.sh):"
bb() { OUT=$(cd "$1" && shift && env -u GH_TOKEN -u GITHUB_SHA "$@" bash "$root/scripts/proven-bench-base.sh" 2>"$work/bb.err"); RC=$?; ERR=$(cat "$work/bb.err"); }
g() { git -c user.email=t@t -c user.name=t -c commit.gpgsign=false "$@"; }
rm -rf "$work/o" "$work/c"; git init -q -b main "$work/o"; ( cd "$work/o" && echo 1 >f && git add f && g commit -qm m1 && echo 2 >f && g commit -qam m2 )
fork=$(git -C "$work/o" rev-parse HEAD)
git -C "$work/o" checkout -q -b feat; ( cd "$work/o" && echo 3 >f && g commit -qam f1 && echo 4 >f && g commit -qam f2 ); git -C "$work/o" checkout -q main; ( cd "$work/o" && echo 5 >f && g commit -qam m3 ); git -C "$work/o" branch -q -f dflt main
git clone -q --no-tags --depth=1 -b feat "file://$work/o" "$work/c" 2>/dev/null
headsha=$(git -C "$work/c" rev-parse HEAD)
S=1111111111111111111111111111111111111111
bb "$work/c" BASE_SHA=$S DEFAULT_BRANCH=main;                         [[ $RC == 0 && $OUT == "$S" ]] && ok 'a usable event base is used as is' || no "usable: $OUT $ERR"
bb "$work/c" BASE_SHA=0000000000000000000000000000000000000000 DEFAULT_BRANCH=main GITHUB_SHA=$headsha
[[ $RC == 0 && $OUT == "$fork" ]] && ok 'zero `before` resolves to the merge-base with the default branch (shallow clone deepened)' || no "zero before: rc=$RC out=$OUT want $fork: $ERR"
bb "$work/c" BASE_SHA= DEFAULT_BRANCH=main GITHUB_SHA=$headsha;       [[ $RC == 0 && $OUT == "$fork" ]] && ok 'an empty base resolves the same way' || no "empty base: $OUT $ERR"
bb "$work/c" BASE_SHA=0000000000000000000000000000000000000000 DEFAULT_BRANCH=nosuch GITHUB_SHA=$headsha
[[ $RC == 1 && -z $OUT && $ERR == *"fetching origin/nosuch"* ]] && ok 'an unresolvable default branch FAILS with its cause' || no "nosuch: rc=$RC $ERR"
bb "$work/c" BASE_SHA=0000000000000000000000000000000000000000 GITHUB_SHA=$headsha; [[ $RC == 1 && $ERR == *"no default branch"* ]] && ok 'no default branch FAILS with its cause' || no "nodefault: $ERR"
git -C "$work/o" checkout -q --orphan unrelated; ( cd "$work/o" && git rm -qrf . >/dev/null 2>&1; echo u >f && git add f && g commit -qm u ); git -C "$work/o" branch -q -f feat2 unrelated; git -C "$work/o" checkout -q main
rm -rf "$work/c2"; git clone -q --no-tags --depth=1 -b feat2 "file://$work/o" "$work/c2" 2>/dev/null; h2=$(git -C "$work/c2" rev-parse HEAD)
bb "$work/c2" BASE_SHA=0000000000000000000000000000000000000000 DEFAULT_BRANCH=main GITHUB_SHA=$h2
[[ $RC == 1 && $ERR == *"no merge-base"* ]] && ok 'histories with no merge-base (unresolvable) FAIL with the cause' || no "nomb: rc=$RC $ERR"
bb "$work/c" BASE_SHA=zzz DEFAULT_BRANCH=nosuch GITHUB_SHA=$headsha;  [[ $RC == 1 ]] && ok 'a malformed base is not trusted (falls to the merge-base path, which fails here)' || no "malformed: $OUT"

echo "review-driven controls:"
# the workflow must not swallow a failing base resolver (echo "sha=$(cmd)" writes an empty sha and compares a tree with itself)
wf="$root/.github/workflows/proven.yml"
! grep -qF 'echo "sha=$(' "$wf" && grep -qF 'proven-bench-base.sh") || exit 1' "$wf" && grep -qF '[[ $sha =~ ^[0-9a-f]{40}$ ]]' "$wf" \
  && ok 'the workflow fails the lane when the base resolver fails or prints no SHA (no empty-ref checkout)' || no 'workflow swallows a failing base resolver'
# a resolver failure under the same shell the workflow uses yields a nonzero step, not an empty sha
r=$(bash -e -o pipefail -c 'sha=$(bash "$1") || exit 1; echo "sha=$sha"' _ "$root/scripts/proven-bench-base.sh" 2>/dev/null </dev/null); rc=$?
[[ $rc == 1 && -z $r ]] && ok 'with no base and no default branch the resolver step exits 1 and writes nothing' || no "resolver step: rc=$rc out=$r"
# relative records must never be read as absolute baseline history
grep -qF "if: matrix.mode == 'absolute' && github.ref" "$wf" && ok 'the history artifact is uploaded only by absolute lanes' || no 'relative lanes still upload proven-bench-NAME'
expr=$(sed -n "s/.*v=\$(jq -r '\([^']*\)' .*/\1/p" "$root/scripts/proven-bench-run.sh" | head -1)
[[ -n $expr ]] && [[ $(printf '%s' '{"name":"x","mode":"relative","value":1.02}' | jq -r "$expr") == "" && $(printf '%s' '{"name":"x","value":0.87,"runs":5}' | jq -r "$expr") == "0.87" ]] \
  && ok 'the absolute history reader skips relative records and keeps absolute ones' || no "history reader expr: '$expr'"
# the planner keeps integer thresholds and rejects invalid settings instead of defaulting
pd=$(mktemp -d -p "$work"); printf 'schema = "proven/manifest/v1"\n[bench.a]\ncommand="true"\nok_upper=1\nbad_lower=2\n[bench.b]\ncommand="true"\nrounds=3\n[bench.c]\ncommand="true"\nok_upper="x"\n[bench.d]\ncommand="true"\nok_upper=1.3\nbad_lower=1.2\n[bench.e]\ncommand="true"\n' > "$pd/.proven.toml"
pl=$("$gate" detect "$pd" 2>/dev/null)
[[ $(jq -r '.benches[]|select(.name=="a")|"\(.ok_upper) \(.bad_lower)"' <<<"$pl") == "1.0 2.0" ]] && ok 'integer thresholds (ok_upper = 1, bad_lower = 2) are preserved, not replaced by the defaults' || no "integer thresholds: $pl"
[[ $(jq -r '.errors|map(select(test("bench.b.*rounds")))|length' <<<"$pl") == 1 && $(jq -r '.errors|map(select(test("bench.c.*ok_upper")))|length' <<<"$pl") == 1 && $(jq -r '.errors|map(select(test("bench.d.*bad_lower")))|length' <<<"$pl") == 1 && $(jq -r '[.benches[].name]|join(",")' <<<"$pl") == "a,e" ]] \
  && ok 'invalid rounds, a non-numeric threshold and bad_lower < ok_upper are plan errors (the bench is dropped, never defaulted)' || no "invalid settings: $pl"
# the record keeps BOTH attempts after an Inconclusive rerun, and the label follows the direction
run fa "$work/base" "$work/mid0" "$CMD" 5 PROVEN_GATE="$work/stubgate"
jq -e '.class=="Inconclusive" and .first_attempt.class=="Inconclusive" and .metric=="head/base ratio"' <<<"$REC" >/dev/null 2>&1 && ok 'the record keeps the first attempt (first_attempt) next to the rerun, and labels the ratio head/base' || no "record: $REC"
run hb "$work/base" "$work/same" 'echo 100' 5 BENCH_METRIC=number LOWER_IS_BETTER=false
jq -e '.metric=="base/head ratio (higher is better)"' <<<"$REC" >/dev/null 2>&1 && ok 'higher-is-better records are labelled base/head, not head/base' || no "label: $REC"

echo "declared workload ([bench.NAME] workload):"
# wl <dir> <cost> <workload-toml-value or ""> : a checkout whose manifest declares that workload for bench "wl"
wl() { mk "$1" "$2"; { printf 'schema = "proven/manifest/v1"\n[bench.wl]\ncommand = "true"\n'; [[ -n $3 ]] && printf 'workload = %s\n' "$3"; } > "$work/$1/.proven.toml"; }
wl wb1 0.05 '"1"'; wl wh1slow 0.15 '"1"'; wl wh2slow 0.15 '"2"'; wl wh2same 0.05 '"2"'; wl wbnone 0.05 ''; wl wbbad 0.05 '3'
run wl "$work/wb1" "$work/wh1slow" "$CMD"; expect 'the same workload on both sides is graded as before: a slower head is Unacceptable' 1 "Unacceptable"
[[ $OUT != *"workload changed"* ]] && ok 'an unchanged workload is never reported as changed' || no "unchanged reported as changed: $OUT"
run wl "$work/wb1" "$work/wh1slow" "$CMD" 5 PR_LABELS='["bench-approved"]'; expect 'bench-approved does NOT rescue an Unacceptable ratio when the workload is unchanged' 1 "Unacceptable"
run wl "$work/wb1" "$work/wh2slow" "$CMD"; expect "a changed workload is not graded and, without the label, FAILS naming both values" 1 "workload changed from '1' to '2'"
jq -e '.class=="WorkloadChanged" and .measured_class=="Unacceptable" and .workload.base=="1" and .workload.head=="2" and .median_ratio>1' <<<"$REC" >/dev/null 2>&1 \
  && ok 'the record keeps the measurement (measured_class, ratio) and both workloads, under class WorkloadChanged' || no "workload record: $REC"
[[ $(grep -c 'rounds=' <<<"$OUT") == 1 ]] && ok 'a changed workload is measured once (no Inconclusive rerun)' || no 'workload rerun count'
run wl "$work/wb1" "$work/wh2slow" "$CMD" 5 PR_LABELS='["bench-approved"]'; expect 'with the bench-approved label a changed workload passes, warning with the measurement' 0 "approved by label bench-approved"
[[ $OUT == *"::warning::"*"not graded"* ]] && ok 'the approved pass is a warning that says it was not graded (never silent)' || no "approved pass not loud: $OUT"
run wl "$work/wbnone" "$work/wh2same" "$CMD"; expect 'declaring a workload where the base has none is a change too, even at equal speed' 1 "from '(undeclared)' to '2'"
run wl "$work/wbbad" "$work/wh2same" "$CMD"; expect 'a malformed workload in the base manifest FAILS closed' 1 "could not read the base's declared workload"
[[ $("$gate" bench-workload "$work/empty" wl; echo "rc=$?") == $'\nrc=0' ]] && ok 'bench-workload: no manifest is the undeclared workload (empty, exit 0)' || no 'bench-workload with no manifest'
"$gate" bench-workload "$work/wbbad" wl >/dev/null 2>&1; [[ $? == 2 ]] && ok 'bench-workload: a non-string workload is exit 2' || no 'bench-workload malformed rc'
pw=$(mktemp -d -p "$work"); printf 'schema = "proven/manifest/v1"\n[bench.x]\ncommand="true"\nworkload="deed-profile"\n[bench.y]\ncommand="true"\nworkload=""\n[bench.z]\ncommand="true"\n' > "$pw/.proven.toml"
pl=$("$gate" detect "$pw" 2>/dev/null)
[[ $(jq -r '[.benches[]|"\(.name)=\(.workload)"]|join(",")' <<<"$pl") == "x=deed-profile,z=" && $(jq -r '.errors|map(select(test("bench.y.*workload")))|length' <<<"$pl") == 1 ]] \
  && ok 'the planner carries the declared workload and rejects an empty one (the bench is dropped, never defaulted)' || no "planner workload: $pl"

echo "control: the harness observes a failure"
"$gate" bench-compare --base 1,1,1 --head 2,2 >/dev/null 2>&1; [[ $? == 2 ]] && ok 'control: mismatched round counts are rejected (exit 2)' || no 'control rc'
( exit 1 ); [[ $? == 1 ]] && ok 'control: a nonzero status is observed as a failure (the harness can see red)' || no 'control'
echo "proven-bench-relative: $pass passed, $bad failed"
((bad == 0))
