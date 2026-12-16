#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# The workflows the suite's own CI / gate waits on (the profile's native workflows) must run FOR REAL on a merge-queue
# commit: carry the merge_group trigger, and contain nothing that would skip, mis-range or mis-key a queue run.
# On merge_group GitHub ignores `paths:` filters, leaves github.head_ref / base_ref / pull_request.* empty, and a job
# skipped by an `if:` reports as passing, so each of those is a fail-open for a required check.
# Mutant controls prove the checker can fail. Needs mikefarah yq v4 and jq.
set -uo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
profile="$root/profiles/ci-gate/hyperpolymath/proven-cicd-and-workflows.json"
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
pass=0; bad=0
ok() { pass=$((pass + 1)); echo "ok   $*"; }
no() { bad=$((bad + 1)); echo "FAIL $*"; }
command -v yq > /dev/null && command -v jq > /dev/null || { echo "queue-ready-workflows: yq and jq are required"; exit 2; }
yq --version 2>&1 | grep -q mikefarah || { echo "queue-ready-workflows: mikefarah yq v4 is required"; exit 2; }

# problems <workflow as JSON> -> one line per problem (empty = queue-ready)
problems() {
  jq -r '
    def trig: (.on // .["true"] // {});
    ( (if (trig | has("merge_group") | not) then "no merge_group trigger" else empty end),
      (if (trig | has("merge_group")) and ((trig.merge_group // null) != null) and ((trig.merge_group.types // null) != ["checks_requested"])
         then "merge_group types are not [checks_requested]" else empty end),
      (if ([trig[]? | objects | keys[]] | any(. == "paths" or . == "paths-ignore"))
         then "a paths/paths-ignore filter on a trigger (ignored on merge_group)" else empty end),
      ((.jobs // {}) | to_entries[] | .key as $j | ([.value.if?] + [.value.steps[]?.if?]) | .[] | select(. != null) | tostring
         | select(test("pull_request|head_ref|base_ref|event\\.number")) | "job \($j): an if: keyed on the pull request would skip on merge_group: \(.)"),
      (del(.jobs[]?."runs-on") | [.. | strings | select(test("github\\.event\\.pull_request\\.(base|head)\\.(sha|ref)|github\\.base_ref|github\\.head_ref|pull_request\\.number|github\\.event\\.number"))]
         | .[] | "a PR-only value (empty on merge_group): \(.[0:90])"),
      ([.concurrency?, (.jobs[]?.concurrency?)] | map(select(. != null)) | .[] | (if type == "string" then . else (.group // "") end)
         | select((test("github\\.ref|github\\.sha|merge_group\\.head_sha") | not) or test("head_ref|pull_request\\.number|event\\.number"))
         | "concurrency group is not keyed on the ref/sha, or is keyed on the PR: \(.)")
    )' "$1"
}
toj() { yq -o=json '.' "$1"; }

# the workflows the self-caller's gate waits on, read from the suite's own profile (not a hard-coded list)
mapfile -t wfs < <(jq -r '.checks[].workflow' "$profile" | sort -u)
(( ${#wfs[@]} == 5 )) && ok "the suite's profile names five native workflows: ${wfs[*]##*/}" || no "the profile names ${#wfs[@]} workflows, expected 5"
for wf in "${wfs[@]}"; do
  f="$root/$wf"; n=${wf##*/}
  [[ -f $f ]] || { no "$n: missing"; continue; }
  toj "$f" > "$work/$n.json"
  p=$(problems "$work/$n.json")
  [[ -z $p ]] && ok "$n: carries merge_group and nothing in it would skip, mis-range or mis-key a queue run" || no "$n: $(tr '\n' ';' <<<"$p")"
done

# a stamped copy must stay equal to the published template: merge_group comes from the template, never a hand edit
bash "$root/scripts/proven-stamp.sh" check "$root/.github/workflows/proven-lock-gate.yml" > /dev/null 2>&1 \
  && ok "proven-lock-gate.yml still matches its stamp (the merge_group trigger came from the template, not a hand edit)" || no "proven-lock-gate.yml fails its stamp check"
stamp=$(sed -n 2p "$root/.github/workflows/proven-lock-gate.yml")
want=$(jq -r '.artifacts[]|select(.artifact=="proven-lock-gate")|"# proven-cicd: proven-lock-gate@\(.version) sha256:\(.sha256)"' "$root/proven/manifest.json")
[[ $stamp == "$want" ]] && ok "proven-lock-gate.yml carries the manifest's current version and hash" || no "stamp '$stamp' is not the manifest's '$want'"
pin=$(sed -n 's/^ *PROVEN_SHA: "\([0-9a-f]\{40\}\)".*/\1/p' "$root/.github/workflows/proven-lock-gate.yml")
if git -C "$root" cat-file -e "$pin^{commit}" 2> /dev/null; then
  have=$(git -C "$root" show "$pin:proven/manifest.json" | jq -r '[.artifacts[]|select(.artifact=="proven-lock-gate")|.version][0]')
  cur=$(jq -r '[.artifacts[]|select(.artifact=="proven-lock-gate")|.version][0]' "$root/proven/manifest.json")
  [[ $(printf '%s\n' "$have" "$cur" | sort -V | head -1) == "$cur" ]] && ok "its PROVEN_SHA suite lists proven-lock-gate $have, not older than the copy's $cur (no not_run:suite-behind)" || no "PROVEN_SHA $pin lists $have, older than the copy's $cur"
else
  echo "skip the PROVEN_SHA manifest check: $pin is not in this clone (fetch it to run it)"
fi

# --- mutant controls: the checker fails on each hazard it exists for (a checker that only goes green proves nothing) ---
base="$work/secret-scanner.yml.json"
mut() { # <label> <jq filter that plants the hazard>
  jq "$2" "$base" > "$work/mut.json"
  [[ -n $(problems "$work/mut.json") ]] && ok "control: $1 is caught" || no "control: $1 was NOT caught"
}
mut "a workflow without merge_group" 'del(.on.merge_group)'
mut "merge_group with other types" '.on.merge_group.types = ["checks_requested","destroyed"]'
mut "a paths filter on pull_request (ignored on merge_group)" '.on.pull_request = {paths: ["src/**"]}'
mut "a paths-ignore filter on push" '.on.push["paths-ignore"] = ["docs/**"]'
mut "a job if: that runs only for pull_request (skips on the queue)" '.jobs.scan.if = "github.event_name == 'pull_request'"'
mut "a job if: keyed on head_ref" '.jobs.scan.if = "github.head_ref != ''"'
mut "a step if: keyed on pull_request.*" '.jobs.scan.steps = [{if: "github.event.pull_request.draft == false", run: "true"}]'
mut "a range base from pull_request.base.sha (empty on merge_group)" '.jobs.scan.env = {BASE: "${{ github.event.pull_request.base.sha }}"}'
mut "a range base from github.base_ref" '.jobs.scan.env = {BASE: "${{ github.base_ref }}"}'
mut "a concurrency group keyed on head_ref" '.concurrency.group = "x-${{ github.head_ref }}"'
mut "a constant concurrency group (queue entries would cancel one another)" '.concurrency.group = "secrets"'
mut "a concurrency group keyed on the PR number" '.concurrency.group = "x-${{ github.event.pull_request.number }}-${{ github.ref }}"'
jq '.jobs.scan.with."fast-pr" = false' "$base" > "$work/okmut.json"
[[ -z $(problems "$work/okmut.json") ]] && ok "control: an unrelated edit is not flagged (the checker is not just always red)" || no "control: an unrelated edit was flagged"

echo "queue-ready-workflows: $pass passed, $bad failed"
((bad == 0))
