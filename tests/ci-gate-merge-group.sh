#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# Exercise the shipped input guard and dispatch block, including queue refusals.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
yq -r '.jobs.gate.steps[0].run' "$root/.github/workflows/ci-gate.yml" > "$work/guard.sh"
yq -r '.jobs.gate.steps[] | select(.id == "publish") | .run' "$root/.github/workflows/ci-gate.yml" > "$work/publish.sh"
yq -r '.jobs.gate.steps[] | select(.name == "Publish a failure status when no verdict could be produced") | .run' "$root/.github/workflows/ci-gate.yml" > "$work/failure.sh"
export HEAD_SHA=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa EVENT_SHA=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
export QUEUE_ACTION=checks_requested EVENT_NAME=merge_group QUEUE_HEAD_REF=refs/heads/gh-readonly-queue/main/pr-19-deadbeef
export QUEUE_BASE_REF=refs/heads/main DEFAULT_BRANCH=main REPO=example/repo CONTEXT='CI / gate'
export TIMEOUT_MINUTES=180 WAIT_MINUTES=1 POLL_SECONDS=20 QUIET_SECONDS=0
pass=0
allows() { env "$@" bash "$work/guard.sh" > "$work/out" 2>&1 || { cat "$work/out"; exit 1; }; pass=$((pass+1)); }
refuses() { if env "$@" bash "$work/guard.sh" > "$work/out" 2>&1; then echo "accepted invalid queue identity: $*"; exit 1; fi; pass=$((pass+1)); }
allows
allows EVENT_NAME=pull_request
allows EVENT_NAME=workflow_run
allows EVENT_NAME=workflow_dispatch
refuses EVENT_NAME=push
refuses QUEUE_ACTION=destroyed
refuses HEAD_SHA=bad
refuses EVENT_SHA=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
refuses QUEUE_HEAD_REF=refs/heads/main
refuses QUEUE_BASE_REF=refs/heads/develop
refuses DEFAULT_BRANCH=
refuses WAIT_MINUTES=51
mkdir -p "$work/suite/scripts"
printf '#!/bin/bash\nprintf 1\n' > "$work/suite/scripts/ci-gate-handoff.sh"
cat > "$work/suite/scripts/ci-gate-publish.sh" <<'PUBLISH'
[[ $HEAD_SHA == aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa && $WAIT_SECONDS == 60 && $HANDOFF == 0 ]] || exit 1
printf 'queue publisher reached\n'
PUBLISH
printf '#!/bin/bash\nexit 99\n' > "$work/suite/scripts/ci-gate-sweep.sh"
export suite="$work/suite" RUNNER_TEMP="$work" CALLER_REF=example/repo/.github/workflows/ci-gate.yml@refs/heads/main
bash "$work/publish.sh" > "$work/published"
grep -qx 'queue publisher reached' "$work/published"
export CI_GATE_STATUS_LIB="$work/api.sh" QUEUE_STATUS_WRITES="$work/writes"
printf 'post_status() { printf "%%s\\n" "$*" >> "$QUEUE_STATUS_WRITES"; }\n' > "$CI_GATE_STATUS_LIB"
bash "$work/failure.sh"
grep -q '^failure ' "$QUEUE_STATUS_WRITES"
rm "$QUEUE_STATUS_WRITES"
env EVENT_SHA=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb bash "$work/failure.sh"
env QUEUE_BASE_REF=refs/heads/develop bash "$work/failure.sh"
env QUEUE_ACTION=destroyed bash "$work/failure.sh"
test ! -e "$QUEUE_STATUS_WRITES"
yq -e '(.on.merge_group.types | length) == 1 and .on.merge_group.types[0] == "checks_requested"' "$root/templates/ci-gate-caller.yml" >/dev/null
# --- the suite's own caller must carry the same triggers as its template, and its jobs must RUN on a queue commit ---
self="$root/.github/workflows/ci-gate-caller.yml"; tpl="$root/templates/ci-gate-caller.yml"
check() { pass=$((pass+1)); }
fail() { echo "FAIL: $*"; exit 1; }
# on: keys equal the template's. The one documented difference is the workflow_run `workflows` list: the template
# listens to every workflow ("**"), the suite's caller only to the workflows its profile requires (docs/CI-GATE.adoc,
# "Fewer events"; tests/ci-gate.sh pins that list to the profile).
on_same() { # <template> <self> -> 0 when equal apart from workflow_run.workflows
  local t s
  t=$(yq -o=json '.' "$1" | jq -cS '(.on // .["true"]) | del(.workflow_run.workflows)') || return 2
  s=$(yq -o=json '.' "$2" | jq -cS '(.on // .["true"]) | del(.workflow_run.workflows)') || return 2
  [[ -n $t && "$t" == "$s" ]]
}
on_same "$tpl" "$self" || fail "the suite's caller triggers differ from the template's (apart from the workflow_run list): template $(yq -o=json '.' "$tpl" | jq -cS '.on|del(.workflow_run.workflows)') self $(yq -o=json '.' "$self" | jq -cS '.on|del(.workflow_run.workflows)')"; check
yq -e '(.on.merge_group.types | length) == 1 and .on.merge_group.types[0] == "checks_requested"' "$self" > /dev/null || fail "the suite's caller does not run on merge_group checks_requested"; check
[[ "$(yq -o=json '.' "$tpl" | jq -c '.jobs["gate-pr"].if')" == "$(yq -o=json '.' "$self" | jq -c '.jobs["gate-pr"].if')" ]] || fail "gate-pr if: differs from the template's"; check
[[ "$(yq -o=json '.' "$tpl" | jq -c '.jobs.gate.if')" == "$(yq -o=json '.' "$self" | jq -c '.jobs.gate.if')" ]] || fail "gate if: differs from the template's"; check
# negative controls: the comparison fails loudly on the drift this guards against
yq -o=json '.' "$self" | jq 'del(.on.merge_group)' > "$work/self-nomg.json"
yq -P '.' "$work/self-nomg.json" > "$work/self-nomg.yml"
if on_same "$tpl" "$work/self-nomg.yml"; then fail "control: a self-caller without merge_group was accepted"; fi; check
yq -o=json '.' "$self" | jq '.on.merge_group.types = ["checks_requested","destroyed"]' | yq -P '.' - > "$work/self-types.yml"
if on_same "$tpl" "$work/self-types.yml"; then fail "control: a self-caller with other merge_group types was accepted"; fi; check
yq -o=json '.' "$self" | jq '.on.pull_request_target = {}' | yq -P '.' - > "$work/self-extra.yml"
if on_same "$tpl" "$work/self-extra.yml"; then fail "control: a self-caller with an extra trigger was accepted"; fi; check

