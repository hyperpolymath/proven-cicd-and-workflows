#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
#
# ci-gate-handoff.sh — may the pull_request job hand a still-running verdict over to the event-driven evaluator?
#
# Prints `1` or `0` on stdout (the reason on stderr), and always exits 0: any doubt is `0`, which keeps the
# bounded wait with its `gave up after N min` failure, exactly as before. `1` only when the CALLER workflow on the
# DEFAULT BRANCH (so a pull request cannot edit it, and the bootstrap pull request that adds the caller gets `0`):
#   - subscribes to `workflow_run` including the `completed` type (no `types:` means every type), so the gate is
#     re-evaluated when each awaited workflow completes, AND
#   - has a `schedule`, so the sweep re-evaluates a pending head whose run never completes (the stall path: the
#     verdict turns a run that outlives timeout_minutes into a failure that names it).
# Without either, pending would stand until someone re-ran the gate, and a hand-off would be a silent hang.
#
# Env: REPO (owner/name)  DEFAULT_BRANCH  CALLER_REF (github.workflow_ref: the caller's `<repo>/<path>@<ref>`)
#      GH_TOKEN (for gh)  CI_GATE_HANDOFF_DEBUG=1 prints nothing extra; the reason is always on stderr.
# Needs `gh`, `yq` and `jq` (preinstalled on GitHub-hosted runners). Missing any is `0`.
set -uo pipefail
no() { echo "ci-gate-handoff: no hand-off: $*" >&2; echo 0; exit 0; }
[[ ${REPO:-} =~ ^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9_.-]+$ ]] || no 'REPO is not an owner/name coordinate'
[[ ${DEFAULT_BRANCH:-} =~ ^[A-Za-z0-9._/-]+$ && ${DEFAULT_BRANCH:-} != *..* ]] || no 'no usable default branch'
ref=${CALLER_REF:-}
path=${ref#"$REPO"/}; path=${path%%@*}
[[ $path =~ ^\.github/workflows/[A-Za-z0-9._-]+\.ya?ml$ ]] || no "the caller workflow path is not a plain file under .github/workflows ('$path')"
command -v gh > /dev/null && command -v yq > /dev/null && command -v jq > /dev/null || no 'gh, yq or jq is not available'
tmp=$(mktemp) || no 'cannot create a temporary file'
trap 'rm -f "$tmp"' EXIT
gh api -H 'Accept: application/vnd.github.raw' "repos/$REPO/contents/$path?ref=$DEFAULT_BRANCH" > "$tmp" 2> /dev/null \
  || no "the caller $path does not exist on $DEFAULT_BRANCH (a bootstrap pull request) or could not be read"
[[ -s $tmp ]] || no "the caller $path on $DEFAULT_BRANCH is empty"
# Convert to JSON, then judge it with jq: the two yq flavours (mikefarah v4 on the runners, the python wrapper
# elsewhere) differ in their expression dialects but both can print the document as JSON.
json=$(yq -o=json '.' "$tmp" 2> /dev/null || yq '.' "$tmp" 2> /dev/null) && jq -e 'type == "object"' <<< "$json" > /dev/null 2>&1 \
  || no "the caller $path on $DEFAULT_BRANCH is not readable YAML"
# `on` may parse as the boolean key `true` in YAML 1.1 tools; accept either spelling.
subscribed=$(jq -r '(.on // .["true"] // {}) | (.workflow_run // null) | if . == null then "no" elif ((.types // null) == null) then "yes" elif ((.types | type) == "array" and (.types | any(. == "completed"))) then "yes" else "no" end' <<< "$json" 2> /dev/null) \
  || no "the caller $path on $DEFAULT_BRANCH has an unexpected shape"
[[ $subscribed == yes ]] || no "$path on $DEFAULT_BRANCH has no workflow_run trigger for completed runs"
swept=$(jq -r '(.on // .["true"] // {}) | ((.schedule // []) | (type == "array" and length > 0))' <<< "$json" 2> /dev/null) || no "the caller $path has an unexpected shape"
[[ $swept == true ]] || no "$path on $DEFAULT_BRANCH has no schedule, so a run that never completes would never be re-evaluated"
echo "ci-gate-handoff: hand-off allowed: $path on $DEFAULT_BRANCH re-evaluates on workflow_run completed and on the schedule" >&2
echo 1
