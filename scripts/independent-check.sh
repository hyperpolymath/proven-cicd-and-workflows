#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
#
# independent-check.sh - report-only check of ONE proof or test change (docs/INDEPENDENT-CHECK.adoc).
#
# Usage: independent-check.sh facts  OWNER/REPO PR OUT        identity of the change, and what CI did
#        independent-check.sh static CLONE OUT                 ci_ran and locked: runs no project code
#        independent-check.sh run    CLONE OUT                 new_tests and counterexamples: RUNS THE CHANGE
#        independent-check.sh breakages CLONE OUT [K/N]      breaks each part of the fix, one at a time: RUNS THE CHANGE
#        independent-check.sh report OUT                       combine; exit 0 pass, 1 fail, 3 not checked, 4 needs sign-off
#
# The steps are apart so that a workflow can run the change's own code in a job of its own, with no
# token, and judge the rest somewhere that code cannot reach.
# CLONE is a full clone that holds both commits. OUT receives change.json, ci-facts.json and *.report.json.
# Environment: CHECK_HEAD, CHECK_BASE  replay other commits than the pull request's own (full ids)
#              CHECK_MINUTES           time for `breakages` (default 60); what is left over is NOT CHECKED
#              CHECK_NOW               the time to judge "recent" by (default: now, UTC)
# Exit 2: a step did not do its work. It writes no report then, and `report` says NOT CHECKED.
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
die() { echo "independent-check: $*" >&2; exit 2; }
sha_ok() { [[ $1 =~ ^[0-9a-f]{40}$ ]]; }
field() { jq -er "$2" "$1" || die "$1 lacks $2"; }

