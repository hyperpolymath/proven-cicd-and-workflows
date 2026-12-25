#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
#
# test.sh: the Scorecard checks must be able to FAIL. Covers the caller
# permission check (0/1/2), the vendored helper's provenance, the reconciler
# with a fake `gh`, and the reusable's no-foreign-source rules. No network.
set -uo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../.." && pwd)"
PASS=0; FAIL=0
ok()  { printf '  ok   %s\n' "$1"; PASS=$((PASS+1)); }
bad() { printf '  FAIL %s\n' "$1"; FAIL=$((FAIL+1)); }

for tool in yq jq ruby sha256sum; do
  command -v "$tool" >/dev/null || { echo "$tool is required"; exit 2; }
done

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
SHA=0123456789abcdef0123456789abcdef01234567
USES="hyperpolymath/proven-cicd-and-workflows/.github/workflows/scorecard-reusable.yml@$SHA"

# expect NAME CODE FILE: run permissions.sh under the composite-step shell.
expect() {
  local name=$1 want=$2 file=$3 rc=0
  bash --noprofile --norc -e -o pipefail "$here/permissions.sh" "$file" >"$WORK/out" 2>&1 || rc=$?
  if [[ $rc == "$want" ]]; then ok "$name (exit $rc)"; else bad "$name: want $want, got $rc"; cat "$WORK/out"; fi
}
caller() { # caller NAME WORKFLOW_PERMS JOB_PERMS [USES]
  local f="$WORK/$1.yml"
  { echo 'name: t'; echo 'on: workflow_dispatch'
    [[ -n "$2" ]] && printf '%s\n' "$2"
    echo 'jobs:'; echo '  scorecard:'; echo "    uses: ${4:-$USES}"
    [[ -n "$3" ]] && printf '%s\n' "$3"
  } > "$f"
  printf '%s' "$f"
}
ALL4='    permissions:
      actions: read
      contents: read
      security-events: write
      id-token: write'
TOP4='permissions:
  actions: read
  contents: read
  security-events: write
  id-token: write'

echo "permissions.sh"
sed "s/__CICD_SUITE_SHA__/$SHA/" "$root/templates/scorecard-caller.yml" > "$WORK/template.yml"
expect 'shipped template passes' 0 "$WORK/template.yml"
expect 'job grants all four' 0 "$(caller all4 '' "$ALL4")"
expect 'workflow-level only, all four' 0 "$(caller top4 "$TOP4" '')"
expect 'job write-all' 0 "$(caller wall '' '    permissions: write-all')"
expect 'actions: write satisfies read' 0 "$(caller awrite '' "${ALL4/actions: read/actions: write}")"
expect 'job lacks id-token' 1 "$(caller noid '' "${ALL4/      id-token: write/}")"
expect 'job lacks actions (the usual omission)' 1 "$(caller noact '' "${ALL4/      actions: read/}")"
expect 'security-events read only' 1 "$(caller secread '' "${ALL4/security-events: write/security-events: read}")"
expect 'job block replaces a complete workflow block' 1 "$(caller replace "$TOP4" '    permissions:
      contents: read')"
expect 'job read-all' 1 "$(caller rall '' '    permissions: read-all')"
expect 'no permissions anywhere' 1 "$(caller none '' '')"
expect 'no Scorecard job' 2 "$(caller other '' "$ALL4" "hyperpolymath/proven-cicd-and-workflows/.github/workflows/rust-ci.yml@$SHA")"
expect 'foreign owner is not counted' 2 "$(caller foreign '' "$ALL4" "metadatastician/standards/.github/workflows/scorecard-reusable.yml@$SHA")"
expect 'missing file' 2 "$WORK/absent.yml"
printf 'jobs: [unclosed\n' > "$WORK/broken.yml"
expect 'unparseable file' 2 "$WORK/broken.yml"

