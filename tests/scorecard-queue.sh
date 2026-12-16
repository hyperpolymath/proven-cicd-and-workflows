#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# scorecard-reusable.yml on a merge-queue commit. GitHub counts a SKIPPED required job as passing, and a merge_group event has no
# pull_request payload, so a job guarded `if: github.event_name == 'pull_request'` would report `Run Scorecard PR` skipped on the
# queue without scanning anything. The rule: a merge_group run either scans the queue commit for real (job `pull-request`) or
# fails; it never reports skipped or passing without scanning, and the publishing job never runs on a queue ref.
# Mutant controls prove the checks can fail. Needs mikefarah yq v4 and jq.
set -uo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
wf="$root/.github/workflows/scorecard-reusable.yml"
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
pass=0 bad=0
ok() { pass=$((pass + 1)); echo "ok   $*"; }
no() { bad=$((bad + 1)); echo "FAIL $*"; }
command -v yq > /dev/null && command -v jq > /dev/null || { echo "scorecard-queue: yq and jq are required"; exit 2; }
yq --version 2>&1 | grep -q mikefarah || { echo "scorecard-queue: mikefarah yq v4 is required"; exit 2; }

# Evaluate a GitHub `if:` expression with jq for the subset used here (github.event_name, ==, !=, &&, ||, quotes, parentheses).
# (Same evaluator as the ci-gate tests; to be shared once it lands in tests/lib.) Non-zero when it cannot be evaluated.
gh_if() { # <expr> <event_name> -> true|false
  local e=$1 prog
  e=${e#'${{'}; e=${e%'}}'}
  prog=$(printf '%s' "$e" | sed -E "s/'/\"/g; s/&&/ and /g; s/\|\|/ or /g; s/github\.event_name/\$ev/g")
  jq -n -r --arg ev "$2" "($prog) // false | tostring" 2> /dev/null
}
# verdicts <workflow json> <event> -> "<scan job runs?> <PR job runs?>" by evaluation (an absent if: runs)
runs() { # <json> <job> <event>
  local x; x=$(jq -r --arg j "$2" '.jobs[$j].if // ""' "$1")
  [[ -z $x ]] && { echo true; return; }
  gh_if "$x" "$3" || echo unevaluable
}
# problems <json> -> one line per way the workflow could skip or pass without scanning on a merge_group event
problems() {
  local j=$1 r
  # the job that scans for real on the queue must run, and the publishing job must not
  r=$(runs "$j" pull-request merge_group); [[ $r == true ]] || echo "the pull-request job does not run on merge_group (it would report skipped = passing without scanning): $r"
  r=$(runs "$j" scorecard merge_group);    [[ $r == false ]] || echo "the publishing scorecard job would run on a merge queue ref: $r"
  # unchanged behaviour elsewhere: PRs scan in the PR job, never in the publishing one; other events publish
  [[ $(runs "$j" pull-request pull_request) == true && $(runs "$j" scorecard pull_request) == false ]] || echo "pull_request routing changed"
  [[ $(runs "$j" scorecard push) == true && $(runs "$j" pull-request push) == false ]] || echo "push routing changed"
  # the real scan step must be unconditional in the PR job (an `if:` on it could skip the scan while the job reports passing)
  jq -e '[.jobs["pull-request"].steps[] | select((.uses // "") | startswith("ossf/scorecard-action@"))] | length == 1 and all(.[]; has("if") | not)' "$j" > /dev/null 2>&1 \
    || echo "the pull-request job's scan step is missing, duplicated, or guarded by an if:"
  # the checkout must be the queue commit, and it is verified to be the merge group's head
  jq -e '[.jobs["pull-request"].steps[] | select((.uses // "") | startswith("actions/checkout@")) | .with.ref][0] | tostring | test("github\\.sha")' "$j" > /dev/null 2>&1 \
    || echo "the pull-request job's checkout does not fall back to github.sha (the queue commit)"
  jq -e '.jobs["pull-request"].steps | any(.[]; ((.env.EXPECTED // "") | test("merge_group\\.head_sha")) and ((.run // "") | test("rev-parse HEAD")))' "$j" > /dev/null 2>&1 \
    || echo "no step verifies the checkout is the merge group's head commit"
  # a job that scanned nothing must fail: the last step runs whenever the SARIF was not reconciled, with no event guard
  jq -e '.jobs["pull-request"].steps[-1] | ((.if // "") | test("reconciled")) and ((.if // "") | test("github\\.event_name") | not) and ((.run // "") | test("exit 1"))' "$j" > /dev/null 2>&1 \
    || echo "the final fail-closed step is missing, guarded by the event, or does not exit 1"
  # no step of the PR job may be skipped on merge_group by an event guard other than the queue-only identity step and the code-scanning upload
  jq -r '.jobs["pull-request"].steps[] | select((.if // "") | test("github\\.event_name")) | "\(.name)|\(.if)"' "$j" \
    | while IFS='|' read -r name cond; do
        case $name in
          "Verify the queue commit under test") [[ $cond == "github.event_name == 'merge_group'" ]] || echo "step '$name' has an unexpected if: $cond" ;;
          "Upload SARIF to code scanning") ;;
          *) echo "step '$name' is guarded by the event: $cond" ;;
        esac
      done
}

