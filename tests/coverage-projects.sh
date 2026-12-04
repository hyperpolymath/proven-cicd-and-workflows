#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
set -euo pipefail
suite=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
cd "$tmp"
git init -q subject
cd subject
mkdir -p .proven opsm_ex services/{one,two} "$tmp/bin"
touch opsm_ex/mix.exs services/{one,two}/Cargo.toml services/{one,two}/lib.rs
plan=.proven/coverage-projects.json
cat > "$plan" <<'JSON'
[{"language":"elixir","root":"opsm_ex"},{"language":"rust","root":"services/one"},{"language":"rust","root":"services/two"}]
JSON
for dir in services/one services/two; do printf 'fn one() {}\nfn two() {}\n' > "$dir/lib.rs"; done
git add .
git -c user.name=Fixture -c user.email=test@example.invalid -c commit.gpgsign=false commit -qm fixture
export GITHUB_SHA GITHUB_RUN_ID=123 GITHUB_REPOSITORY=fixture/subject PROVEN_COV_PROJECTS_SHA256
GITHUB_SHA=$(git rev-parse HEAD)
pin() { PROVEN_COV_PROJECTS_SHA256=$(sha256sum < "$plan" | cut -d' ' -f1); }
reject() { if "$@" > "$tmp/rejection" 2>&1; then echo "unexpected pass: $*" >&2; exit 1; fi; }
detect() { bash "$suite/scripts/proven-coverage-collect.sh" detect "$PWD"; }
collect() { bash "$suite/scripts/proven-coverage-collect.sh" collect "$PWD" > "$tmp/summary"; }
pin
[[ $(detect) == $'rust=true\nelixir=true\njs=false' ]]
cp "$plan" "$tmp/original"
for invalid in '../escape' '/tmp/somewhere' 'services//one' 'services/alias'; do
  ln -snf one services/alias
  jq --arg p "$invalid" '.[1].root=$p' "$tmp/original" > "$plan"; pin; reject detect
done
for mutant in '.+[.[0]]' '.[0].language="java"' '.[0].language="rust"'; do
  jq "$mutant" "$tmp/original" > "$plan"; pin; reject detect
done
cp "$tmp/original" "$plan"; reject detect; pin
bash_path=$PATH
PATH=/usr/bin:/bin collect
jq -e '.workload_count == 3 and all(.languages[]; .status == "not_measured")' .proven-coverage/collect-report.json >/dev/null
jq '[.[] | select(.language=="rust")]' "$tmp/original" > "$plan"; pin
cat > "$tmp/bin/cargo" <<'STUB'
#!/usr/bin/env bash
if [[ $2 == --version ]]; then echo 'cargo-llvm-cov 0.9.3'; exit 0; fi
cat >/dev/null  # A test process may read stdin; it cannot consume the worklist.
while [[ $1 != --output-path ]]; do shift; done
jq -n --arg f "$PWD/lib.rs" --argjson last "${SAMPLE_LAST_LINE:-2}" '{type:"llvm.coverage.json.export",data:[{files:[{filename:$f,segments:[[1,1,1,true,true,false],[$last,1,0,true,true,false]],summary:{lines:{count:2,covered:1}}}]}]}' > "$2"
echo "test result: ok. ${SAMPLE_COUNT:-1} passed; 0 failed; 0 ignored"
exit "${SAMPLE_EXIT:-0}"
STUB
cat > "$tmp/bin/rustc" <<'STUB'
#!/bin/sh
test -f Cargo.toml || exit 1
printf 'rustc fixture-%s\n' "${PWD##*/}"
STUB
chmod +x "$tmp/bin/"*
export PATH="$tmp/bin:$bash_path"
policy="$tmp/policy.json"
jq 'map(. + {raw:50,proven:50,sources:[(.root+"/lib.rs")]})' "$plan" > "$policy"
summary=.proven-coverage/collect-report.json
admit() { digest=$(sha256sum < "$summary" | cut -d' ' -f1); }
judge() { node "$suite/scripts/coverage-judge.mjs" "$PWD" "$policy" "$GITHUB_REPOSITORY" "$GITHUB_SHA" "$GITHUB_RUN_ID" "$digest"; }
collect; admit; judge > "$tmp/good"
jq -e '.workloads==2 and (.results|length)==4 and all(.results[]; .tests==1 and .lines==2)' "$tmp/good" >/dev/null
report=$(jq -r '.languages[0].raw' "$summary")
printf ' ' >> "$report"; reject judge
SAMPLE_LAST_LINE=5 collect; admit; reject judge
grep -q 'coverage extends beyond committed source' "$tmp/rejection"
collect; admit
jq -e '.toolchain == "rustc fixture-one"' "$report.meta.json" >/dev/null
jq '.[0].raw=51' "$policy" > "$tmp/stricter"; mv "$tmp/stricter" "$policy"; reject judge
jq '.[0].raw=50' "$policy" > "$tmp/restore"; mv "$tmp/restore" "$policy"
SAMPLE_COUNT=0 collect; admit; reject judge
SAMPLE_EXIT=101 collect; admit; reject judge
jq '.languages[0].status="collected"' "$summary" > "$tmp/false-green"; mv "$tmp/false-green" "$summary"; reject judge
admit; reject judge
echo '[]' > "$plan"; pin; collect; admit; reject judge
echo 'ok - nested denominator, malformed paths, missing tools, provenance, threshold, zero tests, failing process and false greens'
