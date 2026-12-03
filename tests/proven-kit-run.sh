#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# Controls for scripts/proven-kit-run.sh (layer-2 contract, S11) against fake kits. These prove the consumer's
# rules; they do not prove that PTB implements the contract (it does not yet). Example-based regression controls.
set -uo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
V=$root/scripts/proven-kit-run.sh
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
pass=0 bad=0
ok() { pass=$((pass + 1)); echo "ok   $*"; }
no() { bad=$((bad + 1)); echo "FAIL $*"; }
mkdir -p "$work/repo"
# kit <fake body>: a kit whose kit/run runs the body ($1 category, --lang L, --root R, --report P are in $@)
kit() { rm -rf "$work/kit"; mkdir -p "$work/kit/kit"; printf '#!/usr/bin/env bash\ncat=$1; lang=$3; report=$7\n%s\n' "$1" > "$work/kit/kit/run"; chmod +x "$work/kit/kit/run"; }
report() { # <executed> <passed> <failed> [schema] [category] [lang] [not_performed]
  printf '{"schema":"%s","category":"%s","lang":"%s","executed":%s,"passed":%s,"failed":%s,"skipped":0,"not_performed":%s}' "${4:-proven/test-report/v2}" "${5:-regression}" "${6:-rust}" "$1" "$2" "$3" "${7:-false}"
}
run() { OUT=$(bash "$V" "$work/kit" regression rust "$work/repo" "$work/out/report.json" 2>&1); RC=$?; }
expect() { if [[ $RC == "$2" && ( -z ${3:-} || $OUT == *"$3"* ) ]]; then ok "$1"; else no "$1 (rc=$RC want $2: $(tr '\n' ' ' <<< "$OUT" | cut -c1-200))"; fi; }