yq -o=json '.' "$wf" > "$work/real.json"
p=$(problems "$work/real.json")
[[ -z $p ]] && ok "on merge_group the PR job scans the queue commit (unconditionally, verified as the group head) and the publishing job does not run" || no "scorecard-reusable.yml: $(tr '\n' ';' <<<"$p")"
[[ $(runs "$work/real.json" pull-request merge_group) == true ]] && ok "evaluated: 'Run Scorecard PR' RUNS on a merge_group event" || no "'Run Scorecard PR' does not run on merge_group"
[[ $(runs "$work/real.json" scorecard merge_group) == false ]] && ok "evaluated: 'Run Scorecard' (publishing) does NOT run on a merge_group event" || no "the publishing job runs on merge_group"

# the fail-closed step really fails when nothing was scanned: run the SARIF selection block with no results.sarif
sel=$(jq -r '.jobs["pull-request"].steps[] | select(.id == "select-sarif") | .run' "$work/real.json")
d="$work/sel"; mkdir -p "$d"; printf '%s\n' "$sel" > "$d/select.sh"
( cd "$d" && RC=0 RECONCILED_FILE="$d/none" GITHUB_OUTPUT="$d/out" bash select.sh > "$d/log" 2>&1 ); rc=$?
[[ $rc != 0 ]] && ok "control: with no results.sarif the selection step exits $rc (a run that scanned nothing cannot pass)" || no "control: the selection step passed with no results.sarif"
echo '{"runs":[]}' > "$d/results.sarif"; echo 'x' > "$d/rec.sarif"
( cd "$d" && RC=0 RECONCILED_FILE="$d/rec.sarif" GITHUB_OUTPUT="$d/out2" bash select.sh > "$d/log2" 2>&1 ); rc=$?
[[ $rc == 0 ]] && grep -q 'reconciled=true' "$d/out2" && ok "control: with a SARIF report the selection step selects it (the check is not always red)" || no "control: the selection step failed with a report present (rc=$rc)"

# --- mutants: each hazard the rule exists for is caught ---
mut() { # <label> <jq filter>: the mutation must APPLY (valid JSON, different from the real workflow) and then be caught
  jq "$2" "$work/real.json" > "$work/mut.json" 2> "$work/mut.err" && jq -e . "$work/mut.json" > /dev/null 2>&1 && ! cmp -s "$work/real.json" "$work/mut.json" \
    || { no "control: the mutation '$1' did not apply ($(head -c 120 "$work/mut.err"))"; return; }
  [[ -n $(problems "$work/mut.json") ]] && ok "control: $1 is caught" || no "control: $1 was NOT caught"
}
mut "the PR job guarded for pull_request only (the original skip)" '.jobs["pull-request"].if = "github.event_name == 'pull_request'"'
mut "the publishing job also running on merge_group" '.jobs.scorecard.if = "github.event_name != 'pull_request'"'
mut "a job if: that cannot be evaluated (fails closed)" '.jobs["pull-request"].if = "contains(github.event_name, 'group')"'
mut "an if: on the scan step" '.jobs["pull-request"].steps |= map(if (.uses // "") | startswith("ossf/scorecard-action@") then . + {if: "github.event_name == 'pull_request'"} else . end)'
mut "a checkout that does not fall back to the queue commit" '.jobs["pull-request"].steps |= map(if (((.uses // "") | startswith("actions/checkout@")) and (.with.ref != null)) then .with.ref = "${{ github.event.pull_request.head.sha }}" else . end)'
mut "no verification of the queue head" '.jobs["pull-request"].steps |= map(select(.name != "Verify the queue commit under test"))'
mut "the final fail-closed step guarded by the event" '.jobs["pull-request"].steps[-1].if = "github.event_name == 'pull_request' && " + .jobs["pull-request"].steps[-1].if'
mut "a step skipped on the queue by an event guard" '.jobs["pull-request"].steps |= map(if .id == "measure" then . + {if: "github.event_name == 'pull_request'"} else . end)'
jq '.' "$work/real.json" > "$work/same.json"
[[ -z $(problems "$work/same.json") ]] && ok "control: an unchanged copy is not flagged (the checker is not just always red)" || no "control: an unchanged copy was flagged"

echo "scorecard-queue: $pass passed, $bad failed"
((bad == 0))
