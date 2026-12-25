#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# Exercise the actual workflow source-selection shell and both call sites.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
workflow=$root/.github/workflows/main-estate-audit.yml
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
cd "$tmp"
mkdir suite subject
git -C suite init -q
git -C suite -c user.name=Fixture -c user.email=test@example.invalid -c commit.gpgsign=false commit -q --allow-empty -m fixture
sha=$(git -C suite rev-parse HEAD)
export GITHUB_OUTPUT=$tmp/outputs RUNNER_TEMP=$tmp
yq '.jobs.governance.steps[] | select(.id=="coordinate") | .run' "$workflow" > select.sh
yq '.jobs.governance.steps[] | select(.id=="suite") | .run' "$workflow" > isolate.sh
export JOB_CONTEXT='{}'
if bash select.sh || [[ -s $GITHUB_OUTPUT ]]; then exit 1; fi
JOB_CONTEXT=$(jq -nc --arg sha "$sha" '{workflow_repository:"fixture/suite",workflow_sha:$sha}')
bash select.sh
grep -Fxq "sha=$sha" "$GITHUB_OUTPUT"
git clone -q suite subject/.estate-suite
cd subject
if EXPECTED_SHA=ffffffffffffffffffffffffffffffffffffffff bash "$tmp/isolate.sh"; then exit 1; fi
EXPECTED_SHA=$sha bash "$tmp/isolate.sh"
[[ ! -e .estate-suite && $(git -C "$RUNNER_TEMP/estate-suite" rev-parse HEAD) == "$sha" ]]
for job in governance languages; do
  JOB=$job yq -e '.jobs[strenv(JOB)].steps[1].with.ref == "${{ steps.coordinate.outputs.sha }}" and
    .jobs[strenv(JOB)].steps[1].with.repository == "${{ steps.coordinate.outputs.repository }}" and
    .jobs[strenv(JOB)].steps[3].id == "checkout"' "$workflow" >/dev/null
done
echo 'ok - only the defining revision supplies the two gate scripts'
