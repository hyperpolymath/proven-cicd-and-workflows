#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
#
# ci-gate-handoff-audit.sh — which onboarded consumers would the event-driven hand-off be allowed for, and why not?
#
# For every repository with a profiles/ci-gate/<owner>/<repo>.json it runs scripts/ci-gate-handoff.sh in its FACTS=1
# mode against that repository's default branch and prints one TSV row per repository:
#   repository  default_branch  caller  subscribed(workflow_run completed)  swept(schedule)  status_required  check_required  handoff  reason
# Each fact is yes|no|? ; `?` means it could not be read (the repository is not visible to the token, or the API
# refused): read the row as "unknown", never as "no". The token needs read access to each repository and its rules
# (a fine-grained token: Metadata and Contents read). Nothing is written anywhere.
#
# Usage: scripts/ci-gate-handoff-audit.sh [--context CTX] [profiles-dir]      (default CTX 'CI / gate', the template's)
# The suite's own caller (ci-gate-caller.yml) publishes `CI / gate`; its row is audited with that file and context.
set -uo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
ctx='CI / gate'
if [[ ${1:-} == --context ]]; then ctx=${2:?--context needs a value}; shift 2; fi
dir=${1:-$here/profiles/ci-gate}
caller_path=${CALLER_PATH:-.github/workflows/ci-gate.yml}
command -v gh > /dev/null && command -v jq > /dev/null || { echo "ci-gate-handoff-audit: gh and jq are required" >&2; exit 2; }
printf 'repository\tdefault_branch\tcaller\tsubscribed\tswept\tstatus_required\tcheck_required\thandoff\treason\n'
while IFS= read -r f; do
  repo=${f#"$dir"/}; repo=${repo%.json}
  [[ $repo =~ ^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9_.-]+$ ]] || continue
  c=$ctx cp=$caller_path
  # the suite gates itself through its own local caller, publishing `CI / gate` (docs/CI-GATE.adoc, "The suite gates itself")
  if [[ $repo == hyperpolymath/proven-cicd-and-workflows ]]; then cp=.github/workflows/ci-gate-caller.yml; [[ $ctx == 'CI / gate' ]] && c='CI / gate'; fi
  br=$(gh api "repos/$repo" --jq .default_branch 2> /dev/null) || br=''
  if [[ ! $br =~ ^[A-Za-z0-9._/-]+$ ]]; then
    printf '%s\t?\t?\t?\t?\t?\t?\t0\tthe repository or its default branch could not be read with this token\n' "$repo"; continue
  fi
  row=$(FACTS=1 REPO="$repo" DEFAULT_BRANCH="$br" CONTEXT="$c" CALLER_REF="$repo/$cp@refs/heads/$br" bash "$here/scripts/ci-gate-handoff.sh" 2> /dev/null) \
    || row=$'?\t?\t?\t?\t?\t0\tthe hand-off check itself failed'
  printf '%s\t%s\t%s\n' "$repo" "$br" "$row"
done < <(find "$dir" -mindepth 2 -maxdepth 2 -name '*.json' ! -name 'validate*' | sort)