echo "provenance"
rows=0
while IFS=$'\t' read -r path _repo commit _src sum; do
  [[ -z "$path" || "$path" == \#* ]] && continue
  rows=$((rows+1))
  [[ "$commit" =~ ^[0-9a-f]{40}$ ]] || bad "$path: source commit is not a full SHA"
  got=$(sha256sum "$here/$path" | cut -d' ' -f1)
  if [[ "$got" == "$sum" ]]; then ok "$path matches its recorded hash"; else bad "$path drifted from PROVENANCE.tsv"; fi
done < "$here/PROVENANCE.tsv"
[[ $rows -ge 1 ]] || bad 'PROVENANCE.tsv lists no files'
drift="$WORK/drift.rb"; cp "$here/reconcile-scorecard-actions-lock.rb" "$drift"; echo '# edit' >> "$drift"
[[ $(sha256sum "$drift" | cut -d' ' -f1) != $(awk -F'\t' '$1=="reconcile-scorecard-actions-lock.rb"{print $5}' "$here/PROVENANCE.tsv") ]] \
  && ok 'a one-line edit changes the hash (drift is detectable)' || bad 'drift not detectable'

echo "reconcile (fake gh)"
R="$WORK/repo"; mkdir -p "$R/.github/workflows" "$WORK/bin"
cat > "$R/.github/workflows/ci.yml" <<'YML'
name: ci
on: push
jobs:
  a:
    runs-on: ubuntu-24.04
    steps:
      - uses: actions/checkout@v7.0.1
YML
printf 'version: v0.0.2\nworkflows: {}\ndependencies: {}\n' > "$R/.github/workflows/actions.lock"
cat > "$WORK/in.sarif" <<'JSON'
{"version":"2.1.0","runs":[{"tool":{"driver":{"name":"Scorecard"}},"results":[
 {"ruleId":"PinnedDependenciesID","message":{"text":"score is 0: GitHub-owned GitHubAction not pinned by hash\nClick Remediation"},
  "locations":[{"physicalLocation":{"artifactLocation":{"uri":".github/workflows/ci.yml"},"region":{"startLine":7}}}]},
 {"ruleId":"TokenPermissionsID","message":{"text":"score is 0: other"},
  "locations":[{"physicalLocation":{"artifactLocation":{"uri":".github/workflows/ci.yml"},"region":{"startLine":1}}}]}]}]}
JSON
fake_gh() { printf '#!/bin/sh\necho %s\nexit %s\n' "'$1'" "$2" > "$WORK/bin/gh"; chmod +x "$WORK/bin/gh"; }
reconcile() { # reconcile WANT NAME KEPT
  local rc=0
  PATH="$WORK/bin:$PATH" ruby "$here/reconcile-scorecard-actions-lock.rb" "$WORK/in.sarif" "$WORK/out.sarif" "$WORK/audit.json" "$R" \
    >"$WORK/out" 2>&1 || rc=$?
  if [[ $rc != "$1" ]]; then bad "$2: want $1, got $rc"; cat "$WORK/out"; return; fi
  if [[ -n "${3:-}" ]]; then
    local n; n=$(jq '.runs[0].results | length' "$WORK/out.sarif")
    [[ $n == "$3" ]] && ok "$2 (exit $rc, $n kept)" || bad "$2: kept $n, want $3"
  else ok "$2 (exit $rc)"; fi
}
fake_gh '{"valid":true,"findings":[]}' 0
reconcile 0 'verified workflow: pin finding removed, others kept' 1
fake_gh '{"valid":false,"findings":[{"category":"missing"}]}' 1
reconcile 3 'unverified workflow keeps its findings and fails' 2
fake_gh 'not json' 0
reconcile 3 'verifier garbage is a failure, not a pass' 2
echo '{"version":"2.0.0","runs":[]}' > "$WORK/in.sarif"
reconcile 2 'malformed SARIF writes nothing'

echo "reusable rules"
wf="$root/.github/workflows/scorecard-reusable.yml"
# foreign FILE: print every uses:/repository: value that names metadatastician.
# A yq failure is a failure (exit 2), never an empty, passing answer.
foreign() {
  local refs
  refs=$(yq -r '[.. | select(tag == "!!map") | (.uses, .repository) | select(. != null)] | .[]' "$1") || return 2
  grep metadatastician <<< "$refs" || true
}
printf 'jobs:\n  a:\n    steps:\n      - uses: actions/checkout@x\n        with:\n          repository: metadatastician/standards\n' > "$WORK/mutant.yml"
[[ -n $(foreign "$WORK/mutant.yml") ]] && ok 'rule catches a metadatastician checkout (mutant)' || bad 'rule missed the mutant'
if out=$(foreign "$wf") && [[ -z "$out" ]]; then ok 'no metadatastician uses: or repository:'; else bad "reusable references: $out"; fi
grep -q 'job.workflow_sha' "$wf" && bad 'reusable uses job.workflow_sha' || ok 'no job.workflow_sha'
pins=$(yq -r '[.. | select(tag == "!!map") | .uses | select(. != null)] | .[]' "$wf") || pins='unreadable@x'
[[ -n "$pins" ]] || bad 'no uses: found (rule would pass vacuously)'
bad_pins=$(grep -Ev '@[0-9a-f]{40}$' <<< "$pins" || true)
[[ -z "$bad_pins" ]] && ok 'every action pinned by full SHA' || bad "unpinned: $bad_pins"
[[ $(yq -r '.jobs.scorecard.name + "|" + .jobs."pull-request".name' "$wf") == 'Run Scorecard|Run Scorecard PR' ]] \
  && ok 'context names unchanged' || bad 'context names changed'

echo "suite checkout (the reusable's own blocks, run offline)"
# block JOB STEP: the run: text of that step, or exit 2 when it is missing.
block() { yq -er ".jobs.\"$1\".steps[] | select(.name == \"$2\") | .run" "$wf"; }
step_verify='Refuse helpers from an unverified suite commit'
step_select='Select SARIF to upload'
for s in "$step_verify" "$step_select"; do
  [[ "$(block scorecard "$s")" == "$(block pull-request "$s")" ]] && [[ -n "$(block scorecard "$s")" ]] \
    && ok "both jobs run the same '$s' block" || bad "jobs differ or lack '$s'"
done
sparse=$(yq -r '.jobs[].steps[] | select(.with.path == ".cicd-suite") | .with."sparse-checkout"' "$wf" | sed '/^$/d' | sort -u)
[[ "$sparse" == 'actions/scorecard-check' ]] && ok 'sparse checkout fetches only actions/scorecard-check' \
  || bad "sparse checkout is: $sparse"
yq -r '.jobs[].steps[] | .run // ""' "$wf" | grep -q 'verify-suite-checkout' && bad 'reusable still calls verify-suite-checkout.sh (needs files it omits)' \
  || ok 'no shared verifier that demands the language-gate scripts'

# A suite fixture shaped like the sparse checkout: only actions/scorecard-check.
suite_fixture() {
  rm -rf "$WORK/ws"; mkdir -p "$WORK/ws/.cicd-suite/actions/scorecard-check"
  cp "$here/reconcile-scorecard-actions-lock.rb" "$WORK/ws/.cicd-suite/actions/scorecard-check/"
  git -C "$WORK/ws/.cicd-suite" init -q
  git -C "$WORK/ws/.cicd-suite" -c user.name=t -c user.email=t@t -c commit.gpgsign=false add -A
  git -C "$WORK/ws/.cicd-suite" -c user.name=t -c user.email=t@t -c commit.gpgsign=false commit -qm fixture
  git -C "$WORK/ws/.cicd-suite" rev-parse HEAD
}
verify_run() { # verify_run WANT NAME EXPECTED
  local rc=0
  (cd "$WORK/ws" && EXPECTED=$3 bash --noprofile --norc -e -o pipefail -c "$(block scorecard "$step_verify")") >"$WORK/out" 2>&1 || rc=$?
  if [[ $rc == "$1" ]]; then ok "verify: $2 (exit $rc)"; else bad "verify: $2: want $1, got $rc"; cat "$WORK/out"; fi
}
head_sha=$(suite_fixture)
verify_run 0 'the sparse layout at the pinned commit passes' "$head_sha"
verify_run 2 'another commit is refused' "$SHA"
verify_run 2 'a short pin is refused' "${head_sha:0:12}"
verify_run 2 'an empty pin is refused' ''
rm "$WORK/ws/.cicd-suite/actions/scorecard-check/reconcile-scorecard-actions-lock.rb"
git -C "$WORK/ws/.cicd-suite" -c user.name=t -c user.email=t@t -c commit.gpgsign=false commit -qam drop
verify_run 2 'a commit without the reconciler is refused (mutant)' "$(git -C "$WORK/ws/.cicd-suite" rev-parse HEAD)"

echo "SARIF selection (the reusable's own block, run offline)"
select_run() { # select_run NAME WANT_RC WANT_FILE RC [raw] [reconciled] [stale]
  local name=$1 want_rc=$2 want_file=$3 rc_in=$4 rc=0 got
  rm -rf "$WORK/sel" && mkdir -p "$WORK/sel/ws" "$WORK/sel/tmp/scorecard"
  [[ ${5:-} == raw ]] && echo '{"runs":[]}' > "$WORK/sel/ws/results.sarif"
  [[ ${6:-} == reconciled ]] && echo '{"runs":[]}' > "$WORK/sel/tmp/scorecard/results.reconciled.sarif"
  [[ ${7:-} == stale ]] && echo '{"stale":true}' > "$WORK/sel/ws/results.reconciled.sarif"
  : > "$WORK/sel/out"
  (cd "$WORK/sel/ws" && RC=$rc_in RECONCILED_FILE="$WORK/sel/tmp/scorecard/results.reconciled.sarif" \
    GITHUB_OUTPUT="$WORK/sel/out" bash --noprofile --norc -e -o pipefail -c "$(block scorecard "$step_select")") >/dev/null 2>&1 || rc=$?
  got=$(sed -n 's/^file=//p' "$WORK/sel/out"); got=${got#"$WORK/sel/tmp/scorecard/"}
  # A rejected reconciled report must be gone from the artefact path.
  if [[ $got == results.sarif && -e "$WORK/sel/tmp/scorecard/results.reconciled.sarif" ]]; then
    bad "select: $name: rejected reconciled report left at the artefact path"; return
  fi
  if [[ $rc == "$want_rc" && $got == "$want_file" ]]; then ok "select: $name"; else bad "select: $name: want $want_rc/'$want_file', got $rc/'$got'"; fi
}
select_run 'exit 0 with a fresh report takes it' 0 results.reconciled.sarif 0 raw reconciled
select_run 'exit 3 with a fresh report takes it' 0 results.reconciled.sarif 3 raw reconciled
select_run 'exit 2 never takes a report it left behind' 0 results.sarif 2 raw reconciled
select_run 'no reconcile run takes the raw report' 0 results.sarif '' raw
select_run "a reconciled file shipped in the subject is ignored" 0 results.sarif '' raw '' stale
select_run 'no scan result is a failure, not an empty upload' 1 '' 0 '' reconciled

# select gate: only a scan that succeeded in THIS run may feed the upload.
gate() { yq -r ".jobs.\"$1\".steps[] | select(.id == \"select-sarif\") | .if" "$wf"; }
want_np="!cancelled() && steps.scan.outcome == 'success'"
want_pr="!cancelled() && steps.scan.outcome == 'success' && steps.measure.outcome == 'success'"
[[ "$(gate scorecard)" == "$want_np" ]] && ok 'select: non-PR waits for a successful scan' || bad "select: non-PR gate is '$(gate scorecard)'"
[[ "$(gate pull-request)" == "$want_pr" ]] && ok 'select: PR waits for a successful scan and merge' || bad "select: PR gate is '$(gate pull-request)'"
for j in scorecard pull-request; do
  n=$(yq -r ".jobs.\"$j\".steps[] | select(.id == \"scan\") | .uses" "$wf" | grep -c '^ossf/scorecard-action@' || true)
  [[ $n -eq 1 ]] && ok "select: $j has one scan step with id scan" || bad "select: $j has $n scan steps with id scan"
done
[[ $(yq -r '.jobs."pull-request".steps[] | select(.id == "measure") | .name' "$wf") == 'Measure repo-level checks at HEAD' ]] \
  && ok 'select: PR merge step has id measure' || bad 'select: PR merge step lacks id measure'

echo
echo "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
