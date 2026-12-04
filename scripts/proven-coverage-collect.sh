#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# proven-coverage-collect.sh detect WORKSPACE
# proven-coverage-collect.sh collect WORKSPACE [STAMPED_WORKFLOW]
#
# The consumer side of the proven coverage collector (increment three of
# Hypatia's proven-coverage design). The stamped workflow
# (templates/proven-coverage-collect.yml) fetches this repository at its pinned
# SHA, verifies the commit, and runs this script from that checkout.
#
# SHADOW ONLY. This script collects. It never judges a coverage number: Hypatia
# does that (`mix hypatia.coverage.report`). It exits 1 never. A language it
# cannot measure, a tool that fails and a test run that fails are each reported
# with a reason and the run still exits 0.
#
#   detect   print rust=, elixir= and js= (true|false), one per line, for
#            $GITHUB_OUTPUT. Cheap: Cargo.toml, mix.exs, package.json at the root.
#   collect  for each detected language, one raw run (all tests) and one proven
#            run (a subset), writing under WORKSPACE/.proven-coverage/:
#              .proven-coverage/<raw|proven>/llvm.json      Rust, cargo llvm-cov --json
#              .proven-coverage/<raw|proven>/elixir.lcov    Elixir, Mix :cover data as LCOV
#              .proven-coverage/<raw|proven>/js.lcov        JS, c8 lcovonly
#              <report>.meta.json              sidecar, schema
#                                              hypatia.proven-coverage.report-meta/1
#              .proven-coverage/collect-report.json         what was collected, and why not
#              .proven-coverage/summary.md                  the same, as a table
#            The summary is also appended to $GITHUB_STEP_SUMMARY when set.
#
# Environment. GITHUB_REPOSITORY and GITHUB_SHA are required (the sidecar is
# refused by Hypatia without them, and nothing is invented). GITHUB_RUN_ID is
# shared by the raw and proven runs; without it the run id is local-<sha>.
#   PROVEN_COV_RUST_TOOLCHAIN       default stable; `--branch` only when it starts with nightly
#   PROVEN_COV_RUST_PROVEN_FILTER   default prop_ (test-name substring of the proven run)
#   PROVEN_COV_JS_RAW_TESTS         default test/**/*.test.js (space separated globs for node --test)
#   PROVEN_COV_JS_PROVEN_TESTS      default test/**/props.test.js
#
# The last line printed is PROVEN_COVERAGE_CLASS=<class>:
#   collected            exit 0: every detected language was attempted; see the
#                        summary for any report that is missing and why
#   nothing_to_collect   exit 0: no Cargo.toml, mix.exs or package.json
#   not_run:<why>        exit 2: usage, jq, env or drift. The job fails: the
#                        collector itself could not run.
set -uo pipefail

suite=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
mode=${1:-} workspace=${2:-} stamped=${3:-}
readonly artifact=proven-coverage-collect
readonly c8_version=10.1.3

finish() { local class=$1 code=$2; echo "PROVEN_COVERAGE_CLASS=$class"; exit "$code"; }

[[ -d $workspace ]] || { echo "usage: proven-coverage-collect.sh detect|collect WORKSPACE [STAMPED_WORKFLOW]" >&2; finish not_run:usage 2; }
workspace=$(cd "$workspace" && pwd)

repo_root=$(realpath -e "$workspace") || finish not_run:usage 2
plan=$(bash "$suite/scripts/coverage-projects.sh" "$repo_root") || finish not_run:projects 2
if [[ $mode == detect ]]; then
  for l in rust elixir js; do
    if grep -q "^$l"$'\t' <<<"$plan"; then echo "$l=true"; else echo "$l=false"; fi
  done
  exit 0
fi
[[ $mode == collect ]] || { echo "usage: proven-coverage-collect.sh detect|collect WORKSPACE [STAMPED_WORKFLOW]" >&2; finish not_run:usage 2; }

command -v jq >/dev/null || { echo "proven-coverage-collect: jq missing" >&2; finish not_run:toolchain 2; }
[[ -n ${GITHUB_REPOSITORY:-} && ${GITHUB_SHA:-} =~ ^[0-9a-fA-F]{40}$ ]] ||
  { echo "proven-coverage-collect: GITHUB_REPOSITORY and a 40-hex GITHUB_SHA are required" >&2; finish not_run:env 2; }
run_id=${GITHUB_RUN_ID:-local-$GITHUB_SHA}

# A copy whose body no longer matches its stamp is not the proven content.
if [[ -n $stamped ]]; then
  rc=0; bash "$suite/scripts/proven-stamp.sh" check "$workspace/$stamped" >&2 || rc=$?
  [[ $rc == 0 ]] || finish not_run:drift 2
