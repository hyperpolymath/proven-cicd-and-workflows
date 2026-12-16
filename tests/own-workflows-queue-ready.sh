#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# Every workflow of this repository that runs on pull_request (or pull_request_target) must also run FOR REAL on a
# merge-queue commit: carry `merge_group: types: [checks_requested]` and contain nothing that would skip, mis-range or
# mis-key a queue run (GitHub ignores `paths:` on merge_group, leaves github.head_ref/base_ref/pull_request.* empty, and a
# job skipped by an `if:` reports as passing). Or it sits on KNOWN_GAPS below with a reason; the list can only shrink
# (a listed workflow that is clean fails the test until it is removed). Workflows that never run on a pull request
# (push, schedule, workflow_dispatch, workflow_call only) are out of scope and listed as such.
# `paths:` on the pull_request trigger is allowed here: it only decides whether the PR run starts, and merge_group ignores it
# (the queue always runs the workflow in full). A PR-only value is allowed when it has a safe fallback
# (`github.event.pull_request.head.sha || github.sha`, `...number || github.run_id`).
# Mutant controls prove the checker can fail. Needs mikefarah yq v4 and jq.
set -uo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
pass=0; bad=0
ok() { pass=$((pass + 1)); echo "ok   $*"; }
no() { bad=$((bad + 1)); echo "FAIL $*"; }
command -v yq > /dev/null && command -v jq > /dev/null || { echo "own-workflows-queue-ready: yq and jq are required"; exit 2; }
yq --version 2>&1 | grep -q mikefarah || { echo "own-workflows-queue-ready: mikefarah yq v4 is required"; exit 2; }

# workflows whose merge_group is added elsewhere and may or may not be on this base yet: not asserted either way
ALREADY_ELSEWHERE="ci-gate-caller.yml main-estate-audit.yml proven-lock-gate.yml secret-scanner-legacy.yml secret-scanner-self-test.yml secret-scanner.yml"
# KNOWN_GAPS: "<workflow>: <reason>" -- none today
KNOWN_GAPS=()

problems() {
  jq -r '
    def trig: (.on // .["true"] // {});
    def safe: gsub("github\\.event\\.pull_request\\.head\\.sha *\\|\\| *github\\.sha"; "github.sha") | gsub("github\\.event\\.pull_request\\.number *\\|\\| *github\\.run_id"; "github.run_id");
    ( (if (trig | has("merge_group") | not) then "no merge_group trigger" else empty end),
      (if (trig | has("merge_group")) and ((trig.merge_group // null) != null) and ((trig.merge_group.types // null) != ["checks_requested"])
         then "merge_group types are not [checks_requested]" else empty end),
      ((.jobs // {}) | to_entries[] | .key as $j | ([.value.if?] + [.value.steps[]?.if?]) | .[] | select(. != null) | tostring
         | select(test("pull_request|head_ref|base_ref|event\\.number")) | "job \($j): an if: keyed on the pull request would skip on merge_group: \(.)"),
      (del(.jobs[]?."runs-on") | [.. | strings | safe | select(test("github\\.event\\.pull_request\\.(base|head)\\.(sha|ref)|github\\.base_ref|github\\.head_ref|pull_request\\.number|github\\.event\\.number"))]
         | .[] | "a PR-only value with no fallback (empty on merge_group): \(.[0:90])"),
      ([.concurrency?, (.jobs[]?.concurrency?)] | map(select(. != null)) | .[] | (if type == "string" then . else (.group // "") end)
         | safe | select((test("github\\.ref|github\\.sha|merge_group\\.head_sha|github\\.run_id|github\\.workflow") | not) or test("head_ref|pull_request\\.number|event\\.number"))
         | "concurrency group is not keyed on the ref/sha/run, or is keyed on the PR: \(.)")
    )' "$1"
}
runs_on_pr() { jq -e '(.on // .["true"] // {}) | (has("pull_request") or has("pull_request_target"))' "$1" > /dev/null; }

in_list() { local x=$1; shift; for i in "$@"; do [[ $i == "$x" ]] && return 0; done; return 1; }
gap_names=(); for g in "${KNOWN_GAPS[@]:-}"; do [[ -n $g ]] && gap_names+=("${g%%:*}"); done

n_added=0; oos=()
for f in "$root"/.github/workflows/*.yml; do
  n=$(basename "$f"); j="$work/$n.json"; yq -o=json '.' "$f" > "$j" 2> /dev/null || { no "$n: does not parse"; continue; }
  if ! runs_on_pr "$j"; then oos+=("$n"); continue; fi
  if in_list "$n" $ALREADY_ELSEWHERE; then ok "$n: already handled outside this change (not asserted here)"; continue; fi
  p=$(problems "$j")
  if in_list "$n" ${gap_names[@]+"${gap_names[@]}"}; then
    [[ -n $p ]] && ok "$n: known gap, still open" || no "$n: listed as a known gap but is queue-ready: remove it from KNOWN_GAPS"
  else
    [[ -z $p ]] && { ok "$n: runs on pull_request and carries a clean merge_group"; n_added=$((n_added + 1)); } || no "$n: $(tr '\n' ';' <<<"$p")"
  fi
done
(( n_added >= 8 )) && ok "at least the eight self-tests/canaries of this change are asserted ($n_added)" || no "only $n_added workflows asserted"
echo "     out of scope (never run on a pull request): ${oos[*]}"

# --- mutant controls: the checker must fail on each hazard
mut() { # <name> <expression applied to a known-good workflow> <expected substring>
  jq "$2" "$work/codeql.yml.json" > "$work/m.json"; got=$(problems "$work/m.json")
  grep -q "$3" <<<"$got" && ok "mutant caught: $1" || no "mutant NOT caught: $1 (got: ${got:-nothing})"
}
mut "merge_group trigger removed"  'del(.on.merge_group)' "no merge_group"
mut "wrong merge_group types"      '.on.merge_group = {types: ["destroyed"]}' "types are not"
mut "job if: keyed on the PR"      '.jobs.analyze.if = "github.event.pull_request.number > 0"' "would skip on merge_group"
mut "PR base sha, no fallback"     '.jobs.analyze.steps += [{run: "echo ${{ github.event.pull_request.base.sha }}"}]' "PR-only value"
mut "concurrency keyed on the PR"  '.concurrency.group = "x-${{ github.event.pull_request.number }}"' "concurrency group"
mut "concurrency keyed on nothing" '.concurrency.group = "fixed"' "concurrency group"
jq '.jobs.analyze.steps += [{run: "echo ${{ github.event.pull_request.head.sha || github.sha }}"}]' "$work/codeql.yml.json" > "$work/m.json"
[[ -z $(problems "$work/m.json") ]] && ok "control: head.sha with a github.sha fallback is allowed" || no "the safe fallback form was flagged"

echo "own-workflows-queue-ready: $pass passed, $bad failed"
(( bad == 0 ))