# Evaluate the callers' `if:` expressions for a given event, with jq (a skipped required job reports as passing, so
# "the queue job runs the gate" is checked by evaluation, not by reading). Supports exactly what these expressions use:
# github.<path> (event_name, ref, repository, event.*), 'strings', numbers, == != >, && || ( ), format('refs/heads/{0}', x).
ifx() { # <expression> <github-context-json> -> true|false
  local e=$1 prog
  prog=$(printf '%s' "$e" | sed -E "s/format\('refs\/heads\/\{0\}', ([^)]*)\)/(\"refs\/heads\/\" + \1)/g; s/'/\"/g; s/&&/ and /g; s/\|\|/ or /g; s/github\.event_name/\$g.event_name/g; s/github\.event\./\$g.event./g; s/github\.ref/\$g.ref/g; s/github\.repository/\$g.repository/g")
  jq -n -r --argjson g "$2" "($prog) // false | tostring"
}
qjson='{"repository":"o/r","event_name":"merge_group","ref":"refs/heads/gh-readonly-queue/main/pr-19-deadbeef","event":{"action":"checks_requested","repository":{"default_branch":"main"}}}'
prjson='{"repository":"o/r","event_name":"pull_request","ref":"refs/pull/3/merge","event":{"repository":{"default_branch":"main"},"pull_request":{"user":{"login":"dev"},"head":{"repo":{"full_name":"o/r"}}}}}'
wrjson='{"repository":"o/r","event_name":"workflow_run","ref":"refs/heads/main","event":{"action":"completed","repository":{"default_branch":"main"},"workflow_run":{"name":"Proven lock gate","run_attempt":1}}}'
ownjson='{"repository":"o/r","event_name":"workflow_run","ref":"refs/heads/main","event":{"action":"completed","repository":{"default_branch":"main"},"workflow_run":{"name":"CI gate","run_attempt":1}}}'
schedjson='{"repository":"o/r","event_name":"schedule","ref":"refs/heads/main","event":{"repository":{"default_branch":"main"}}}'
dispjson='{"repository":"o/r","event_name":"workflow_dispatch","ref":"refs/heads/main","event":{"repository":{"default_branch":"main"}}}'
dispbad='{"repository":"o/r","event_name":"workflow_dispatch","ref":"refs/heads/feature","event":{"repository":{"default_branch":"main"}}}'
for f in "$self" "$tpl"; do
  gate_if=$(yq -r '.jobs.gate.if' "$f"); pr_if=$(yq -r '.jobs["gate-pr"].if' "$f"); n=$(basename "$(dirname "$(dirname "$f")")")/$(basename "$f")
  [[ $(ifx "$gate_if" "$qjson") == true ]] || fail "$n: the gate job would be SKIPPED on a merge_group event (a skipped required job reads as passing)"; check
  [[ $(ifx "$pr_if" "$qjson") == false ]] || fail "$n: gate-pr would run on a merge_group event"; check
  [[ $(ifx "$gate_if" "$prjson") == false && $(ifx "$pr_if" "$prjson") == true ]] || fail "$n: pull_request is not routed to gate-pr only"; check
  [[ $(ifx "$gate_if" "$wrjson") == true && $(ifx "$gate_if" "$ownjson") == false ]] || fail "$n: workflow_run routing changed (other workflows run the gate, its own do not)"; check
  [[ $(ifx "$gate_if" "$schedjson") == true && $(ifx "$gate_if" "$dispjson") == true && $(ifx "$gate_if" "$dispbad") == false ]] || fail "$n: schedule/dispatch routing changed"; check
done
# negative control for the evaluator itself: an `if:` that excludes merge_group is seen as skipping the queue job
mut="$(yq -r '.jobs.gate.if' "$self") && github.event_name != 'merge_group'"
[[ $(ifx "$mut" "$qjson") == false ]] || fail "control: the evaluator did not see an if: that excludes merge_group"; check
[[ $(ifx "github.event_name == 'merge_group'" "$qjson") == true && $(ifx "github.event_name == 'merge_group'" "$prjson") == false ]] || fail "control: the evaluator is not evaluating"; check
printf '%s identity controls plus queue dispatch, failure binding, caller trigger parity with the template, and merge_group routing of the callers passed\n' "$pass"
