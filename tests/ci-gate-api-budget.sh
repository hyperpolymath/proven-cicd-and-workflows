#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
#
# tests/ci-gate-api-budget.sh - a bench: REST requests BILLED against the repository's GITHUB_TOKEN budget
# per gate evaluation, before (the publisher at BASE, default origin/main) and after (this tree's
# publisher, whose reads and writes go through the one REST layer, scripts/ci-gate-api.sh). Both run against the same fake GitHub (the stub of
# tests/ci-gate.sh), so the difference is the request pattern only.
#
# Billing model (GitHub's, for the primary limit): every request counts, including errors, except a
# 304 Not Modified answer to a conditional request; `gh api --paginate` costs one request per page of
# 100; `gh api rate_limit` is free. The suite-file fetch of the workflow is counted from the workflow
# itself (one contents request per `fetch`, or none when the git route works).
#
# It asserts that AFTER never bills more than BEFORE in any scenario, and that both sides publish the
# same verdict line (an absent line fails). It prints the resolved BASE commit and the table.
# Usage: bash tests/ci-gate-api-budget.sh [BASE]
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
BASE=${1:-origin/main}
FX="$ROOT/tests/fixtures/ci-gate"
WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT
FAIL=0

# The tamper guard moved from a separate step (BASE: ci-gate-tamper-status.sh posting CI/gate-tamper-guard after the
# publisher, on workflow_run completed) into the publisher's verdict (this tree: the same scripts, called by the publisher,
# returning their verdict in a file, reading through the REST layer). So the BEFORE side of a whole gate job is BASE's
# publisher PLUS BASE's tamper step; the AFTER side is this tree's publisher alone.
#
# the fake GitHub: the heredoc of tests/ci-gate.sh, verbatim
mkdir -p "$WORK/inner" "$WORK/bin"
awk '/^cat > "\$FAKEGH\/bin\/gh" <<.FAKEGH_EOF.$/ { on = 1; next } /^FAKEGH_EOF$/ { on = 0 } on' "$ROOT/tests/ci-gate.sh" > "$WORK/inner/gh"
[[ -s $WORK/inner/gh ]] || { echo "could not extract the fake gh from tests/ci-gate.sh"; exit 1; }
chmod +x "$WORK/inner/gh"
cat > "$WORK/bin/gh" <<'EOF'
#!/usr/bin/env bash
# billing front: runs the fake, then appends the billed request count to $BILL
inner="$INNER/gh"
if [[ " $* " == *" -i "* ]]; then
  out=$("$inner" "$@"); rc=$?
  code=$(head -n 1 <<< "$out" | awk '{print $2}')
  [[ $code == 304 ]] && echo "0 $code $*" >> "$BILL" || echo "1 $code $*" >> "$BILL"
  printf '%s\n' "$out"; exit "$rc"
fi
if [[ " $* " == *" rate_limit "* ]]; then exec "$inner" "$@"; fi
out=$("$inner" "$@"); rc=$?
n=1
if [[ " $* " == *" --paginate "* ]]; then
  lines=$(grep -c . <<< "$out"); n=$(( (lines + 99) / 100 )); ((n >= 1)) || n=1
fi
echo "$n paginate $*" >> "$BILL"
printf '%s\n' "$out"; exit "$rc"
EOF
chmod +x "$WORK/bin/gh"

