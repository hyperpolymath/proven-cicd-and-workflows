#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# Exercise the shipped input guard and dispatch block, including queue refusals.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
yq -r '.jobs.gate.steps[0].run' "$root/.github/workflows/ci-gate.yml" > "$work/guard.sh"
yq -r '.jobs.gate.steps[] | select(.id == "publish") | .run' "$root/.github/workflows/ci-gate.yml" > "$work/publish.sh"
yq -r '.jobs.gate.steps[] | select(.name == "Publish a failure status when no verdict could be produced") | .run' "$root/.github/workflows/ci-gate.yml" > "$work/failure.sh"
export HEAD_SHA=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa EVENT_SHA=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
export QUEUE_ACTION=checks_requested EVENT_NAME=merge_group QUEUE_HEAD_REF=refs/heads/gh-readonly-queue/main/pr-19-deadbeef
export QUEUE_BASE_REF=refs/heads/main DEFAULT_BRANCH=main REPO=example/repo CONTEXT='CI / gate'
export TIMEOUT_MINUTES=180 WAIT_MINUTES=1 POLL_SECONDS=20 QUIET_SECONDS=0
pass=0
allows() { env "$@" bash "$work/guard.sh" > "$work/out" 2>&1 || { cat "$work/out"; exit 1; }; pass=$((pass+1)); }
refuses() { if env "$@" bash "$work/guard.sh" > "$work/out" 2>&1; then echo "accepted invalid queue identity: $*"; exit 1; fi; pass=$((pass+1)); }
allows
allows EVENT_NAME=pull_request
allows EVENT_NAME=workflow_run
allows EVENT_NAME=workflow_dispatch
refuses EVENT_NAME=push
refuses QUEUE_ACTION=destroyed
refuses HEAD_SHA=bad
refuses EVENT_SHA=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
refuses QUEUE_HEAD_REF=refs/heads/main
refuses QUEUE_BASE_REF=refs/heads/develop
refuses DEFAULT_BRANCH=
refuses WAIT_MINUTES=51
mkdir -p "$work/suite/scripts"
printf '#!/bin/bash\nprintf 1\n' > "$work/suite/scripts/ci-gate-handoff.sh"
cat > "$work/suite/scripts/ci-gate-publish.sh" <<'PUBLISH'
[[ $HEAD_SHA == aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa && $WAIT_SECONDS == 60 && $HANDOFF == 0 ]] || exit 1
printf 'queue publisher reached\n'
PUBLISH
printf '#!/bin/bash\nexit 99\n' > "$work/suite/scripts/ci-gate-sweep.sh"
export suite="$work/suite" RUNNER_TEMP="$work" CALLER_REF=example/repo/.github/workflows/ci-gate.yml@refs/heads/main
bash "$work/publish.sh" > "$work/published"
grep -qx 'queue publisher reached' "$work/published"
export CI_GATE_STATUS_LIB="$work/api.sh" QUEUE_STATUS_WRITES="$work/writes"
printf 'post_status() { printf "%%s\\n" "$*" >> "$QUEUE_STATUS_WRITES"; }\n' > "$CI_GATE_STATUS_LIB"
bash "$work/failure.sh"
grep -q '^failure ' "$QUEUE_STATUS_WRITES"
rm "$QUEUE_STATUS_WRITES"
env EVENT_SHA=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb bash "$work/failure.sh"
env QUEUE_BASE_REF=refs/heads/develop bash "$work/failure.sh"
env QUEUE_ACTION=destroyed bash "$work/failure.sh"
test ! -e "$QUEUE_STATUS_WRITES"
yq -e '(.on.merge_group.types | length) == 1 and .on.merge_group.types[0] == "checks_requested"' "$root/templates/ci-gate-caller.yml" >/dev/null
printf '%s identity controls plus queue dispatch, failure binding and caller trigger passed\n' "$pass"
