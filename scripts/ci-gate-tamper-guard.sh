#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
#
# ci-gate-tamper-guard.sh - fail a pull request that touches the gate's own files unless the owner
# approved that change. Reads metadata through `gh` only; never checks out or runs pull request code.
#
# Environment (all through env:, never interpolated into a script):
#   REPO PR_NUMBER        what to inspect
#   APPROVAL_LABEL        default gate-change-approved
#   PROFILE               optional: the repository's CI/gate profile (profiles/ci-gate/<owner>/<repo>.json).
#                         Every `workflow` path it names is protected too: a pull request that rewrites a
#                         workflow that produces a required check into a no-op job of the same name would
#                         otherwise pass the gate by itself. A set but unreadable or malformed profile is an
#                         error (fail closed). Unset: the static list below only.
#   GUARD_RESULT          optional: a file the guard writes its verdict to, as one JSON object
#                         {"verdict":"ok"|"approved"|"unapproved"|"error","paths":[...]}. It is written by jq
#                         on EVERY exit path, so a caller never has to parse the guard's stdout, where an
#                         API-supplied file name appears in prose and could imitate a message.
#
# Protected files (a rename counts through both its old and its new name):
PROTECTED=(
  '.github/workflows/ci-gate*.yml'
  '.github/workflows/ci-gate*.yaml'
  'scripts/check-required-contexts.sh'
  'scripts/ci-gate-*.sh'
  'scripts/validate-ci-gate-profile.sh'
  'templates/ci-gate*.yml'
  'profiles/ci-gate/*'
)
#
# Approval = the label is on the pull request NOW (its latest labeled/unlabeled event is `labeled`),
# the actor of that labeled event holds `admin` on the repository (GET collaborators/{login}/permission,
# `.permission == "admin"`; a write or maintain actor, an unreadable or malformed answer, or a missing
# actor all refuse), AND it was applied AFTER the newest commit of the pull request (committer date). So any later
# push needs the label re-applied. THE LIMIT: a commit date is written by the pusher, so a deliberate
# backdating or a force-push of older commits can defeat the comparison; GitHub exposes no reliable
# push time to a read-only job. This is tamper-EVIDENT, not tamper-proof, and AGENTS MUST NEVER APPLY
# THE LABEL: it is the owner's act (docs/CI-GATE.adoc, "Tamper guard").
#
# Exit 0: no gate file touched, or approved. Exit 1: not approved, and EVERY error (fail closed);
# GUARD_RESULT tells the two apart.
set -uo pipefail
APPROVAL_LABEL=${APPROVAL_LABEL:-gate-change-approved}
touched=(); PROFILE_PATHS=()

result() { # <verdict> [path ...] -> GUARD_RESULT, whole or not at all
  [[ -n ${GUARD_RESULT:-} ]] || return 0
  jq -cn --arg v "$1" '{verdict: $v, paths: ($ARGS.positional | sort | unique)}' --args "${@:2}" > "$GUARD_RESULT.new" 2> /dev/null \
    && mv -f "$GUARD_RESULT.new" "$GUARD_RESULT" 2> /dev/null || rm -f "$GUARD_RESULT" "$GUARD_RESULT.new" 2> /dev/null
}
fail() { echo "::error::gate tamper guard: $1"; result error; exit 1; }
unapproved() { echo "::error::gate tamper guard: $1"; result unapproved "${touched[@]}"; exit 1; }

protected() { # <path> -> 0 if it is a gate file
  local f=$1 p
  for p in "${PROTECTED[@]}"; do
    # shellcheck disable=SC2053
    [[ $f == $p ]] && return 0
  done
  for p in "${PROFILE_PATHS[@]}"; do
    [[ $f == "$p" ]] && return 0
  done
  return 1
}

