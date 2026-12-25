#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
#
# ci-gate-tamper-status.sh - judge the pull requests whose head is HEAD_SHA with the gate tamper guard
# (scripts/ci-gate-tamper-guard.sh) and RETURN a verdict to the publisher through a result file. It posts
# no status of its own: the verdict is folded into `CI/gate` by scripts/ci-gate-publish.sh (docs/CI-GATE.adoc,
# "Tamper guard"). The former separate context `CI/gate-tamper-guard` is no longer published, so no ruleset
# ever has to name it.
#
# It runs from default-branch evaluators of the reusable gate (the `workflow_run` job, the sweep) and, for its
# OWN pull request, from the `pull_request` job (see PR_NUMBER).
# AGENTS MUST NEVER APPLY THE APPROVAL LABEL.
#
# Environment (all through env:, never interpolated into a script):
#   REPO HEAD_SHA          the repository and the commit being judged
#   RESULT                 the file the verdict is written to (required): one JSON object
#                          {"verdict":"ok"|"unapproved"|"error","prs":[<numbers>],"paths":[<gate files>]}.
#                          It is written by jq, whole or not at all, and it is the ONLY channel for the verdict:
#                          the paths come from the API (file names are the pull request author's), so they are
#                          never read back from stdout, where one could imitate a message of this script.
#   SUITE                  directory holding scripts/ci-gate-tamper-guard.sh and the profile of REPO, both read
#                          from the suite at its pinned commit
#   CI_GATE_STATUS_LIB     the REST layer (scripts/ci-gate-api.sh): the open-pull-request listing and the head
#                          re-read go through its api_list / api_request (conditional, paged, retried)
#   PR_NUMBERS             SET (the sweep, which already holds a complete listing): the space-separated open pull
#                          request numbers whose head is HEAD_SHA; empty = none. UNSET (the workflow_run job and
#                          the pull_request job): this script lists the open pull requests itself
#                          (repos/REPO/pulls?state=open, every page) and judges each one whose head is HEAD_SHA,
#                          forks included. The event's own `pull_requests` is never used: GitHub names only
#                          same-repository pull requests there, so an unapproved fork pull request sharing the
#                          head would go unjudged. A listing that fails or is malformed is an error (failure).
#   PR_NUMBER              optional hint: one more pull request to judge (the `pull_request` job passes its own).
#                          It AUGMENTS the listing, never replaces it, and is dropped like any other number when
#                          that pull request no longer has HEAD_SHA as its head.
#
# Verdict: ok when every judged pull request touches no gate file or is approved (or none is judged);
# unapproved when any touches a gate file without the owner's approval, paths = those files; error on
# EVERY other failure (the listing, the guard, a head that cannot be read, a malformed number): fail closed.
# Exit: 0 when RESULT was written, 1 when no verdict could be produced (the publisher then fails closed).
set -uo pipefail
fatal() { echo "::error::ci-gate-tamper-status: $1; NO TAMPER VERDICT WAS PRODUCED"; exit 1; }

[[ -n ${RESULT:-} ]] || fatal 'RESULT is not set'
write_result() { # <verdict> <prs: space-separated numbers> [path ...]
  local v=$1 prs=$2; shift 2
  jq -cn --arg v "$v" --arg p "$prs" '{verdict: $v, prs: ($p | split(" ") | map(select(length > 0) | tonumber)), paths: ($ARGS.positional | sort | unique)}' --args "$@" > "$RESULT.new" \
    && mv -f "$RESULT.new" "$RESULT" || { rm -f "$RESULT.new" "$RESULT"; fatal 'could not write RESULT'; }
}
error() { echo "::error::ci-gate-tamper-status: $1; failing closed"; write_result error ''; exit 0; }
rm -f "$RESULT"

