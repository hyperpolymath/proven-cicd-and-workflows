#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# Controls for scripts/pr-producers.sh (S1b): directory mode over synthetic workflows, API mode through a
# fake gh. Example-based regression controls, not formally proven tests.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
pass=0
ok() { pass=$((pass + 1)); echo "ok: $*"; }
fail() { echo "FAIL: $*" >&2; exit 1; }
wf=$work/wf; mkdir -p "$wf"
cat > "$wf/plain.yml" <<'Y'
name: Plain
on: [pull_request, push]
jobs:
  build:
    runs-on: ubuntu-latest
    steps: [{run: "true"}]
  Lint check:
    name: lint (fast)
    runs-on: ubuntu-latest
    steps: [{run: "true"}]
Y
cat > "$wf/filtered.yml" <<'Y'
name: Filtered
on:
  pull_request:
    paths: ["src/**"]
jobs:
  only-src:
    runs-on: ubuntu-latest
    steps: [{run: "true"}]
Y
cat > "$wf/pushonly.yml" <<'Y'
name: Push only
on:
  push:
    branches: [main]
jobs:
  deploy-check:
    runs-on: ubuntu-latest
    steps: [{run: "true"}]
Y
cat > "$wf/conditional.yml" <<'Y'
name: Conditional job
on: pull_request
jobs:
  maybe:
    if: github.actor != 'dependabot[bot]'
    runs-on: ubuntu-latest
    steps: [{run: "true"}]
Y
cat > "$wf/matrix.yml" <<'Y'
name: Matrix
on: pull_request
jobs:
  bench:
    name: bench-${{ matrix.name }}
    strategy: {matrix: {name: [a, b]}}
    runs-on: ubuntu-latest
    steps: [{run: "true"}]
Y
cat > "$wf/callee.yml" <<'Y'
name: Callee
on:
  workflow_call:
jobs:
  inner-one:
    runs-on: ubuntu-latest
    steps: [{run: "true"}]
Y
cat > "$wf/caller.yml" <<'Y'
name: Caller
on: pull_request
jobs:
  scan:
    uses: ./.github/workflows/callee.yml
  remote:
    uses: other/repo/.github/workflows/thing.yml@0123456789012345678901234567890123456789
Y
cat > "$wf/gate.yml" <<'Y'
name: Gate caller
on: pull_request
jobs:
  gate-pr:
    name: gate-pr
    runs-on: ubuntu-latest
    env:
      CONTEXT: "CI/gate"
    steps: [{run: "true"}]
Y
ctxs=(--context build --context 'lint (fast)' --context only-src --context deploy-check --context maybe --context bench-b \
      --context 'scan / inner-one' --context 'remote / anything-below' --context 'inner-one' --context 'CI/gate' --context 'ghost')
bash "$root/scripts/pr-producers.sh" --dir "$wf" "${ctxs[@]}" > "$work/out.json"
g() { jq -e "$1" "$work/out.json" > /dev/null || { jq . "$work/out.json"; fail "$1"; }; }
g '.build == {exists:true,conditional:false,workflow:".github/workflows/plain.yml",on_pull_request:true,via:"job"}' && ok 'plain job on pull_request: produced, unconditional'
g '.["lint (fast)"].workflow == ".github/workflows/plain.yml" and .["lint (fast)"].via == "job"' && ok 'display name (name:) wins over the job key'
g '.["only-src"].conditional == true and .["only-src"].on_pull_request == true' && ok 'pull_request paths filter => conditional (TriggerGap material)'
g '.["deploy-check"].conditional == true and .["deploy-check"].on_pull_request == false' && ok 'push-only workflow => produced but not on pull requests, conditional'
g '.maybe.conditional == true' && ok 'job-level if: => conditional'
g '.["bench-b"].exists == true and .["bench-b"].via == "job"' && ok 'matrix expression in the name is a wildcard'
g '.["scan / inner-one"].exists == true and .["scan / inner-one"].workflow == ".github/workflows/caller.yml" and .["scan / inner-one"].via == "reusable"' && ok 'local reusable callee: "<caller job> / <callee job>"'
g '.["remote / anything-below"].exists == true and .["remote / anything-below"].via == "reusable"' && ok 'remote reusable callee: prefix match, never called a phantom for want of reading it'
g '.["inner-one"].exists == false' && ok 'a job of a workflow_call-only file never produces a bare name (its checks always carry the caller prefix)'
g '.["CI/gate"].exists == true and .["CI/gate"].via == "text" and .["CI/gate"].workflow == ".github/workflows/gate.yml"' && ok 'a context posted by a script is found by its literal text (weaker evidence, said so)'
g '.ghost == {exists:false,conditional:false,workflow:null,on_pull_request:false,via:"none"}' && ok 'no producer anywhere => exists:false (the Phantom evidence)'
# schema compatibility: the producer entry validates inside an evidence record
jq -n --slurpfile o "$work/out.json" '$o[0].build' > "$work/p.json"
jq -e 'keys == ["conditional","exists","on_pull_request","via","workflow"]' "$work/p.json" > /dev/null || fail 'producer entry members'
ok 'producer entry has exactly the documented members'

