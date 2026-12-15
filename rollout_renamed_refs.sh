#!/bin/bash
# SPDX-License-Identifier: MPL-2.0
#
# Repoint renamed-repository `uses:` references across the local estate clones.
# GitHub Actions does not follow a repository rename: a caller naming
# hyperpolymath/cicd-suite (now proven-cicd-and-workflows) or
# hyperpolymath/standards (now metadatastician/standards) is rejected at creation
# with 0 jobs. The declared map is config/repo-renames.json; the work is done by
# scripts/renamed-repo-refs.sh, which replaces only owner/repo, keeps the path,
# the @SHA and the rest of the line, and is idempotent.
#
#   rollout_renamed_refs.sh            dry run: list every stale caller (default)
#   rollout_renamed_refs.sh --check    same
#   rollout_renamed_refs.sh --apply    rewrite the files in place, UNCOMMITTED
#   --allow-unadmitted-targets         with --apply: also rewrite targets the estate
#                                      Actions policy is known to refuse (standards)
#
# Files are written, not committed: review and commit per repository. Exit status:
# 0 nothing stale (or everything rewritten), 1 stale references remain (dry run, or
# targets that need a port), 2 usage/environment error.
set -euo pipefail

suite="${CICD_SUITE:-/home/hyperpolymath/developer/hyper-repos/proven-cicd-and-workflows}"
repos="${HYPER_REPOS:-/home/hyperpolymath/developer/hyper-repos}"
mode=check allow=()
for a in "$@"; do
  case "$a" in
    --check) mode=check ;;
    --apply) mode=apply ;;
    --allow-unadmitted-targets) allow=(--allow-unadmitted-targets) ;;
    *) echo "usage: $0 [--check|--apply] [--allow-unadmitted-targets]" >&2; exit 2 ;;
  esac
done
tool="$suite/scripts/renamed-repo-refs.sh"
[ -x "$tool" ] && [ -f "$suite/config/repo-renames.json" ] || {
  echo "rollout_renamed_refs: $tool or the map is missing; set CICD_SUITE to a suite clone." >&2; exit 2; }
[ -d "$repos" ] || { echo "rollout_renamed_refs: HYPER_REPOS=$repos is not a directory." >&2; exit 2; }

suite_real=$(cd "$suite" && pwd -P)
rc=0 stale=0 touched=0
for repo in "$repos"/*; do
  [ -d "$repo/.git" ] || continue
  [ "$(cd "$repo" && pwd -P)" != "$suite_real" ] || continue
  [ -d "$repo/.github" ] || continue
  if out=$("$tool" check --map "$suite/config/repo-renames.json" "$repo/.github" 2>&1); then
    continue
  else
    s=$?
    [ "$s" -eq 1 ] || { echo "== $repo"; echo "$out"; rc=2; continue; }
  fi
  echo "== $repo"; echo "$out"
  stale=$((stale+1))
  if [ "$mode" = apply ]; then
    if "$tool" rewrite --map "$suite/config/repo-renames.json" --suite-clone "$suite" ${allow[@]+"${allow[@]}"} "$repo/.github"; then
      touched=$((touched+1))
    else
      echo "   (some references need a port: not rewritten, see above)"; rc=1
    fi
  fi
done
echo "repositories with stale references: $stale; rewritten: $touched"
[ "$rc" -ne 0 ] && exit "$rc"
[ "$mode" = check ] && [ "$stale" -gt 0 ] && exit 1
exit 0