[[ ${REPO:-} =~ ^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9_.-]+$ && ${REPO#*/} != . && ${REPO#*/} != .. ]] || error 'REPO is not an owner/name coordinate'
[[ ${HEAD_SHA:-} =~ ^[0-9a-f]{40}$ ]] || error 'HEAD_SHA is not a 40-hex commit'
GUARD="${SUITE:-}/scripts/ci-gate-tamper-guard.sh"
PROFILE="${SUITE:-}/profiles/ci-gate/$REPO.json"
[[ -n ${SUITE:-} && -s $GUARD ]] || error 'the guard script is missing from the suite'
[[ -s $PROFILE ]] || error 'the profile is missing from the suite'
# shellcheck source=/dev/null
[[ -n ${CI_GATE_STATUS_LIB:-} ]] && source "$CI_GATE_STATUS_LIB" && declare -F api_list api_request > /dev/null \
  || error 'the REST layer is unreadable'
TMP=$(mktemp -d) || error 'could not make a scratch directory'
trap 'rm -rf "$TMP"' EXIT

prs=()
if [[ -z ${PR_NUMBERS+x} ]]; then
  # List mode: every open pull request headed by HEAD_SHA, forks included, one listing per call. Any failure
  # of the listing, or an entry that is not {number, head.sha}, is an error.
  if listing=$(api_list "repos/$REPO/pulls?state=open&per_page=100" '.') \
    && picked=$(jq -r --arg h "$HEAD_SHA" 'if all(.[]; type == "object" and (.number | type) == "number" and (.head | type) == "object" and (.head.sha | type) == "string")
        then (.[] | select(.head.sha == $h) | .number | tostring) else error("malformed") end' <<< "$listing" 2> /dev/null); then
    [[ -z $picked ]] || mapfile -t prs <<< "$picked"
  else
    error 'could not list the open pull requests'
  fi
else
  read -r -a prs <<< "${PR_NUMBERS:-}"
fi
[[ -z ${PR_NUMBER:-} ]] || prs+=("$PR_NUMBER")
for n in "${prs[@]}"; do
  [[ $n =~ ^[1-9][0-9]{0,9}$ ]] || error 'a pull request number is malformed'
done
if ((${#prs[@]} == 0)); then
  echo "ci-gate-tamper-status: no pull request has $HEAD_SHA as its head; nothing to judge"
  write_result ok ''; exit 0
fi
mapfile -t prs < <(printf '%s\n' "${prs[@]}" | sort -un)

judged=(); unapproved=(); bad=(); paths=()
for n in "${prs[@]}"; do
  g="$TMP/guard.$n.json"; rm -f "$g"
  out=$(env REPO="$REPO" PR_NUMBER="$n" PROFILE="$PROFILE" GUARD_RESULT="$g" bash "$GUARD" 2>&1); rc=$?
  printf '%s\n' "$out"
  # The guard reads the pull request as it is NOW, not as of HEAD_SHA. Read the head after the guard: if it is
  # no longer HEAD_SHA the verdict may describe another commit, and this pull request no longer heads HEAD_SHA,
  # so it is left out (its new head gets its own verdict). A failed read fails closed. This does not see a head
  # that moves away and back during the guard.
  now=''
  if api_request GET "repos/$REPO/pulls/$n"; then now=$(jq -r '.head.sha // empty' "$API_BODY" 2> /dev/null) || now=''; fi
  if [[ $now =~ ^[0-9a-f]{40}$ && $now != "$HEAD_SHA" ]]; then
    echo "ci-gate-tamper-status: #$n now heads $now, not $HEAD_SHA; its verdict is not published here"
    continue
  fi
  judged+=("$n")
  headread=1
  if [[ $now != "$HEAD_SHA" ]]; then
    echo "::error::gate tamper guard: could not read the head of #$n after judging it"; headread=0
  fi
  v=$(jq -r 'if type == "object" and (.verdict | type) == "string" then .verdict else "" end' "$g" 2> /dev/null) || v=''
  # A head that could not be re-read is never a pass (an error), but an unapproved verdict stays unapproved:
  # it names the files the owner has to look at.
  ((headread == 1)) || [[ $rc:$v == 1:unapproved ]] || { bad+=("$n"); continue; }
  case "$rc:$v" in
    0:ok | 0:approved) ;;
    1:unapproved)
      unapproved+=("$n")
      mapfile -t -O "${#paths[@]}" paths < <(jq -r 'if (.paths | type) == "array" then .paths[] | select(type == "string") else empty end' "$g" 2> /dev/null) ;;
    *) bad+=("$n") ;;
  esac
done
if ((${#judged[@]} == 0)); then
  echo "ci-gate-tamper-status: no listed pull request still has $HEAD_SHA as its head; nothing to judge"
  write_result ok ''; exit 0
fi
if ((${#unapproved[@]} > 0)); then
  echo "ci-gate-tamper-status: unapproved gate-file change in $(printf '#%s ' "${unapproved[@]}")"
  write_result unapproved "${unapproved[*]}" "${paths[@]}"
elif ((${#bad[@]} > 0)); then
  echo "::error::ci-gate-tamper-status: the guard could not judge $(printf '#%s ' "${bad[@]}"); failing closed"
  write_result error "${bad[*]}"
else
  echo "ci-gate-tamper-status: no unapproved gate-file change in $(printf '#%s ' "${judged[@]}")"
  write_result ok "${judged[*]}"
fi
exit 0
