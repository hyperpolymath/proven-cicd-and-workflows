#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# Every caller template that produces a pull-request check must also run on merge_group (a queue commit gets no
# pull_request event, so a required check from a template without it never reports and the queue waits and fails),
# with nothing in it that would skip, mis-range or mis-key a queue run (tests/lib/queue-problems.jq).
#
# KNOWN_GAPS is the explicit, justified list of templates that do NOT yet carry merge_group. It ratchets: a template
# on the list that gains the trigger must be removed from it (so the list can only shrink), and a template not on the
# list that lacks it fails. A new template without merge_group therefore fails loudly. Needs mikefarah yq v4 and jq.
set -uo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
pass=0 bad=0
ok() { pass=$((pass + 1)); echo "ok   $*"; }
no() { bad=$((bad + 1)); echo "FAIL $*"; }
command -v yq > /dev/null && command -v jq > /dev/null || { echo "queue-ready-templates: yq and jq are required"; exit 2; }
yq --version 2>&1 | grep -q mikefarah || { echo "queue-ready-templates: mikefarah yq v4 is required"; exit 2; }
# shellcheck source=lib/gh-if.sh
source "$root/tests/lib/gh-if.sh"

declare -A KNOWN_GAPS=(
  [proven-coverage-collect.yml]='stamped, non-blocking coverage collector; not a required check'
)

# check_dir <dir of templates> -> prints one problem per line; empty = every rule holds
check_dir() {
  local d=$1 f n j p
  for f in "$d"/*.yml; do
    n=${f##*/}
    j="$work/$n.json"; yq -o=json '.' "$f" > "$j" 2> /dev/null || { echo "$n: not readable YAML"; continue; }
    # only a template that triggers on pull_request produces a pull-request check
    jq -e '(.on // .["true"] // {}) | type == "object" and has("pull_request")' "$j" > /dev/null 2>&1 || continue
    p=$(jq -r -f "$root/tests/lib/queue-problems.jq" "$j")
    # job-level if: by evaluation for a merge_group event: at least one job must run, and an expression that cannot be
    # evaluated is a problem (fail closed: a skipped required job reads as passing)
    local runs=0 jobs=0 jn je r
    while IFS=$'\t' read -r jn je; do
      [[ -n $jn ]] || continue
      jobs=$((jobs + 1))
      if [[ -z $je ]]; then runs=$((runs + 1)); continue; fi
      r=$(gh_if_eval "$je" "$GH_QUEUE_CTX") || { p+=$'\n'"job $jn: its if: cannot be evaluated for a merge_group event: $je"; continue; }
      [[ $r == true ]] && runs=$((runs + 1))
    done < <(jq -r '(.jobs // {}) | to_entries[] | [.key, ((.value.if // "") | tostring)] | @tsv' "$j")
    ((jobs == 0 || runs > 0)) || p+=$'\n'"no job runs on a merge_group event (every job's if: is false): a skipped required job reads as passing"
    p=$(sed '/^$/d' <<<"$p")
    if [[ -n ${KNOWN_GAPS[$n]:-} ]]; then
      [[ -n $p ]] || echo "$n: carries merge_group and is clean but is still on the KNOWN_GAPS list: remove it from the list"
    else
      [[ -z $p ]] || while IFS= read -r line; do echo "$n: $line"; done <<<"$p"
    fi
  done
}