if [[ -n ${PROFILE:-} ]]; then
  # every workflow file the profile names is a gate file; compared literally, never as a glob
  pp=$(jq -r 'if (.checks | type) == "array" and (.checks | length) > 0 and all(.checks[]; (.workflow | type) == "string" and (.workflow | length) > 0)
              then [.checks[].workflow] | unique | .[] else error("no workflow paths") end' "$PROFILE" 2> /dev/null) \
    || fail 'the profile is unreadable or names no workflow paths; cannot tell which files are gate files'
  mapfile -t PROFILE_PATHS <<< "$pp"
fi

if [[ ${1:-} == --match ]]; then # test hook: print the protected ones among the given paths
  shift; rc=1
  for f in "$@"; do protected "$f" && { echo "$f"; rc=0; }; done
  exit $rc
fi

[[ ${REPO:-} =~ ^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9_.-]+$ && ${REPO#*/} != . && ${REPO#*/} != .. ]] || fail 'REPO is not an owner/name coordinate'
[[ ${PR_NUMBER:-} =~ ^[1-9][0-9]*$ ]] || fail 'PR_NUMBER is not a pull request number'
[[ $APPROVAL_LABEL =~ ^[A-Za-z0-9._-]{1,50}$ ]] || fail 'APPROVAL_LABEL is malformed'

files=$(gh api --paginate "repos/$REPO/pulls/$PR_NUMBER/files?per_page=100" --jq '.[] | {filename, previous_filename}') \
  || fail 'could not list the changed files; no verdict'
n=$(jq -s 'length' <<< "$files") || fail 'could not count the changed files'
# The files API stops at 3000 files: a larger pull request cannot be checked, so it is refused.
(( n < 3000 )) || fail 'the pull request has 3000 or more changed files; the guard cannot check it'
# A file name with a newline would be split into two names below, neither of which need match a gate-file
# pattern, so such a pull request is refused (fail closed) instead of being judged on pieces.
jq -se 'all(.[]; ((.filename, (.previous_filename // "")) | contains("\n") | not))' <<< "$files" > /dev/null \
  || fail 'a changed file name contains a newline; the guard cannot check it'

while IFS= read -r f; do
  [[ -n $f ]] || continue
  protected "$f" && touched+=("$f")
done < <(jq -rs '.[] | .filename, (.previous_filename // empty)' <<< "$files")
if (( ${#touched[@]} == 0 )); then
  echo "gate tamper guard: no gate file is touched by this pull request ($n files checked)"; result ok; exit 0
fi
list=$(printf '%s\n' "${touched[@]}" | LC_ALL=C sort -u | paste -sd, -)

events=$(gh api --paginate "repos/$REPO/issues/$PR_NUMBER/events?per_page=100" --jq '.[] | select(.event == "labeled" or .event == "unlabeled") | {event, label: .label.name, at: .created_at, actor: (.actor.login // "")}') \
  || fail 'could not read the label events; no verdict'
latest=$(jq -rs --arg l "$APPROVAL_LABEL" '
  map(select(.label == $l)) | sort_by(.at) | if length == 0 then "" else last | if .event == "labeled" then [.at, .actor] | @tsv else "" end end' <<< "$events") \
  || fail 'could not evaluate the label events'
if [[ -z $latest ]]; then
  unapproved "this pull request touches gate files ($list) and the label '$APPROVAL_LABEL' is not applied. Only the repository owner may apply it; agents must not."
fi
IFS=$'\t' read -r label_at actor <<< "$latest"
[[ -n $label_at ]] || fail 'the label event has no time'

# The actor of the latest labeled event must hold admin. The login is validated before it is put into
# a URL; a missing actor (a deleted account), a bot, an API error or an unexpected answer all refuse.
[[ $actor =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,38})$ ]] \
  || unapproved "gate files are touched ($list); the actor of the latest '$APPROVAL_LABEL' event is missing or not a user login, so it cannot be shown to be an admin"
perm=$(gh api "repos/$REPO/collaborators/$actor/permission" --jq '.permission') \
  || fail "could not read the repository permission of '$actor'; no verdict"
[[ $perm == admin ]] \
  || unapproved "gate files are touched ($list); '$APPROVAL_LABEL' was applied by '$actor' whose repository permission is '${perm:-none}', not admin. Only an admin's label counts."

commits=$(gh api --paginate "repos/$REPO/pulls/$PR_NUMBER/commits?per_page=100" --jq '.[] | .commit.committer.date') \
  || fail 'could not read the pull request commits; no verdict'
nc=$(printf '%s\n' "$commits" | grep -c . || true)
(( nc >= 1 && nc < 250 )) || fail 'the pull request has no commits or 250 or more; the guard cannot check the label against them'
newest=$(printf '%s\n' "$commits" | jq -Rn '[inputs | select(length > 0) | fromdateiso8601] | max') \
  || fail 'could not parse the commit dates'
applied=$(jq -rn --arg t "$label_at" '$t | fromdateiso8601') || fail 'could not parse the label time'
if (( applied > newest )); then
  echo "gate tamper guard: gate files touched ($list); '$APPROVAL_LABEL' applied by admin '$actor' after the newest commit; approved"
  result approved "${touched[@]}"; exit 0
fi
unapproved "gate files are touched ($list) and '$APPROVAL_LABEL' was applied before the newest commit; the owner must re-apply it after every push."
