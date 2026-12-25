#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
#
# ci-gate-handoff.sh — may the pull_request job hand a still-running verdict over to the event-driven evaluator?
#
# A hand-off turns `gave up after N min` (red) into `pending` plus a green job. That is safe only if the verdict
# will really be written later AND a green gate-pr job cannot let a pull request merge before it is. So the answer
# is `1` only when ALL of these hold, read from the DEFAULT BRANCH (a pull request cannot edit any of it):
#   1. the caller workflow subscribes to `workflow_run` including `completed` (no `types:` = every type), so the gate
#      is re-evaluated when each awaited workflow completes;
#   2. the caller has a `schedule`, so the sweep re-evaluates a head whose run never completes (the stall path);
#   3. the CI/gate STATUS context is a REQUIRED check of the default branch (rulesets: rules/branches/{branch};
#      classic protection: branches/{branch}), so a pending status blocks the merge. Both rule sources are read;
#   4. if the gate-pr CHECK RUN (`<caller job> / CI gate`) is required and the status is NOT, the job's green
#      would satisfy merge on its own: no hand-off. If both are required, merge still needs the status, which stays
#      pending until the evaluator concludes: hand-off is allowed (the check run's green cannot satisfy merge alone).
# Any doubt is `0`, which keeps the bounded wait with its `gave up after N min` failure: no caller, unreadable YAML,
# an unreadable ruleset or branch (permissions, API error), neither context required, no gh/yq/jq.
#
# Prints `1` or `0` on stdout and the reason on stderr; always exits 0. With FACTS=1 it prints ONE tab-separated
# line instead (for ci-gate-handoff-audit.sh): caller subscribed swept status_required check_required decision reason
# where each fact is yes|no|? (? = could not be read).
#
# Env: REPO (owner/name)  DEFAULT_BRANCH  CALLER_REF (github.workflow_ref: the caller's `<repo>/<path>@<ref>`)
#      CONTEXT (the commit-status context this gate publishes)  GH_TOKEN (for gh)  FACTS=1 (audit output)
# Needs `gh`, `yq` and `jq` (preinstalled on GitHub-hosted runners). Missing any is `0`.
set -uo pipefail
caller='?' subscribed='?' swept='?' status_req='?' check_req='?' decision=0 reason=''
emit() { # <decision> <reason>
  decision=$1 reason=$2
  if [[ ${FACTS:-0} == 1 ]]; then
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$caller" "$subscribed" "$swept" "$status_req" "$check_req" "$decision" "$reason"
  else
    echo "ci-gate-handoff: $([[ $decision == 1 ]] && echo 'hand-off allowed' || echo 'no hand-off'): $reason" >&2
    echo "$decision"
  fi
  exit 0
}
no() { emit 0 "$*"; }
[[ ${REPO:-} =~ ^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9_.-]+$ ]] || no 'REPO is not an owner/name coordinate'
[[ ${DEFAULT_BRANCH:-} =~ ^[A-Za-z0-9._/-]+$ && ${DEFAULT_BRANCH:-} != *..* ]] || no 'no usable default branch'
[[ -n ${CONTEXT:-} && ${#CONTEXT} -le 128 ]] || no 'no usable status context'
ref=${CALLER_REF:-}
path=${ref#"$REPO"/}; path=${path%%@*}
[[ $path =~ ^\.github/workflows/[A-Za-z0-9._-]+\.ya?ml$ ]] || no "the caller workflow path is not a plain file under .github/workflows ('$path')"
command -v gh > /dev/null && command -v yq > /dev/null && command -v jq > /dev/null || no 'gh, yq or jq is not available'
tmp=$(mktemp -d) || no 'cannot create a temporary directory'
trap 'rm -rf "$tmp"' EXIT

# --- 1 and 2: the caller on the default branch ---------------------------------------------------------------
if gh api -H 'Accept: application/vnd.github.raw' "repos/$REPO/contents/$path?ref=$DEFAULT_BRANCH" > "$tmp/caller.yml" 2> /dev/null && [[ -s $tmp/caller.yml ]]; then
  caller=yes
  # Convert to JSON, then judge it with jq: the two yq flavours (mikefarah v4 on the runners, the python wrapper
  # elsewhere) differ in their expression dialects but both can print the document as JSON.
  json=$(yq -o=json '.' "$tmp/caller.yml" 2> /dev/null || yq '.' "$tmp/caller.yml" 2> /dev/null)
  if jq -es 'length == 1 and (.[0] | type == "object")' <<< "$json" > /dev/null 2>&1; then
    # `on` may parse as the boolean key `true` in YAML 1.1 tools; accept either spelling.
    subscribed=$(jq -r '(.on // .["true"] // {}) | (.workflow_run // null) | if . == null then "no" elif ((.types // null) == null) then "yes" elif ((.types | type) == "array" and (.types | any(. == "completed"))) then "yes" else "no" end' <<< "$json" 2> /dev/null) || subscribed='?'
    swept=$(jq -r '(.on // .["true"] // {}) | ((.schedule // []) | (type == "array" and length > 0)) | if . then "yes" else "no" end' <<< "$json" 2> /dev/null) || swept='?'
  fi
else
  caller=no
fi

# --- 3 and 4: what the default branch REQUIRES ---------------------------------------------------------------
# rulesets: every active rule that applies to the branch; classic protection: the branch summary (readable with
# contents: read, unlike branches/{branch}/protection which needs administration: read and is ambiguous between
# "not protected" and "not allowed to read": a 404 either way).
rules_ok=0
if gh api "repos/$REPO/rules/branches/$DEFAULT_BRANCH" > "$tmp/rules.json" 2> /dev/null \
   && jq -es 'length == 1 and (.[0] | type == "array" and all(.[]; type == "object"))' "$tmp/rules.json" > /dev/null 2>&1 \
   && gh api "repos/$REPO/branches/$DEFAULT_BRANCH" > "$tmp/branch.json" 2> /dev/null \
   && jq -es 'length == 1 and (.[0] | type == "object" and (.protected | type) == "boolean")' "$tmp/branch.json" > /dev/null 2>&1; then
  # a protected branch must show its protection summary; without it the classic rules are unreadable
  if jq -es 'length == 1 and (.[0] | .protected == false or (.protection | type) == "object")' "$tmp/branch.json" > /dev/null 2>&1; then rules_ok=1; fi
fi
if ((rules_ok == 1)); then
  jq -r '[ (.[] | select(.type == "required_status_checks") | (.parameters.required_status_checks // [])[]? | .context // empty) ] | .[]' "$tmp/rules.json" > "$tmp/required" 2> /dev/null || rules_ok=0
  jq -r 'if (.protection.enabled == true) and ((.protection.required_status_checks.enforcement_level // "off") != "off")
         then ((.protection.required_status_checks.contexts // [])[], ((.protection.required_status_checks.checks // [])[]? | .context // empty)) else empty end' "$tmp/branch.json" >> "$tmp/required" 2> /dev/null || rules_ok=0
fi
if ((rules_ok == 1)); then
  status_req=$(grep -qxF -- "$CONTEXT" "$tmp/required" && echo yes || echo no)
  # the gate-pr check run is named `<caller job> / CI gate` (the reusable's job is called `CI gate`)
  check_req=$(grep -E ' / CI gate$' "$tmp/required" | grep -qvxF -- "$CONTEXT" && echo yes || echo no)
fi

# --- decide --------------------------------------------------------------------------------------------------
[[ $caller == yes ]] || no "the caller $path does not exist on $DEFAULT_BRANCH (a bootstrap pull request) or could not be read"
[[ $subscribed == yes ]] || no "$path on $DEFAULT_BRANCH has no workflow_run trigger for completed runs$([[ $subscribed == '?' ]] && echo ' (the YAML could not be read)')"
[[ $swept == yes ]] || no "$path on $DEFAULT_BRANCH has no schedule, so a run that never completes would never be re-evaluated"
((rules_ok == 1)) || no "the required checks of $DEFAULT_BRANCH could not be read (rulesets or branch protection: permissions or API error), so it is not proven that a pending status blocks the merge"
[[ $status_req == yes ]] || no "the status context '$CONTEXT' is not a required check of $DEFAULT_BRANCH$([[ $check_req == yes ]] && echo '; only the gate-pr check run is required, and its green would satisfy merge before the verdict')$([[ $check_req == no ]] && echo ' (nothing about this gate is required)')"
emit 1 "$path on $DEFAULT_BRANCH re-evaluates on workflow_run completed and on the schedule, and the status '$CONTEXT' is required$([[ $check_req == yes ]] && echo ' (the gate-pr check run is required too, but merge still needs the status, which stays pending until the verdict)')"