# --- review findings (CodeRabbit, #198): callee if, chained callee, text evidence selection, odd file names ---
cat > "$wf/callee-if.yml" <<'Y'
name: Callee with if
on:
  workflow_call:
jobs:
  skipped-inner:
    if: false
    runs-on: ubuntu-latest
    steps: [{run: "true"}]
Y
cat > "$wf/caller-if.yml" <<'Y'
name: Caller of a callee with if
on: pull_request
jobs:
  wrap:
    uses: ./.github/workflows/callee-if.yml
  outer:
    uses: ./.github/workflows/chain.yml
Y
cat > "$wf/chain.yml" <<'Y'
name: Chain
on:
  workflow_call:
jobs:
  mid:
    uses: other/repo/.github/workflows/deep.yml@0123456789012345678901234567890123456789
Y
cat > "$wf/post a.yml" <<'Y'
name: Posts on push only
on:
  push:
    branches: [main]
jobs:
  p:
    runs-on: ubuntu-latest
    env: {C: "posted/status"}
    steps: [{run: "true"}]
Y
cat > "$wf/post b.yml" <<'Y'
name: Posts on pull requests
on: pull_request
jobs:
  p:
    runs-on: ubuntu-latest
    env: {C: "posted/status"}
    steps: [{run: "true"}]
Y
cat > "$wf/post c.yml" <<'Y'
name: Posts but path filtered
on:
  pull_request:
    paths: ["x/**"]
jobs:
  p:
    runs-on: ubuntu-latest
    env: {C: "filtered/status"}
    steps: [{run: "true"}]
Y
bash "$root/scripts/pr-producers.sh" --dir "$wf" --context 'wrap / skipped-inner' --context 'outer / mid / anything' --context 'posted/status' --context 'filtered/status' > "$work/out2.json"
g2() { jq -e "$1" "$work/out2.json" > /dev/null || { jq . "$work/out2.json"; fail "$1"; }; }
g2 '.["wrap / skipped-inner"].exists == true and .["wrap / skipped-inner"].conditional == true'; ok "a callee job's own if: makes the reusable producer conditional"
g2 '.["outer / mid / anything"].exists == true and .["outer / mid / anything"].via == "reusable"'; ok 'a callee job that itself calls a reusable workflow matches as a prefix (chained check names)'
g2 '.["posted/status"].via == "text" and .["posted/status"].workflow == ".github/workflows/post b.yml" and .["posted/status"].conditional == false'; ok 'text evidence compares every file: the unconditional pull_request poster beats the push-only one'
g2 '.["filtered/status"].via == "text" and .["filtered/status"].conditional == true'; ok 'text evidence keeps path-filter conditionality'
rm -f "$wf"/callee-if.yml "$wf"/caller-if.yml "$wf"/chain.yml "$wf"/post\ *.yml

# fail closed: unparsable workflow and bad usage
printf 'a: [unclosed\n' > "$wf/broken.yml"
rc=0; bash "$root/scripts/pr-producers.sh" --dir "$wf" --context build > /dev/null 2>&1 || rc=$?
[[ $rc == 3 ]] || fail 'malformed workflow did not exit 3'
ok 'an unparsable workflow file fails closed (exit 3), not "no producer"'
rm "$wf/broken.yml"
rc=0; bash "$root/scripts/pr-producers.sh" --dir "$wf" > /dev/null 2>&1 || rc=$?; [[ $rc == 2 ]] || fail 'missing --context did not exit 2'
ok 'no --context is a usage error (exit 2)'
rc=0; bash "$root/scripts/pr-producers.sh" --dir "$wf" --repo a/b --ref "$(printf 'a%.0s' {1..40})" --context x > /dev/null 2>&1 || rc=$?; [[ $rc == 2 ]] || fail '--dir with --repo did not exit 2'
ok '--dir with --repo is a usage error'

