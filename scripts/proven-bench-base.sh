#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# proven-bench-base.sh: print the base commit SHA the relative bench gate compares against (run inside the head checkout).
# Env: BASE_SHA (the event's base: PR base.sha, merge_group base_sha, push `before`; may be empty or all zeros)
#      DEFAULT_BRANCH  GH_TOKEN (optional, for private fetches)  GITHUB_SHA (head; default HEAD)  BENCH_NAME
#      BENCH_FETCH_DEPTH (default 200, the bound on history fetched for the merge-base)
# A usable BASE_SHA is used as is. Empty or all zeros (the first push of a new branch) resolves to
# `git merge-base origin/<default branch> HEAD` after a bounded-depth fetch. Fails closed, naming the cause, only when
# that is unresolvable too: a speed gate must not go red for a reason that has nothing to do with speed, and must not
# guess a base either.
set -uo pipefail
name=${BENCH_NAME:-bench}
die() { echo "::error::bench $name: $*" >&2; exit 1; }
b=${BASE_SHA:-}
if [[ $b =~ ^[0-9a-f]{40}$ && $b != 0000000000000000000000000000000000000000 ]]; then printf '%s\n' "$b"; exit 0; fi
default=${DEFAULT_BRANCH:-}
[[ -n $default ]] || die "no usable base commit (got '${b:-empty}') and no default branch to take a merge-base with; relative mode cannot compare and does not fall back to the absolute baseline"
head=${GITHUB_SHA:-$(git rev-parse HEAD 2>/dev/null)} || true
[[ $head =~ ^[0-9a-f]{40}$ ]] || die "cannot resolve the head commit to take a merge-base with"
depth=${BENCH_FETCH_DEPTH:-200}
auth=(); [[ -n ${GH_TOKEN:-} ]] && auth=(-c "http.extraheader=AUTHORIZATION: basic $(printf 'x-access-token:%s' "$GH_TOKEN" | base64 -w0)")
git "${auth[@]}" fetch -q --no-tags --depth="$depth" origin "+refs/heads/$default:refs/remotes/origin/$default" "$head" 2>/dev/null \
  || die "no usable base commit (got '${b:-empty}') and fetching origin/$default (depth $depth) failed; relative mode cannot compare"
mb=$(git merge-base "refs/remotes/origin/$default" "$head" 2>/dev/null) && [[ $mb =~ ^[0-9a-f]{40}$ ]] \
  || die "no usable base commit (got '${b:-empty}') and no merge-base of origin/$default and $head within $depth commits; relative mode cannot compare"
echo "::notice::bench $name: no event base (got '${b:-empty}'); using merge-base of origin/$default and the head: $mb" >&2
printf '%s\n' "$mb"