suite() { # <dir> <publisher source> <tamper status source> <tamper guard source>
  mkdir -p "$1/scripts" "$1/profiles/ci-gate/example"
  cp "$ROOT"/scripts/ci-gate-verdict.sh "$ROOT"/scripts/validate-ci-gate-profile.sh "$1/scripts/"
  cp "$2" "$1/scripts/ci-gate-publish.sh"
  cp "$ROOT"/profiles/ci-gate/validate.jq "$ROOT"/profiles/ci-gate/select-runs.jq "$ROOT"/profiles/ci-gate/join-checks.jq "$1/profiles/ci-gate/"
  cp "$FX/profile.json" "$1/profiles/ci-gate/example/repo.json"
}
git -C "$ROOT" show "$BASE:scripts/ci-gate-publish.sh" > "$WORK/old-publish.sh" || { echo "no publisher at $BASE"; exit 1; }
git -C "$ROOT" show "$BASE:scripts/ci-gate-tamper-status.sh" > "$WORK/old-status.sh" || { echo "no tamper status script at $BASE"; exit 1; }
git -C "$ROOT" show "$BASE:scripts/ci-gate-tamper-guard.sh" > "$WORK/old-guard.sh" || { echo "no tamper guard script at $BASE"; exit 1; }
suite "$WORK/before" "$WORK/old-publish.sh" "$WORK/old-status.sh" "$WORK/old-guard.sh"
suite "$WORK/after" "$ROOT/scripts/ci-gate-publish.sh" "$ROOT/scripts/ci-gate-tamper-status.sh" "$ROOT/scripts/ci-gate-tamper-guard.sh"
# each side sources the layer its own workflow writes (CI_GATE_STATUS_LIB): BASE's status writer, this tree's REST layer
heredoc() { awk '/<<.CI_GATE_STATUS_EOF.$/{f=1;next} /^ *CI_GATE_STATUS_EOF$/{f=0} f' | sed 's/^          //'; }
git -C "$ROOT" show "$BASE:.github/workflows/ci-gate.yml" | heredoc > "$WORK/before-lib.sh"
heredoc < "$ROOT/.github/workflows/ci-gate.yml" > "$WORK/after-lib.sh"
[[ -s $WORK/before-lib.sh && -s $WORK/after-lib.sh ]] || { echo "could not extract the status writer / REST layer from the workflows"; exit 1; }

T0=$(date -u -d '2026-11-17T10:00:00Z' +%s); NOW=$((T0 + 30 * 60)); SHA=$(printf 'a%.0s' $(seq 40))
scenario() { # <runs jq over the fixture> [jobs jq over the fixture] -> a fresh fake GitHub state in $WORK/gh
  rm -rf "$WORK/gh"; mkdir -p "$WORK/gh"
  jq -c "$1" "$FX/workflow-runs.json" > "$WORK/gh/runs.1.json"; jq -c "${2:-.}" "$FX/jobs.json" > "$WORK/gh/jobs.json"
  echo 0 > "$WORK/gh/clock"; : > "$WORK/gh/sleeps"
  # no open pull request at the head, unless a scenario adds one (PRS=1)
  if [[ ${PRS:-0} == 1 ]]; then
    printf '[{"number":7,"updated_at":"2026-11-17T10:00:00Z","head":{"sha":"%s"}}]\n' "$SHA" > "$WORK/gh/pulls.json"
    printf '[{"filename":"README.adoc"},{"filename":"src/main.rs"}]\n' > "$WORK/gh/files.json"; echo "{\"7\":\"$SHA\"}" > "$WORK/gh/heads.json"
  else echo '[]' > "$WORK/gh/pulls.json"; fi
}
billed() { # <before|after> -> billed requests of one publisher invocation
  : > "$WORK/bill"; rm -rf "$WORK/pw"
  env PATH="$WORK/bin:$PATH" INNER="$WORK/inner" BILL="$WORK/bill" FAKEGH_DIR="$WORK/gh" REPO=example/repo HEAD_SHA="$SHA" \
    CONTEXT=CI/gate TIMEOUT_MINUTES=180 GATE_NAME='CI gate' SUITE="$WORK/$1" CI_GATE_STATUS_LIB="$WORK/$1-lib.sh" WORK="$WORK/pw" CI_GATE_NOW="$NOW" \
    CI_GATE_CLOCK="$WORK/clock" CI_GATE_SLEEP="$WORK/nap" GITHUB_OUTPUT="$WORK/gho" GITHUB_STEP_SUMMARY="$WORK/gss" \
    bash "$WORK/$1/scripts/ci-gate-publish.sh" > "$WORK/$1.out" 2>&1
  prc=$?
  if [[ $1 == before ]]; then
    # BASE's separate tamper step (workflow_run completed): lists the open pull requests itself, judges each, posts its own status
    env PATH="$WORK/bin:$PATH" INNER="$WORK/inner" BILL="$WORK/bill" FAKEGH_DIR="$WORK/gh" REPO=example/repo HEAD_SHA="$SHA" \
      SUITE="$WORK/before" RUN_ID=1 bash "$WORK/before/scripts/ci-gate-tamper-status.sh" > "$WORK/before.tamper.out" 2>&1 || true
  fi
  echo "$prc:$(awk '{ s += $1 } END { print s + 0 }' "$WORK/bill")"
}
printf '#!/usr/bin/env bash\ncat "%s/gh/clock"\n' "$WORK" > "$WORK/clock"
printf '#!/usr/bin/env bash\necho $(( $(cat "%s/gh/clock") + $1 )) > "%s/gh/clock"\n' "$WORK" "$WORK" > "$WORK/nap"
chmod +x "$WORK/clock" "$WORK/nap"