# API mode through a fake gh: contents listing, base64 bodies, GET only; a missing directory is an answer
sha=$(printf 'a%.0s' {1..40})
mkdir -p "$work/bin" "$work/fx"
cat > "$work/bin/gh" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "$CALLS"
shift; path=''
while (($#)); do case $1 in -i) shift ;; -X) [[ $2 == GET ]] || { echo WRITE >> "$CALLS"; exit 1; }; shift 2 ;; -H) shift 2 ;; -*) shift ;; *) path=$1; shift ;; esac; done
k=$(sed -E 's#[/?&=]#_#g' <<< "$path"); f=$FX/$k.json
if [[ ! -f $f ]]; then printf 'HTTP/2.0 404 Not Found\r\n\r\n{}\n'; echo 'gh: Not Found (HTTP 404)' >&2; exit 1; fi
printf 'HTTP/2.0 200 OK\r\n\r\n'; cat "$f"
MOCK
chmod +x "$work/bin/gh"
export PATH="$work/bin:$PATH" FX="$work/fx" CALLS="$work/calls"; : > "$CALLS"
k() { sed -E 's#[/?&=]#_#g' <<< "$1"; }
echo '[{"type":"file","path":".github/workflows/plain.yml"},{"type":"file","path":".github/workflows/notes.txt"},{"type":"dir","path":".github/workflows/sub"}]' > "$FX/$(k "repos/o/r/contents/.github/workflows?ref=$sha").json"
jq -n --arg c "$(base64 -w0 "$wf/plain.yml")" '{content: $c}' > "$FX/$(k "repos/o/r/contents/.github/workflows/plain.yml?ref=$sha").json"
echo '{"sha":"'"$sha"'"}' > "$FX/$(k "repos/o/r/commits/$sha").json"
echo '{"sha":"'"$sha"'"}' > "$FX/$(k "repos/o/missing/commits/$sha").json"
# a workflow whose file name has a space, listed with the others
echo '[{"type":"file","path":".github/workflows/plain.yml"},{"type":"file","path":".github/workflows/build checks.yml"},{"type":"file","path":".github/workflows/notes.txt"},{"type":"dir","path":".github/workflows/sub"}]' > "$FX/$(k "repos/o/r/contents/.github/workflows?ref=$sha").json"
jq -n --arg c "$(printf 'name: Spaced\non: pull_request\njobs:\n  spaced-job:\n    runs-on: ubuntu-latest\n    steps: [{run: "true"}]\n' | base64 -w0)" '{content: $c}' > "$FX/$(k "repos/o/r/contents/.github/workflows/build%20checks.yml?ref=$sha").json"
bash "$root/scripts/pr-producers.sh" --repo o/r --ref "$sha" --context build --context ghost --context spaced-job > "$work/api.json"
jq -e '.build.exists == true and .build.via == "job" and .ghost.exists == false and .["spaced-job"].exists == true' "$work/api.json" > /dev/null || fail 'API mode map wrong (a file name with a space must be read)'
ok 'API mode: listing, base64 file, producer found, ghost is a phantom'
! grep -q WRITE "$CALLS" || fail 'API mode wrote'
ok 'API mode is GET only'
rc=0; bash "$root/scripts/pr-producers.sh" --repo o/missing --ref "$sha" --context build > "$work/none.json" 2> /dev/null || rc=$?
[[ $rc == 0 ]] || fail 'missing workflows dir should be an answer'
jq -e '.build.exists == false' "$work/none.json" > /dev/null || fail 'missing dir map wrong'
ok 'API mode: no .github/workflows directory => every context has no producer (an answer, not an error)'
rc=0; bash "$root/scripts/pr-producers.sh" --repo o/private --ref "$sha" --context build > "$work/priv.json" 2> /dev/null || rc=$?
[[ $rc == 3 && ! -s $work/priv.json ]] || fail 'an unreadable repository must be exit 3 with no map'
ok 'API mode: an unreadable repository (404 on the revision) is exit 3, never an empty map'
echo "pr-producers: $pass groups ok"
