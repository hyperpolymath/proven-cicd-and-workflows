# jq program: the reasons a workflow or caller template (as JSON) would not run FOR REAL on a merge-queue commit.
# On merge_group GitHub ignores `paths:` filters, leaves github.head_ref / base_ref / pull_request.* empty, and a job
# skipped by an `if:` reports as passing: each of those is a fail-open for a required check.
# JOB-level `if:` expressions are decided by evaluation, not here (tests/lib/gh-if.sh): a template may split a PR-only job
# from the job that runs on the queue; the rule is that at least one job must run on a merge_group event.
# Usage: jq -r -f tests/lib/queue-problems.jq <workflow.json>   (empty output = queue-ready)
def trig: (.on // .["true"] // {});
( (if (trig | has("merge_group") | not) then "no merge_group trigger" else empty end),
  (if (trig | has("merge_group")) and ((trig.merge_group // null) != null) and ((trig.merge_group.types // null) != ["checks_requested"])
     then "merge_group types are not [checks_requested]" else empty end),
  (if ([trig[]? | objects | keys[]] | any(. == "paths" or . == "paths-ignore"))
     then "a paths/paths-ignore filter on a trigger (ignored on merge_group)" else empty end),
  ((.jobs // {}) | to_entries[] | .key as $j | [.value.steps[]?.if?] | .[] | select(. != null) | tostring
     | select(test("pull_request|head_ref|base_ref|event\\.number")) | "job \($j): a step if: keyed on the pull request would skip on merge_group: \(.)"),
  (del(.jobs[]?."runs-on") | [.. | strings | select(test("github\\.event\\.pull_request\\.(base|head)\\.(sha|ref)|github\\.base_ref|github\\.head_ref|pull_request\\.number|github\\.event\\.number"))]
     | .[] | "a PR-only value (empty on merge_group): \(.[0:90])"),
  ([.concurrency?, (.jobs[]?.concurrency?)] | map(select(. != null)) | .[] | (if type == "string" then . else (.group // "") end)
     | select((test("github\\.ref|github\\.sha|merge_group\\.head_sha") | not) or test("head_ref|pull_request\\.number|event\\.number"))
     | "concurrency group is not keyed on the ref/sha, or is keyed on the PR: \(.)")
)