mkdir -p "$work/real" && cp "$root"/templates/*.yml "$work/real/"
out=$(check_dir "$work/real")
[[ -z $out ]] && ok "every PR-triggered caller template either carries a clean merge_group or is a justified known gap" || no "templates: $(tr '\n' ';' <<<"$out")"
for n in estate-audit-caller.yml secret-scanner-caller.yml scorecard-caller.yml proven-caller.yml ci-gate-caller.yml proven-lock-gate.yml; do
  jq -e '(.on // .["true"]) | has("merge_group")' <(yq -o=json '.' "$root/templates/$n") > /dev/null 2>&1 \
    && ok "$n carries merge_group" || no "$n does not carry merge_group"
done
for n in estate-audit-caller.yml secret-scanner-caller.yml scorecard-caller.yml; do
  [[ -z ${KNOWN_GAPS[$n]:-} ]] && ok "$n is not a known gap (it is queue-ready)" || no "$n is on the KNOWN_GAPS list"
done
# --- callees: the reusable workflows (and the scripts they run) behind the language/Rust gate callers must do their FULL check
# on a merge-queue commit. Nothing in them may select, range or key work by a pull-request value (empty on merge_group):
# no base/head ref or sha, no PR number, no `git diff` against a PR base, no PR-keyed if:/concurrency. The subject is checked
# out at the default ref (= the queue commit) and its units are detected from the whole tree.
CALLEE_GATES=(rust-ci agda-gate creusot-gate kanren-gate lean-axioms-gate rocq-gate spark-gate tla-gate)
callee_problems() { # <workflow as JSON> -> one problem per line
  jq -r '
    ( ((.jobs // {}) | to_entries[] | .key as $j | ([.value.if?] + [.value.steps[]?.if?]) | .[] | select(. != null) | tostring
        | select(test("pull_request|head_ref|base_ref|event\\.number|merge_group|event_name")) | "job \($j): an if: keyed on the event/pull request: \(.)"),
      (del(.jobs[]?."runs-on") | [.. | strings | select(test("github\\.event\\.pull_request|github\\.base_ref|github\\.head_ref|pull_request\\.number|github\\.event\\.number|github\\.event\\.before"))]
         | .[] | "a PR-derived value (empty on merge_group): \(.[0:90])"),
      ([.concurrency?, (.jobs[]?.concurrency?)] | map(select(. != null)) | .[] | (if type == "string" then . else (.group // "") end)
         | select(test("head_ref|pull_request|event\\.number")) | "concurrency keyed on the pull request: \(.)") )' "$1"
}
callee_dir() { # <dir holding the workflows> -> problems
  local g f
  for g in "${CALLEE_GATES[@]}"; do
    f="$1/$g.yml"; [[ -f $f ]] || { echo "$g.yml: missing"; continue; }
    yq -o=json '.' "$f" > "$work/callee-$g.json" 2> /dev/null || { echo "$g.yml: not readable YAML"; continue; }
    callee_problems "$work/callee-$g.json" | sed "s|^|$g.yml: |"
  done
}
out=$(callee_dir "$root/.github/workflows")
[[ -z $out ]] && ok "the eight gate reusables select nothing by a pull-request value, so a queue commit gets the full check" || no "callees: $(tr '\n' ';' <<<"$out")"
# the scripts those gates run: no PR base/head selection of files
hits=$(grep -rnE 'GITHUB_BASE_REF|GITHUB_HEAD_REF|github\.base_ref|github\.head_ref|event\.pull_request|merge-base|git (diff|log)[^|;]*(origin/|\$\{?[A-Z_]*BASE)' \
  "$root"/actions/{rust-ci-check,creusot-check,spark-check,kanren-check,agda-check,rocq-check,lean-axioms-check,tla-check} "$root/scripts/required-job-verdict.sh" 2> /dev/null | head -5)
[[ -z $hits ]] && ok "the gate actions and the verdict script have no PR-base file selection (no changed-files shortcut)" || no "a gate script selects by PR base: $hits"
# controls: a callee with a PR-derived selector is caught
cm="$work/callee-mut"; rm -rf "$cm"; mkdir -p "$cm"; cp "$root"/.github/workflows/*.yml "$cm/"
yq -o=json '.' "$root/.github/workflows/agda-gate.yml" | jq '.jobs.detect.steps += [{run: "git diff --name-only ${{ github.event.pull_request.base.sha }}"}]' | yq -P '.' - > "$cm/agda-gate.yml"
[[ -n $(callee_dir "$cm") ]] && ok "control: a callee that diffs against the PR base sha is caught" || no "control: PR-base diff in a callee was NOT caught"
yq -o=json '.' "$root/.github/workflows/rocq-gate.yml" | jq '.jobs.detect.if = "github.event_name == \u0027pull_request\u0027"' | yq -P '.' - > "$cm/rocq-gate.yml"
[[ -n $(callee_dir "$cm") ]] && ok "control: a callee job that runs only for pull_request is caught" || no "control: event-keyed job in a callee was NOT caught"
cp "$root"/.github/workflows/*.yml "$cm/"; yq -o=json '.' "$root/.github/workflows/rust-ci.yml" | jq '.concurrency = {group: "x-${{ github.head_ref }}"}' | yq -P '.' - > "$cm/rust-ci.yml"
[[ -n $(callee_dir "$cm") ]] && ok "control: a callee concurrency keyed on head_ref is caught" || no "control: head_ref concurrency in a callee was NOT caught"

echo "known gaps (${#KNOWN_GAPS[@]}), each a template that produces a PR check but is not yet queue-ready:"
for n in "${!KNOWN_GAPS[@]}"; do printf '  %s: %s\n' "$n" "${KNOWN_GAPS[$n]}"; done | sort
for n in "${!KNOWN_GAPS[@]}"; do [[ -f $root/templates/$n ]] || no "KNOWN_GAPS names a template that does not exist: $n"; done

# the scorecard caller runs on the queue but the pinned ossf/scorecard-action refuses queue events: the template must say so
grep -q 'FAILS CLOSED' "$root/templates/scorecard-caller.yml" && grep -q 'Only the default branch' "$root/templates/scorecard-caller.yml" \
  && ok "scorecard-caller documents that a queue run fails closed until the reusable has a CLI-mode scan" || no "scorecard-caller does not document the queue limitation"

# --- controls: the checker fails on each thing it exists for ---
ctl() { # <label> <template to mutate> <jq filter>  -> the mutated copy must produce a problem
  local m="$work/m"; rm -rf "$m"; mkdir -p "$m"; cp "$root"/templates/*.yml "$m/"
  yq -o=json '.' "$root/templates/$2" | jq "$3" | yq -P '.' - > "$m/$2"
  [[ -n $(check_dir "$m") ]] && ok "control: $1 is caught" || no "control: $1 was NOT caught"
}
ctl "estate-audit-caller without merge_group" estate-audit-caller.yml 'del(.on.merge_group)'
ctl "secret-scanner-caller without merge_group" secret-scanner-caller.yml 'del(.on.merge_group)'
ctl "merge_group with other types" estate-audit-caller.yml '.on.merge_group.types = ["checks_requested","destroyed"]'
ctl "a paths filter added to a queue-ready template" secret-scanner-caller.yml '.on.pull_request = {paths: ["src/**"]}'
ctl "the only job runs for pull_request only (it would skip on the queue)" estate-audit-caller.yml '.jobs.estate.if = "github.event_name == \u0027pull_request\u0027"'
ctl "a job if: the checker cannot evaluate (fails closed)" estate-audit-caller.yml '.jobs.estate.if = "contains(github.event.pull_request.labels.*.name, \u0027x\u0027)"'
ctl "a concurrency group keyed on head_ref" secret-scanner-caller.yml '.concurrency.group = "s-${{ github.head_ref }}"'
m="$work/new"; rm -rf "$m"; mkdir -p "$m"; cp "$root"/templates/*.yml "$m/"
printf 'name: New gate\non:\n  pull_request:\njobs:\n  g:\n    uses: o/r/.github/workflows/x.yml@__CICD_SUITE_SHA__\n' > "$m/brand-new-caller.yml"
[[ -n $(check_dir "$m") ]] && ok "control: a NEW caller template with pull_request and no merge_group fails loudly" || no "control: a new template without merge_group was NOT caught"
printf 'name: New gate\non:\n  pull_request:\n  merge_group:\n    types: [checks_requested]\njobs:\n  g:\n    uses: o/r/.github/workflows/x.yml@__CICD_SUITE_SHA__\n' > "$m/brand-new-caller.yml"
[[ -z $(check_dir "$m") ]] && ok "control: a new template WITH merge_group passes (the checker is not just always red)" || no "control: a new queue-ready template was flagged"
# ratchet: a listed gap that gains merge_group must be removed from the list
m="$work/ratchet"; rm -rf "$m"; mkdir -p "$m"; cp "$root"/templates/*.yml "$m/"
yq -o=json '.' "$root/templates/proven-coverage-collect.yml" | jq '.on.merge_group = {types: ["checks_requested"]}' | yq -P '.' - > "$m/proven-coverage-collect.yml"
[[ -n $(check_dir "$m") ]] && ok "control: a known gap that gains merge_group must leave the list (the list can only shrink)" || no "control: the ratchet did not fire"
# a template that does not trigger on pull_request is not subject to the rule
m="$work/nopr"; rm -rf "$m"; mkdir -p "$m"; printf 'name: x\non:\n  schedule:\n    - cron: "1 2 * * *"\njobs:\n  g:\n    uses: o/r/.github/workflows/x.yml@__CICD_SUITE_SHA__\n' > "$m/sched-caller.yml"
[[ -z $(check_dir "$m") ]] && ok "control: a schedule-only template is not subject to the rule" || no "control: a schedule-only template was flagged"

echo "queue-ready-templates: $pass passed, $bad failed"
((bad == 0))