bin() {
  local target=$ROOT/tools/independent-check/target
  cargo build --release --locked --quiet --target-dir "$target" --manifest-path "$ROOT/tools/independent-check/Cargo.toml" >&2 || die 'the checker does not build'
  BIN=$target/release/independent-check
}
load() { # OUT -> repo, head, base, config
  repo=$(field "$1/change.json" .repo) head=$(field "$1/change.json" .head) base=$(field "$1/change.json" .base)
  [[ $repo =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] && sha_ok "$head" && sha_ok "$base" || die 'change.json is malformed'
  config=$ROOT/profiles/independent-check/$repo.json
  [[ -f $config ]] || die "no config for $repo"
}
targets() { # the Rust targets that the tests build for; without one they would fail and blame the change
  local list
  mapfile -t list < <(jq -r '.rust_targets // [] | .[]' "$config")
  ((${#list[@]} == 0)) || rustup target add "${list[@]}" >&2 || die "cannot install ${list[*]}"
}
check() { # NAME ARGS... -> OUT/NAME.report.json, only when the check ran to its end
  local name=$1; shift
  if "$BIN" "$@" > "$out/$name.tmp"; then mv "$out/$name.tmp" "$out/$name.report.json"; else rm -f "$out/$name.tmp"; echo "independent-check: $name gave no result" >&2; return 1; fi
}

facts() {
  local pr=$2 f now runs='[]' last='{}' w id n ok run
  repo=$1 out=$3
  [[ $repo =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ && $pr =~ ^[1-9][0-9]*$ ]] || die 'OWNER/REPO and a number are needed'
  config=$ROOT/profiles/independent-check/$repo.json
  [[ -f $config ]] || die "no config for $repo"
  mkdir -p "$out"; f=$(mktemp -d)
  # shellcheck disable=SC2064 # expand now: the name is local
  trap "rm -rf '$f'" EXIT
  export API_CACHE=$f/cache
  # shellcheck source=scripts/ci-gate-api.sh
  source "$ROOT/scripts/ci-gate-api.sh"
  get() { api_request GET "$1" || die "cannot read $1"; }
  now=${CHECK_NOW:-$(date -u +%FT%TZ)}
  get "repos/$repo"; default=$(field "$API_BODY" .default_branch)
  get "repos/$repo/pulls/$pr"
  head=${CHECK_HEAD:-$(field "$API_BODY" .head.sha)}; base=${CHECK_BASE:-$(field "$API_BODY" .base.sha)}
  sha_ok "$head" && sha_ok "$base" || die 'a commit id is malformed'
  get "repos/$repo/compare/$base...$head"; base=$(field "$API_BODY" .merge_base_commit.sha)
  jq -n --arg r "$repo" --argjson p "$pr" --arg h "$head" --arg b "$base" '{repo: $r, pr: $p, head: $h, base: $b}' > "$out/change.json"
  get "repos/$repo/git/trees/$head?recursive=1"
  [[ $(jq -r .truncated "$API_BODY") == false ]] || die 'the file list is truncated'
  jq '[.tree[].path | select(startswith(".github/workflows/"))]' "$API_BODY" > "$f/present"
  api_list "repos/$repo/actions/runs?head_sha=$head&per_page=100" '.workflow_runs' > "$f/runs" || die 'cannot read the runs'
  while IFS= read -r run; do
    id=$(jq -r .id <<< "$run")
    # A skipped job has done nothing, so it is not counted.
    api_list "repos/$repo/actions/runs/$id/jobs?per_page=100" '.jobs' > "$f/jobs" || die "cannot read the jobs of $id"
    n=$(jq '[.[] | select(.conclusion != "skipped")] | length' "$f/jobs")
    runs=$(jq -c --argjson r "$run" --argjson n "$n" '. + [$r + {jobs_ran: $n}]' <<< "$runs")
  done < <(jq -c '.[] | {id, path: (.path | sub("@.*"; "")), event, status, conclusion}' "$f/runs")
  while IFS= read -r w; do
    ok=null
    # 404: the workflow does not exist, which the verdict reports as "no recorded success".
    if api_request GET "repos/$repo/actions/workflows/$w/runs?branch=$default&status=success&per_page=1"; then
      ok=$(jq -c '.workflow_runs[0].created_at' "$API_BODY")
    elif [[ ${API_CODE:-} != 404 ]]; then die "cannot read the runs of $w"; fi
    last=$(jq -c --arg w "$w" --argjson d "$ok" '. + {($w): $d}' <<< "$last")
  done < <(jq -r '.expected_workflows[]' "$config")
  jq -n --arg now "$now" --argjson runs "$runs" --argjson last "$last" --slurpfile p "$f/present" \
    '{now: $now, workflows_at_head: $p[0], runs: $runs, last_success_on_default: $last}' > "$out/ci-facts.json"
  echo "facts: $repo pull request $pr, $base..$head, $(jq length <<< "$runs") run(s)"
}

static() {
  clone=$1 out=$2; load "$out"; bin
  local rc=0
  check ci ci --config "$config" --facts "$out/ci-facts.json" || rc=2
  check locked locked --config "$config" --repo "$clone" --base "$base" --head "$head" || rc=2
  return "$rc"
}

run() {
  clone=$1 out=$2; load "$out"; bin; "$BIN" config --config "$config" > /dev/null || die 'the config is malformed'; targets
  local rc=0 work cmd
  work=$(mktemp -d "${CHECK_WORK:-${TMPDIR:-/tmp}}/independent-check.XXXXXX")
  # shellcheck disable=SC2064 # expand now: the names are local
  trap "git -C '$clone' worktree remove --force '$work/built' 2> /dev/null || true; rm -rf '$work'" EXIT
  # The project's code gets no GitHub token from this script's environment.
  unset GH_TOKEN GITHUB_TOKEN
  check tests tests --config "$config" --repo "$clone" --base "$base" --head "$head" --work "$work/tests" || rc=2
  mkdir -p "$out/logs"; cp "$work"/tests/*.log "$out/logs/" 2> /dev/null || true
  git -C "$clone" worktree add --quiet --detach --force "$work/built" "$head"
  mapfile -t cmd < <(jq -r '.build[]' "$config")
  if (cd "$work/built" && "${cmd[@]}") > "$out/logs/build.log" 2>&1; then
    check hunt hunt --config "$config" --repo "$clone" --base "$base" --head "$head" --work "$work/hunt" \
      --hunts "$ROOT/profiles/independent-check" --built "$work/built" || rc=2
  else echo 'independent-check: the change does not build, so nothing was hunted' >&2; rc=2; fi
  return "$rc"
}

breakages() {
  clone=$1 out=$2; load "$out"; bin; "$BIN" config --config "$config" > /dev/null || die 'the config is malformed'; targets
  local rc=0 work share=${3:-1/1}
  [[ $share =~ ^[1-9][0-9]*/[1-9][0-9]*$ ]] || die "a share is K/N, not $share"
  work=$(mktemp -d "${CHECK_WORK:-${TMPDIR:-/tmp}}/independent-check.XXXXXX")
  # shellcheck disable=SC2064 # expand now: the names are local
  trap "rm -rf '$work'" EXIT
  unset GH_TOKEN GITHUB_TOKEN
  check "breakages.${share%/*}" breakages --config "$config" --repo "$clone" --base "$base" --head "$head" --work "$work/b" \
    --shard "$share" --minutes "${CHECK_MINUTES:-60}" || rc=2
  mkdir -p "$out/logs-breakages.${share%/*}"; cp "$work"/b/*.log "$work"/b/*.diff "$work"/b/mutants/mutants.out/*.{json,txt} "$out/logs-breakages.${share%/*}/" 2> /dev/null || true
  return "$rc"
}

report() {
  bin
  local files=()
  shopt -s nullglob; files=("$1"/*.report.json)
  "$BIN" combine "${files[@]}"
}

for t in git jq cargo; do command -v "$t" > /dev/null || die "$t is required"; done
case ${1:-}:$# in
  facts:4) command -v gh > /dev/null || die 'gh is required'; facts "$2" "$3" "$4" ;;
  static:3) static "$2" "$3" ;;
  run:3) run "$2" "$3" ;;
  breakages:3 | breakages:4) breakages "$2" "$3" "${4:-1/1}" ;;
  report:2) report "$2" ;;
  *) sed -n '5,19s/^# \{0,1\}//p' "${BASH_SOURCE[0]}" >&2; exit 2 ;;
esac
