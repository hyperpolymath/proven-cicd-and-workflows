#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# Fixture corpus for registry-judge, run on the consumers' build: the shipped C
# compiled with gcc. Each case changes one thing in a set that passes, and
# names the line that must explain the block.
#
# With idris2 present it first requires the shipped C to be byte-identical to
# the RefC output of src/ at HEAD. `--require-idris` makes a missing compiler
# exit 2 instead of leaving that part out; CI uses it.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT

if command -v idris2 >/dev/null 2>&1; then
  mkdir "$tmp/gen"
  git archive HEAD src registry-judge.ipkg | tar -x -C "$tmp/gen"
  (cd "$tmp/gen" && idris2 --codegen refc --build registry-judge.ipkg) >"$tmp/gen.log" 2>&1 ||
    { cat "$tmp/gen.log" >&2; echo "FAIL: the RefC generation did not complete" >&2; exit 1; }
  if ! cmp -s "$tmp/gen/build/exec/registry-judge.c" dist/registry-judge/registry-judge.c; then
    echo "FAIL: dist/registry-judge/registry-judge.c is not the RefC output of src/ at HEAD" >&2
    echo "      regenerate: idris2 --codegen refc --build registry-judge.ipkg, then copy" >&2
    echo "      build/exec/registry-judge.c to dist/registry-judge/" >&2
    exit 1
  fi
  echo "ok: the shipped C is byte-identical to the RefC output of src/ at HEAD"
elif [[ ${1:-} == --require-idris ]]; then
  echo "registry-judge: idris2 missing; NOT RUN" >&2; exit 2
else
  echo "note: idris2 missing; the shipped C was not compared with its source"
fi

rc=0; bash scripts/build-registry-judge.sh "$tmp/judge" || rc=$?
[[ $rc == 0 ]] || { echo "registry-judge: the shipped C was not built (exit $rc)" >&2; exit "$rc"; }

sha=0123456789abcdef0123456789abcdef01234567 other=ffffffffffffffffffffffffffffffffffffffff
printf '# declared checks\nfmt\nsupply-chain\n\nruntime-smoke\n' > "$tmp/registry"
job() { jq -cn --arg r "$1" --arg i "$2" --arg c "$3" --arg v "$4" '{result:$r,outputs:{items:$i,control:$c,revision:$v}}'; }
good=$(job success 7 red "$sha")
jq -cn --argjson g "$good" '{fmt:$g,"supply-chain":$g,"runtime-smoke":$g}' > "$tmp/good.json"

: > "$tmp/passed"
# check NAME WANT_EXIT WANT_TEXT [REGISTRY] [SUBJECT]   (needs JSON on stdin)
check() {
  local name=$1 want=$2 text=$3 reg=${4:-$tmp/registry} subject=${5:-$sha} got=0 out
  cat > "$tmp/needs.json"
  out=$(timeout 20 "$tmp/judge" "$reg" "$tmp/needs.json" "$subject") || got=$?
  if [[ $got != "$want" ]] || ! grep -Fq -- "$text" <<<"$out"; then
    printf 'FAIL: %s: exit %s (want %s), output:\n%s\n' "$name" "$got" "$want" "$out" >&2; exit 1
  fi
  echo "ok: $name" | tee -a "$tmp/passed"
}
edit() { jq -c "$@" "$tmp/good.json"; }

check "all three count" 0 "PASSED: 3 of 3" < "$tmp/good.json"
edit '.fmt.result="skipped"|.fmt.outputs={}'   | check "a job switched off" 1 "BLOCK fmt: the job was skipped"
edit '.fmt.result="skipped"'                   | check "skipped, with outputs that claim success" 1 "BLOCK fmt: the job was skipped"
edit '.fmt.result="cancelled"'                 | check "cancelled" 1 "BLOCK fmt: the job was cancelled"
edit '.fmt.result="failure"'                   | check "failed" 1 "BLOCK fmt: the job failed"
edit 'del(.fmt)'                               | check "a job dropped from needs" 1 "BLOCK fmt: no result"
edit '.fmt.outputs={}'                         | check "green, no receipt" 1 "BLOCK fmt: the job succeeded but reported no items"
edit '.fmt.outputs.items="0"'                  | check "green over zero items" 1 "BLOCK fmt: the job succeeded but reported no items"
edit '.fmt.outputs.items="-7"'                 | check "a negative count is no count" 1 "BLOCK fmt: the job succeeded but reported no items"
edit '.fmt.outputs.items="7 files"'            | check "a count with words is no count" 1 "BLOCK fmt: the job succeeded but reported no items"
edit '.fmt.outputs.control="green"'            | check "planted fault not caught" 1 "BLOCK fmt: its planted fault passed"
edit 'del(.fmt.outputs.control)'               | check "no planted fault" 1 "BLOCK fmt: no planted fault"
edit '.fmt.outputs.control="RED"'              | check "an unknown control word earns nothing" 1 "BLOCK fmt: no planted fault"
edit --arg o "$other" '.fmt.outputs.revision=$o' | check "another commit" 1 "BLOCK fmt: its result is for another commit"
edit 'del(.fmt.outputs.revision)'              | check "commit not stated" 1 "BLOCK fmt: it did not say which commit"
printf 'fmt\nsupply-chain\n' > "$tmp/short"
check "a line lost from the registry" 1 "BLOCK runtime-smoke: reported but not declared" "$tmp/short" < "$tmp/good.json"

echo '{}'                                      | check "no jobs at all" 1 "BLOCKED: 0 of 3"
edit '.fmt.result="neutral"'                   | check "an unknown result word" 2 "UNKNOWN"
edit '.fmt="success"'                          | check "not a job record" 2 "UNKNOWN"
echo '[]'                                      | check "not a needs context" 2 "UNKNOWN"
head -c 40 "$tmp/good.json"                    | check "truncated JSON" 2 "UNKNOWN"
printf '{"fmt":%s,"fmt":%s}' "$good" "$good"   | check "a job listed twice" 2 "UNKNOWN"
: > "$tmp/empty"; check "an empty registry" 2 "UNKNOWN" "$tmp/empty" < "$tmp/good.json"
printf 'fmt\nfmt\n' > "$tmp/twice"; check "a name declared twice" 2 "UNKNOWN" "$tmp/twice" < "$tmp/good.json"
check "a missing registry" 2 "UNKNOWN" "$tmp/nowhere" < "$tmp/good.json"
check "a short commit id" 2 "UNKNOWN" "$tmp/registry" 0123456 < "$tmp/good.json"
# Counted from a file: most checks run in a pipeline, where a variable is lost.
ran=$(wc -l < "$tmp/passed") declared=$(grep -cE '(^|[|;] *)check "' "$0")
[[ $ran == "$declared" ]] || { echo "FAIL: $ran of $declared cases ran" >&2; exit 1; }
echo "registry-judge: $ran of $declared cases passed"