fi
version=
[[ -n $stamped && -f $workspace/$stamped ]] &&
  version=$(head -n 2 "$workspace/$stamped" | sed -n 's/^# proven-cicd: [^@]*@\([^ ]*\) .*/\1/p')

artifact_root=$repo_root/.proven-coverage
rm -rf -- "$artifact_root" && mkdir -p "$artifact_root" || finish not_run:output 2
scratch=$(mktemp -d) || finish not_run:output 2
rows=$scratch/rows
touch "$rows" || finish not_run:output 2
trap 'rm -rf -- "$scratch"' EXIT

# Count successful, executed tests in the runner's own summary. Absence of
# a recognized count is null and cannot satisfy the independent judgement.
run_tests() {
  local lang=$1
  shift
  local rc=0
  (cd "$workspace" && "$@") >"$scratch/test.log" 2>&1 || rc=$?
  cat "$scratch/test.log" >&2
  test_count=$(LC_ALL=C awk -v lang="$lang" '
    lang=="rust" && /^test result: ok\. [0-9]+ passed;/ { n += $4; seen=1 }
    lang=="js" && /^# pass [0-9]+$/ { n=$3; seen=1 }
    # Mix 1.19 emits separate doctest/property/test populations. Its
    # parenthesized excluded count is already outside the selected total.
    lang=="elixir" && /^[0-9]+ (doctests?|property|properties|tests?)[, ]/ && /[0-9]+ failures?/ {
      sub(/ \([0-9]+ excluded\)$/, "")
      gsub(/,/, "")
      total=0; omitted=0; valid=(NF % 2 == 0)
      for (i=1; i<=NF; i+=2) {
        if ($i !~ /^[0-9]+$/) valid=0
        else if ($(i+1) ~ /^(tests?|doctests?|property|properties)$/) total+=$i
        else if ($(i+1) ~ /^(failures?|skipped|excluded|invalid)$/) omitted+=$i
        else valid=0
      }
      if (valid) { n=total-omitted; seen=1 } else seen=0
    }
    END { if (seen && n>=0) print n; else print "null" }
  ' "$scratch/test.log")
  return "$rc"
}
log() { echo "proven-coverage-collect: $*" >&2; }

# sidecar REPORT ROLE TOOL TOOL_VERSION
sidecar() {
  local report=$1 role=$2 tool=$3 ver=$4
  # Convert source paths while the checkout location is known. The judge
  # rejects external paths and resolves every measured source at the subject SHA.
  if [[ $tool == cargo-llvm-cov ]]; then
    jq --arg prefix "$repo_root/" --arg root "$project" '
      def source: if startswith($prefix) then ltrimstr($prefix)
        elif startswith("/") or $root == "." then . else $root + "/" + . end;
      walk(if type == "object" and has("filename") then .filename |= source
           elif type == "object" and has("filenames") then .filenames |= map(source) else . end)
    ' "$report" > "$scratch/normalized" || finish not_run:output 2
  else
    awk -v prefix="$repo_root/" -v root="$project" '
      /^SF:/ { f=substr($0,4); if (index(f,prefix)==1) f=substr(f,length(prefix)+1);
               else if (root!="." && f !~ /^\//) f=root "/" f; print "SF:" f; next }
      { print }
    ' "$report" > "$scratch/normalized" || finish not_run:output 2
  fi
  if [[ $test_count == null || $test_count == 0 ]]; then note "$role: positive executed-test count unavailable ($test_count)"; fi
  mv -- "$scratch/normalized" "$report" || finish not_run:output 2
  jq -n --arg repo "$GITHUB_REPOSITORY" --arg commit "$GITHUB_SHA" --arg run "$run_id" \
    --arg role "$role" --arg tool "$tool" --arg ver "$ver" --arg root "$project" \
    --arg compiler "$compiler" --argjson tests "$test_count" --argjson exit_code "$rc" --arg sha "$(sha256sum "$report" | cut -d' ' -f1)" \
    '{schema: "hypatia.proven-coverage.report-meta/1", repo: $repo, commit: $commit,
      run_id: $run, role: $role, tool: $tool, tool_version: $ver, toolchain: $compiler, root: $root, tests: $tests, exit_code: $exit_code, sha256: $sha}' > "$report.meta.json" || finish not_run:output 2
}
# row LANGUAGE STATUS RAW PROVEN REASON  (RAW/PROVEN: report path or empty)
row() {
  local lang=$1 status=$2 raw=$3 proven=$4 why=$5
  local raw_meta= proven_meta=
  if [[ -n $raw ]]; then raw_meta=$(sha256sum < "$repo_root/$raw.meta.json" | cut -d' ' -f1) || finish not_run:output 2; fi
  if [[ -n $proven ]]; then proven_meta=$(sha256sum < "$repo_root/$proven.meta.json" | cut -d' ' -f1) || finish not_run:output 2; fi
  jq -cn --arg rm "$raw_meta" --arg pm "$proven_meta" --arg l "$lang" --arg s "$status" --arg r "$raw" --arg p "$proven" --arg why "$why" --arg root "$project" \
  '{language: $l, root: $root, raw_meta_sha256: $rm, proven_meta_sha256: $pm, status: $s, raw: (if $r == "" then null else $r end),
    proven: (if $p == "" then null else $p end), reason: (if $why == "" then null else $why end)}' >> "$rows" || finish not_run:output 2; }

reasons=
note() { local why=$1; reasons+="${reasons:+; }$why"; }

collect_rust() {
  local tc=${PROVEN_COV_RUST_TOOLCHAIN:-stable} filter=${PROVEN_COV_RUST_PROVEN_FILTER:-prop_}
  local raw= proven= ver rc args=(--workspace --json)
  reasons=
  command -v cargo >/dev/null && (cd "$workspace" && cargo llvm-cov --version) >/dev/null 2>&1 || { row rust not_measured "" "" "cargo-llvm-cov is not installed"; return; }
  local compiler; compiler=$(cd "$workspace" && rustc --version 2>/dev/null) || compiler=unknown
  ver=$(cd "$workspace" && cargo llvm-cov --version | awk '{print $2}')
  [[ -f $workspace/Cargo.lock ]] && args+=(--locked)
  [[ $tc == nightly* ]] && args+=(--branch)
  rc=0; run_tests rust cargo llvm-cov "${args[@]}" --output-path "$cov/raw/llvm.json" || rc=$?
  if [[ $rc == 0 && -s $cov/raw/llvm.json ]] && jq -e . "$cov/raw/llvm.json" >/dev/null 2>&1; then
    raw=$relative/raw/llvm.json; sidecar "$cov/raw/llvm.json" raw cargo-llvm-cov "$ver"
  else rm -f "$cov/raw/llvm.json"; note "raw run exited $rc (build or test failure)"; fi
  rc=0; run_tests rust cargo llvm-cov "${args[@]}" --output-path "$cov/proven/llvm.json" -- "$filter" || rc=$?
  if [[ $rc == 0 && -s $cov/proven/llvm.json ]] && jq -e . "$cov/proven/llvm.json" >/dev/null 2>&1; then
    proven=$relative/proven/llvm.json; sidecar "$cov/proven/llvm.json" proven cargo-llvm-cov "$ver"
  else rm -f "$cov/proven/llvm.json"; note "proven run (filter $filter) exited $rc"; fi
  row rust "$([[ -n $raw && -n $proven && -z $reasons ]] && echo collected || echo partial)" "$raw" "$proven" "$reasons"
}

collect_elixir() {
  local raw= proven= ver rc conv=$suite/scripts/coverdata-to-lcov.exs run
  reasons=
  command -v mix >/dev/null || { row elixir not_measured "" "" "mix is not installed"; return; }
  [[ -f $conv ]] || { row elixir not_measured "" "" "converter scripts/coverdata-to-lcov.exs missing"; return; }
  [[ ! -L $workspace/cover ]] || { row elixir not_measured "" "" "indirect cover directory"; return; }
  local compiler; compiler=$(cd "$workspace" && mix --version 2>/dev/null | tail -n 1) || compiler=unknown
  (cd "$workspace" && mix deps.get) >&2 || { row elixir not_measured "" "" "mix deps.get failed"; return; }
  ver=$(cd "$workspace" && MIX_ENV=test mix run --no-start "$conv" --tools-version 2>/dev/null | tail -n 1)
  [[ -n $ver ]] || ver=unknown
  for run in raw proven; do
    local only=() out=
    [[ $run == proven ]] && only=(--only proven)
    # A stale export from an earlier run must never be converted: delete it first,
    # and convert only a file this invocation created.
    rm -f -- "$workspace/cover/$run.coverdata"
    rc=0; run_tests elixir env MIX_ENV=test mix test --cover "${only[@]}" --export-coverage "$run" || rc=$?
    if [[ -s $workspace/cover/$run.coverdata ]]; then
      if (cd "$workspace" && MIX_ENV=test mix run --no-start "$conv" "cover/$run.coverdata" "$cov/$run/elixir.lcov") >&2 &&
         grep -q '^SF:' "$cov/$run/elixir.lcov"; then
        sidecar "$cov/$run/elixir.lcov" "$run" erlang-cover "$ver"
        out=$relative/$run/elixir.lcov
        [[ $rc == 0 ]] || note "$run: mix test exited $rc (report kept)"
      else note "$run: conversion to LCOV failed"; fi
    else note "$run: no fresh coverdata (mix test exited $rc)"; fi
    if [[ $run == raw ]]; then raw=$out; else proven=$out; fi
  done
  row elixir "$([[ -n $raw && -n $proven && -z $reasons ]] && echo collected || echo partial)" "$raw" "$proven" "$reasons"
}

collect_js() {
  local raw_g=${PROVEN_COV_JS_RAW_TESTS:-test/**/*.test.js} proven_g=${PROVEN_COV_JS_PROVEN_TESTS:-test/**/props.test.js}
  local raw= proven= rc run globs out
  reasons=
  command -v npx >/dev/null && command -v node >/dev/null || { row js not_measured "" "" "node or npx is not installed"; return; }
  local compiler; compiler=$(cd "$workspace" && node --version 2>/dev/null) || compiler=unknown
  for run in raw proven; do
    if [[ $run == raw ]]; then globs=$raw_g; else globs=$proven_g; fi
    local tmp; tmp=$(mktemp -d); out=
    set -f
    # shellcheck disable=SC2086
    rc=0; run_tests js npx --yes "c8@$c8_version" --reporter=lcovonly --report-dir="$tmp/report" \
      --temp-directory="$tmp/v8" node --test --test-reporter=tap $globs || rc=$?
    set +f
    if [[ -s $tmp/report/lcov.info ]] && grep -q '^SF:' "$tmp/report/lcov.info"; then
      cp "$tmp/report/lcov.info" "$cov/$run/js.lcov"; sidecar "$cov/$run/js.lcov" "$run" c8 "$c8_version"
      out=$relative/$run/js.lcov
      [[ $rc == 0 ]] || note "$run: node --test exited $rc (report kept)"
    else note "$run: no report (node --test $globs exited $rc)"; fi
    rm -rf -- "$tmp"
    if [[ $run == raw ]]; then raw=$out; else proven=$out; fi
  done
  row js "$([[ -n $raw && -n $proven && -z $reasons ]] && echo collected || echo partial)" "$raw" "$proven" "$reasons"
}

workloads=()
if [[ -n $plan ]]; then mapfile -t workloads <<<"$plan"; fi
for workload in "${workloads[@]}"; do
    IFS=$'\t' read -r language project <<<"$workload"
    workspace=$repo_root
    if [[ $project != . ]]; then workspace+=/$project; fi
    relative=.proven-coverage
    if [[ $project != . ]]; then relative+=/projects/$language/$(printf %s "$project" | sha256sum | cut -d' ' -f1); fi
    cov=$repo_root/$relative
    mkdir -p "$cov/raw" "$cov/proven" || finish not_run:output 2
    setup_var=PROVEN_COV_${language^^}_AVAILABLE
    if [[ ${!setup_var:-true} == true ]]; then "collect_$language" </dev/null
    else row "$language" not_measured "" "" "workflow toolchain setup failed"; fi
done
[[ $(wc -l < "$rows") -eq ${#workloads[@]} ]] || finish not_run:denominator 2
cov=$artifact_root

# Summary. No percentages: Hypatia judges.
{
  if [[ ! -s $rows ]]; then
    echo "### Proven coverage collector"; echo
    echo "Nothing to collect: no Cargo.toml, mix.exs or package.json in the configured project set."
  else
    echo "### Proven coverage collector (shadow: collected, not judged)"; echo
    echo "| Language | Raw report | Proven report | Why missing |"
    echo "|---|---|---|---|"
    jq -r '[(if .root == "." then .language else (.language + " @ " + .root) end), (if .raw then "yes" else "no" end), (if .proven then "yes" else "no" end),
            (.reason // "" | gsub("\\|"; "/"))] | "| " + join(" | ") + " |"' "$rows"
    echo; echo "Hypatia judges these reports (\`mix hypatia.coverage.report\`)."
  fi
} > "$cov/summary.md"
jq -s --arg repo "$GITHUB_REPOSITORY" --arg commit "$GITHUB_SHA" --arg run "$run_id" --arg v "$version" \
  '{schema: "proven-cicd/coverage-collect-report/v1", artifact: "proven-coverage-collect", content_version: $v,
    repo: $repo, commit: $commit, run_id: $run, workload_count: length, languages: .}' "$rows" > "$cov/collect-report.json" || finish not_run:output 2
cat "$cov/summary.md"
[[ -z ${GITHUB_STEP_SUMMARY:-} ]] || cat "$cov/summary.md" >> "$GITHUB_STEP_SUMMARY" || true

if [[ -s $rows ]]; then finish collected 0; else finish nothing_to_collect 0; fi