kit "printf '%s' '$(report 5 5 0)' > \"\$report\"; exit 0"; run; expect 'exit 0 with a valid counted report passes' 0 "passed (5 executed)"
kit "printf '%s' '$(report 5 3 2)' > \"\$report\"; exit 1"; run; expect 'exit 1 with a failing report fails' 1 "failed (2 of 5)"
kit "exit 2"; run; expect 'exit 2 means no check performed (distinct from failure)' 2 "kit exited 2"
kit "printf '%s' '$(report 0 0 0 proven/test-report/v2 regression rust true)' > \"\$report\"; exit 2"; run; expect 'exit 2 with not_performed report is still 2' 2
kit "exit 0"; run; expect 'exit 0 without any report is a failure (a pass nobody counted)' 1 "no report"
kit "printf '%s' '$(report 0 0 0)' > \"\$report\"; exit 0"; run; expect 'exit 0 with executed 0 is a failure (ER-A8)' 1 "executed is 0"
kit "printf '%s' '$(report 5 5 0 proven/test-report/v1)' > \"\$report\"; exit 0"; run; expect 'a v1 report is refused (the shape PTB writes today)' 1 "schema is"
# category 18 has the wire id `coupling` (not `drift`): the consumer passes the id through verbatim
runc() { OUT=$(bash "$V" "$work/kit" "$1" rust "$work/repo" "$work/out/report.json" 2>&1); RC=$?; }
kit "[[ \$cat == coupling ]] || exit 2; printf '%s' '$(report 3 3 0 proven/test-report/v2 coupling)' > \"\$report\"; exit 0"; runc coupling; expect 'the category id coupling reaches the kit verbatim and passes' 0 "passed (3 executed)"
kit "[[ \$cat == coupling ]] || exit 2; exit 0"; runc drift; expect 'the retired id drift is an unknown category: exit 2, never a pass' 2 "kit exited 2"
kit "printf '%s' '$(report 5 5 0 proven/test-report/v2 unit)' > \"\$report\"; exit 0"; run; expect 'a report for another category is refused' 1 "category is"
kit "printf '%s' '$(report 5 5 0 proven/test-report/v2 regression python)' > \"\$report\"; exit 0"; run; expect 'a report for another language is refused' 1 "lang is"
kit "printf '%s' '$(report 5 3 1)' > \"\$report\"; exit 0"; run; expect 'executed != passed + failed is refused' 1 "not passed + failed"
kit "printf '%s' '$(report 5 4 1)' > \"\$report\"; exit 0"; run; expect 'exit 0 but the report counts a failure: contradiction' 1 "counts 1 failed"
kit "printf '%s' '$(report 5 5 0)' > \"\$report\"; exit 1"; run; expect 'exit 1 but the report counts no failure: contradiction' 1 "counts no failure"
kit "printf '%s' '$(report 5 5 0 proven/test-report/v2 regression rust true)' > \"\$report\"; exit 0"; run; expect 'not_performed true with exit 0 is refused' 1 "not_performed is true"
# a stale report that cannot be removed stops the run before the kit starts (never accepted as this run's evidence)
mkdir -p "$work/out2/report.json/keep"; echo stale > "$work/out2/report.json/keep/x"; kit "touch \"$work/ran\"; exit 0"; rm -f "$work/ran"
OUT=$(bash "$V" "$work/kit" regression rust "$work/repo" "$work/out2/report.json" 2>&1); RC=$?; expect 'a stale report that cannot be removed: exit 2, the kit never ran' 2 "cannot remove the stale report"
[[ ! -e $work/ran ]] && ok 'the kit was not started after the failed removal' || no 'the kit ran after the failed removal'
kit "printf '{\"schema\":\"proven/test-report/v2\"' > \"\$report\"; exit 0"; run; expect 'a malformed report is refused' 1 "not valid JSON"
kit "printf '%s' '[1,2]' > \"\$report\"; exit 0"; run; expect 'a report that is not an object is refused' 1 "not a JSON object"
kit "printf '%s' '{\"schema\":\"proven/test-report/v2\",\"category\":\"regression\",\"lang\":\"rust\",\"executed\":\"5\",\"passed\":5,\"failed\":0,\"skipped\":0,\"not_performed\":false}' > \"\$report\"; exit 0"; run; expect 'a string count is refused' 1 "non-negative integers"
kit "exit 3"; run; expect 'any other exit status is treated as no check performed' 2 "not 0, 1 or 2"
kit "exit 127"; run; expect 'a kit that cannot start (127) is no check performed' 2
# a stale report from an earlier run must not satisfy this run
mkdir -p "$work/out"; report 5 5 0 > "$work/out/report.json"; kit "exit 0"; run; expect 'a stale report left on disk is deleted before the run: exit 0 without a new report fails' 1 "no report"
# kit missing / not executable / bad arguments
rm -rf "$work/kit"; run; expect 'no kit/run at the pin' 2 "missing or not executable"
mkdir -p "$work/kit/kit"; printf '#!/usr/bin/env bash\nexit 0\n' > "$work/kit/kit/run"; run; expect 'kit/run not executable' 2 "not executable"
kit "exit 0"; OUT=$(bash "$V" "$work/kit" 'Regression;rm' rust "$work/repo" "$work/out/r.json" 2>&1); RC=$?; expect 'a category with shell metacharacters is refused' 2 "not a standards category id"
OUT=$(bash "$V" "$work/kit" regression rust "$work/nope" "$work/out/r.json" 2>&1); RC=$?; expect 'a missing root is refused' 2 "does not exist"
OUT=$(bash "$V" a b 2>&1); RC=$?; expect 'usage error' 2 "usage"
# the fake kit receives the documented argument vector
kit "printf '%s|%s|%s|%s' \"\$1\" \"\$2\" \"\$4\" \"\$6\" > '$work/argv'; printf '%s' '$(report 1 1 0)' > \"\$report\"; exit 0"; run
[[ $(cat "$work/argv") == "regression|--lang|--root|--report" ]] && ok 'the kit is invoked as: kit/run <category> --lang <l> --root <d> --report <p>' || no "argument vector wrong: $(cat "$work/argv" 2>/dev/null)"
echo "proven-kit-run: $pass passed, $bad failed"
[[ $bad == 0 ]]
