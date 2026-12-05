#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# Run the actual bootstrap shells from every reusable; do not reimplement them.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
command -v yq >/dev/null || { echo 'mikefarah yq v4 is required' >&2; exit 2; }
command -v jq >/dev/null || { echo 'jq is required' >&2; exit 2; }
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
mkdir -p "$tmp/at-sha/.github/workflows" "$tmp/.github/workflows" "$tmp/mocks" "$tmp/runner"
sha=0123456789abcdef0123456789abcdef01234567
other_sha=ffffffffffffffffffffffffffffffffffffffff
legacy=hyperpolymath/cicd-suite
canonical=hyperpolymath/proven-cicd
renamed=hyperpolymath/proven-cicd-and-workflows
caller=hyperpolymath/source-control
caller_file=.github/workflows/caller.yml
workflow_sha=89abcdef0123456789abcdef0123456789abcdef
# Reusables that read the caller at the run's commit (github.workflow_sha)
# through the contents API instead of from a checked-out tree.
fetchers=' scorecard-reusable.yml secret-scanner-reusable.yml '

# Contents API stand-in: serves $tmp/at-sha, the caller as it stood at the
# commit that started the run. MOCK_SYMLINK answers as GitHub does for a
# symlink to a file: the target's object, under the target's path.
cat > "$tmp/mocks/gh" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
[[ $# -eq 2 && "$1" == api && "$2" == "repos/$MOCK_REPO/contents/$MOCK_FILE?ref=$MOCK_SHA" ]] || { echo "unexpected gh $*" >&2; exit 99; }
f="$MOCK_ROOT/$MOCK_FILE"
[[ -f "$f" ]] || { echo '{"message":"Not Found"}'; exit 1; }
path=$MOCK_FILE
[[ -z "${MOCK_SYMLINK:-}" ]] || path=.github/workflows/target.yml
jq -n --arg path "$path" --arg c "$(base64 < "$f")" '{type:"file",path:$path,encoding:"base64",content:$c}'
MOCK
chmod +x "$tmp/mocks/gh"

stage_ref() {
    printf 'name: Subject\njobs:\n  scan:\n    uses: %s\n' "$1" > "$tmp/$caller_file"
    cp "$tmp/$caller_file" "$tmp/at-sha/$caller_file"
}
stage_text() {
    printf '%s\n' "$1" > "$tmp/$caller_file"
    cp "$tmp/$caller_file" "$tmp/at-sha/$caller_file"
}
run_case() {
    local want=$1 label=$2 expected_repository=${3:-} run_sha=${RUN_SHA-$workflow_sha} rc=0
    : > "$tmp/outputs"
    (
        cd "$tmp"
        GITHUB_REPOSITORY=$caller GITHUB_WORKFLOW_REF="$caller/$caller_file@refs/pull/42/merge" \
        CALLER_REPO=$caller CALLER_REF="$caller/$caller_file@refs/pull/42/merge" \
        GITHUB_WORKFLOW_SHA=$run_sha CALLER_SHA=$run_sha RUNNER_TEMP="$tmp/runner" GH_TOKEN=unused \
        PATH="$tmp/mocks:$PATH" MOCK_ROOT="$tmp/at-sha" MOCK_REPO=$caller MOCK_FILE=$caller_file MOCK_SHA=$run_sha \
        GITHUB_OUTPUT="$tmp/outputs" SUITE_WORKFLOW=$workflow bash "$tmp/resolve.sh"
    ) > "$tmp/log" 2>&1 || rc=$?
    [[ "$rc" == "$want" ]] || { cat "$tmp/log"; echo "FAIL $workflow/$job $label: wanted $want, got $rc"; exit 1; }
    if [[ "$want" == 0 ]]; then
        grep -Fxq "repository=$expected_repository" "$tmp/outputs"
        grep -Fxq "sha=$sha" "$tmp/outputs"
        [[ $(wc -l < "$tmp/outputs") -eq 2 ]]
    else
        [[ ! -s "$tmp/outputs" ]] || { echo 'Rejected source emitted checkout outputs'; exit 1; }
    fi
}

resolved=0
for workflow in rust-ci.yml creusot-gate.yml spark-gate.yml kanren-gate.yml agda-gate.yml rocq-gate.yml lean-axioms-gate.yml tla-gate.yml secret-scanner-reusable.yml scorecard-reusable.yml; do
    yq -o=json '.' "$root/.github/workflows/$workflow" > "$tmp/workflow.json"
    mapfile -t jobs < <(jq -r '.jobs | to_entries[] | select(any(.value.steps[]?; .id == "suite")) | .key' "$tmp/workflow.json")
    [[ "${#jobs[@]}" -gt 0 ]] || { echo "$workflow has no checked resolver"; exit 1; }
    for job in "${jobs[@]}"; do
        jq -r --arg job "$job" '.jobs[$job].steps[] | select(.id == "suite") | .run' "$tmp/workflow.json" > "$tmp/resolve.sh"
        bash -n "$tmp/resolve.sh"
        # The chosen coordinate and SHA must reach the implementation checkout.
        jq -e --arg job "$job" '
          [.jobs[$job].steps[] | select(.with.path == ".cicd-suite" or .with.path == "suite")] |
          length == 1 and all(.[];
            .with.repository == "${{ steps.suite.outputs.repository }}" and
            .with.ref == "${{ steps.suite.outputs.sha }}" and
            .with["persist-credentials"] == false)
        ' "$tmp/workflow.json" >/dev/null

        for repository in "$legacy" "$canonical" "$renamed"; do
            ref="$repository/.github/workflows/$workflow@$sha"
            stage_ref "$ref"
            run_case 0 'admitted coordinate' "$repository"
            stage_ref "'$ref'"
            run_case 0 'quoted YAML reference' "$repository"
            for invalid in main "$sha-extra" "${sha}0" "$sha@$sha"; do
                stage_ref "$repository/.github/workflows/$workflow@$invalid"
                run_case 2 'nonexact SHA refused'
            done
        done

        stage_ref "untrusted/proven-cicd/.github/workflows/$workflow@$sha"
        run_case 2 'unadmitted owner refused'
        stage_ref "$canonical/.github/workflows/unrelated.yml@$sha"
        run_case 2 'wrong workflow refused'
        stage_text "# uses: $canonical/.github/workflows/$workflow@$sha
jobs:
  scan:
    runs-on: ubuntu-24.04
    steps:
      - run: echo no-reusable"
        run_case 2 'comment is not a workflow call'
        stage_text 'jobs: [unclosed'
        run_case 2 'invalid YAML refused'
        rm "$tmp/$caller_file" "$tmp/at-sha/$caller_file"
        run_case 2 'absent caller refused'

        if [[ "$fetchers" == *" $workflow "* ]]; then
            grep -Fq 'contents/' "$tmp/resolve.sh" || { echo "$workflow/$job does not read the caller at the run's commit"; exit 1; }
            # Diverged PR: the base moved the pin after the branch forked. The
            # run's commit holds the new pin; the checked-out tree the old one.
            ref="$canonical/.github/workflows/$workflow@$sha"
            stage_ref "$ref"
            stale="$canonical/.github/workflows/$workflow@$other_sha"
            printf 'jobs:\n  scan:\n    uses: %s\n' "$stale" > "$tmp/$caller_file"
            mkdir -p "$tmp/subject/.github/workflows"
            cp "$tmp/$caller_file" "$tmp/subject/$caller_file"
            run_case 0 'pin at the run commit wins over a diverged checkout' "$canonical"
            rm "$tmp/at-sha/$caller_file"
            run_case 2 'caller only in the checkout, not at the run commit, refused'
            stage_ref "$ref"
            MOCK_SYMLINK=1 run_case 2 'symlinked caller refused'
            RUN_SHA=main run_case 2 'run commit that is not a full SHA refused'
            RUN_SHA='' run_case 2 'missing run commit refused'
        fi

        if [[ "$workflow" != secret-scanner-reusable.yml ]]; then
            stage_text "jobs:
  first:
    uses: $legacy/.github/workflows/$workflow@$sha
  second:
    uses: $canonical/.github/workflows/$workflow@$sha"
            run_case 2 'same SHA under ambiguous coordinates refused'
            stage_text "jobs:
  first:
    uses: $legacy/.github/workflows/$workflow@$sha
  second:
    uses: $legacy/.github/workflows/$workflow@$other_sha"
            run_case 2 'multiple SHAs refused'
            stage_text "jobs:
  first:
    uses: $legacy/.github/workflows/$workflow@$sha
  second:
    uses: $legacy/.github/workflows/$workflow@main"
            run_case 2 'floating second call cannot hide beside a valid pin'
            for invalid in \
                "untrusted/proven-cicd/.github/workflows/$workflow@$sha" \
                "$canonical/.github/workflows/$workflow" \
                "$canonical/.github/workflows/${workflow}-extra@$sha"; do
                stage_text "jobs:
  first:
    uses: $canonical/.github/workflows/$workflow@$sha
  second:
    uses: $invalid"
                run_case 2 'unexpected relevant source cannot hide beside a valid pin'
            done
            stage_text "jobs:
  first:
    uses: $canonical/.github/workflows/$workflow@$sha
  governance:
    uses: metadatastician/standards/.github/workflows/governance.yml@$sha"
            run_case 0 'unrelated reusable job does not select this gate source' "$canonical"
            stage_text "jobs:
  first:
    uses: $canonical/.github/workflows/$workflow@$sha
  second:
    uses: $canonical/.github/workflows/$workflow@$sha"
            run_case 0 'identical direct calls share one source' "$canonical"
        fi
        resolved=$((resolved + 1))
        echo "ok: $workflow/$job accepts both names and refuses untrusted source selections"
    done
done
[[ "$resolved" -eq 22 ]] || { echo "Expected all 22 bootstrap sites, got $resolved"; exit 1; }

# SHA checking remains mandatory after the selected repository is checked out.
checkout="$tmp/checkout"
git init -q "$checkout"
for gate in rust-ci-check creusot-check spark-check kanren-check agda-check rocq-check lean-axioms-check tla-check; do
    mkdir -p "$checkout/actions/$gate"
    printf '#!/usr/bin/env bash\n' > "$checkout/actions/$gate/check.sh"
done
git -C "$checkout" add actions
git -C "$checkout" -c user.name='CI control' -c user.email='ci-control@example.invalid' commit -qm 'source checkout fixture'
actual=$(git -C "$checkout" rev-parse HEAD)
for repository in "$legacy" "$canonical" "$renamed"; do
    EXPECTED=$actual EXPECTED_REPOSITORY=$repository SUITE_DIR=$checkout \
        bash "$root/scripts/verify-suite-checkout.sh" >/dev/null
done
for repository in untrusted/proven-cicd ''; do
    rc=0
    EXPECTED=$actual EXPECTED_REPOSITORY=$repository SUITE_DIR=$checkout \
        bash "$root/scripts/verify-suite-checkout.sh" > "$tmp/log" 2>&1 || rc=$?
    [[ "$rc" -eq 2 ]] || { echo 'Unadmitted checkout source was accepted'; exit 1; }
done
rc=0
EXPECTED=$other_sha EXPECTED_REPOSITORY=$canonical SUITE_DIR=$checkout \
    bash "$root/scripts/verify-suite-checkout.sh" > "$tmp/log" 2>&1 || rc=$?
[[ "$rc" -eq 2 ]] || { echo 'Mismatched checkout SHA was accepted'; exit 1; }
echo 'ok: checkout source admission and exact SHA verification remain enforcing'

# Exercise the real corpus-plan block as well: only an absent field retains
# the legacy default. Explicit null/false/empty values must not silently select it.
plan="$tmp/canary-plan"
mkdir -p "$plan/scripts" "$plan/config/gitleaks" "$plan/mocks"
cp "$root/scripts/verify-published-scanner-pin.sh" "$plan/scripts/"
yq -r '.jobs.plan.steps[] | select(.id == "plan") | .run' \
  "$root/.github/workflows/secret-scanner-consumer-canaries.yml" > "$plan/plan.sh"
[[ -s "$plan/plan.sh" ]] || exit 2
cat > "$plan/mocks/gh" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "$PLAN_PROBE_LOG"
[[ "$1" == api && "$2" == "repos/$PLAN_EXPECTED_REPOSITORY/compare/$PLAN_EXPECTED_SHA...main" && "$3" == --jq && "$4" == .status ]] || exit 99
echo identical
MOCK
chmod +x "$plan/mocks/gh"
for selected in "$legacy" "$canonical" "$renamed" __omitted__ __null__ __false__ '' untrusted/proven-cicd hyperpolymath/proven-cicd-extra; do
    jq -n --arg repository "$selected" --arg sha "$sha" '
      {schema_version:1,suite_sha:$sha,subjects:[{repository:"hyperpolymath/source-control",sha:$sha}]} |
      if $repository == "__omitted__" then .
      elif $repository == "__null__" then .suite_repository = null
      elif $repository == "__false__" then .suite_repository = false
      else .suite_repository = $repository end
    ' > "$plan/config/gitleaks/consumer-canaries.json"
    expected_repository=$selected
    [[ "$selected" != __omitted__ ]] || expected_repository=$legacy
    : > "$plan/probes"
    : > "$plan/outputs"
    rc=0
    (cd "$plan" && PATH="$plan/mocks:$PATH" PIN_GIT_BASE="$plan/no-such-source" PLAN_PROBE_LOG="$plan/probes" \
      PLAN_EXPECTED_REPOSITORY=$expected_repository PLAN_EXPECTED_SHA=$sha \
      GITHUB_OUTPUT="$plan/outputs" bash plan.sh) > "$tmp/log" 2>&1 || rc=$?
    case "$selected" in
      "$legacy"|"$canonical"|"$renamed"|__omitted__)
        [[ "$rc" -eq 0 && -s "$plan/probes" ]]
        grep -Fxq "suite_repository=$expected_repository" "$plan/outputs"
        grep -Fxq "suite_sha=$sha" "$plan/outputs"
        ;;
      *) [[ "$rc" -eq 1 && ! -s "$plan/probes" && ! -s "$plan/outputs" ]] ;;
    esac
done
echo 'ok: corpus planning admits both exact sources and defaults only an absent repository field'