# 344 extra completed `CI gate` runs on the same head: what proven-cicd's main head carried (348 in all)
BUSY='. + [range(344) as $i | .[3] | .id = 5000 + $i | .check_suite_id = 9000 + .id | .created_at = "2026-11-17T10:05:00Z"]'
# 22 workflows on the head: the fixture's 4 runs and 18 more, one completed job each (check runs of suite 9000 + run id)
MANY_RUNS='. + [range(100; 118) | {id: ., check_suite_id: (9000 + .), name: "Extra \(.)", workflow_id: (. + 1000), event: "pull_request", run_attempt: 1, status: "completed", conclusion: "success", created_at: "2026-11-17T10:00:00Z", path: ".github/workflows/extra-\(.).yml"}]'
MANY_JOBS='. + [range(100; 118) | {id: (3000 + .), name: "Job \(.)", status: "completed", conclusion: "success", run: {id: ., name: "Extra \(.)", status: "completed"}}]'
ACTIVE='map(if .id == 12 then .status = "in_progress" | .conclusion = null else . end)'

# The suite files are read by one git fetch (#179), on both sides, so they cost no REST call on the
# git route; the contents-API count is only what a private suite or a failed fetch would pay.
suite_cost() { # <workflow text on stdin> -> 0 when the files come by git, else the contents-API fetch count
  local t; t=$(cat)
  if grep -q 'fetch -q --depth 1' <<< "$t"; then echo 0; else grep -cE '^ +fetch [a-z"]' <<< "$t"; fi
}
old_fetch=$(git -C "$ROOT" show "$BASE:.github/workflows/ci-gate.yml" | suite_cost)
new_fetch=$(suite_cost < "$ROOT/.github/workflows/ci-gate.yml")

echo "base: $(git -C "$ROOT" rev-parse "$BASE")"
printf '\n%-58s %8s %8s\n' "billed REST requests per gate job" before after
row() { # <label> <before> <after>
  printf '%-58s %8s %8s\n' "$1" "$2" "$3"
  (( $3 <= $2 )) || { echo "  FAIL after bills more than before: $1"; FAIL=1; }
}
row "suite files (workflow fetch step; git route = 0, as on main)" "$old_fetch" "$new_fetch"
for s in "settled, 4 runs on the head:." "a required run still active:$ACTIVE" "settled, 22 workflows on the head (one job each):$MANY_RUNS" "settled, 348 runs on the head (main-head case):$BUSY"; do
  label=${s%%:*}; jqf=${s#*:}; jobsf=.; [[ $label == *22\ workflows* ]] && jobsf=$MANY_JOBS
  scenario "$jqf" "$jobsf"; b=$(billed before); scenario "$jqf" "$jobsf"; a=$(billed after)
  [[ ${b%%:*} == "${a%%:*}" ]] || { echo "  FAIL exit codes differ for '$label': before ${b%%:*}, after ${a%%:*}"; FAIL=1; }
  # The verdict lines of both sides must exist and be the same (waits of "Ns" aside): an empty
  # match on both sides would otherwise compare equal and pass.
  vb=$(grep -E 'state=|CI/gate = |::error::' "$WORK/before.out" | sed 's/[0-9]\+s//g')
  va=$(grep -E 'state=|CI/gate = |::error::' "$WORK/after.out" | sed 's/[0-9]\+s//g')
  [[ -n $vb && -n $va ]] || { echo "  FAIL no verdict line found for '$label' (before: ${#vb} bytes, after: ${#va} bytes)"; FAIL=1; }
  [[ $vb == "$va" ]] || { echo "  FAIL verdict output differs for '$label'"; diff <(echo "$vb") <(echo "$va") | head -6; FAIL=1; }
  row "whole job (before: publisher + tamper step): $label" "${b#*:}" "${a#*:}"
  [[ -z ${BENCH_VERBOSE:-} ]] || { echo "    before:"; sed "s/^/      /" "$WORK/before.out" | grep -E "state|CI/gate" | head -3; echo "    after:"; sed "s/^/      /" "$WORK/after.out" | grep -E "state|CI/gate" | head -3; awk "{print \"      \" \$1, \$2, \$NF}" "$WORK/bill"; }
done
echo
((FAIL == 0)) && echo "ci-gate-api-budget: after <= before in every scenario" || echo "ci-gate-api-budget: FAILED"
((FAIL == 0))
