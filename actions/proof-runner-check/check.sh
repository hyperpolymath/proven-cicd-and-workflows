#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
#
# proof-runner-check — run the proof projects actually in the tree.
#
# Same pass-on-absence defect as the old custom-tools-check: the inline
# version had its only tool invocation commented out
# (`# idris2 --typecheck *.ipkg || exit 1`) and printed "All detected
# proofs executed successfully." whether or not anything — or any
# proof tool — existed.
#
# Contract:
#   0  no proof project in the tree (not applicable, said so with
#      ::notice:: — never "executed successfully"), OR every detected
#      project's tool was on PATH, ran, and exited 0
#   1  a proof tool ran and failed (unproved / ill-typed project)
#   2  a proof project is present but its tool is not on PATH —
#      NO CHECK WAS PERFORMED (status=not_run). Never a pass.
#
# Supported manifests: *.ipkg, lakefile.lean/toml, *.agda-lib, _CoqProject,
# and Isabelle ROOT. Callers provision the compiler for each detected project.

set -uo pipefail

emit_status() {
  [ -n "${GITHUB_OUTPUT:-}" ] && echo "status=$1" >> "$GITHUB_OUTPUT"
  echo "proof-runner-check status=$1"
}

dir="${PROOF_RUNNER_WORKDIR:-.}"
cd "$dir" || { emit_status not_run; echo "::error::proof-runner-check: cannot enter $dir — NO CHECK WAS PERFORMED (status=not_run)." >&2; exit 2; }

# projects[i] is built by tools[i] from rundirs[i]: `lake build` resolves
# the package from its working directory, so a Lean project below the
# scan root must be built in its own directory (and must be FOUND there
# first — root-only discovery reported monorepos not_applicable without
# ever invoking Lake). `.lake` is pruned: it holds dependency copies,
# not workspace projects, and building each as a project would multiply
# the work and can fail on dependency default targets.
declare -a projects=() tools=() rundirs=()
discovery_error() {
  emit_status not_run
  echo "::error::proof project discovery did not complete — NO CHECK WAS PERFORMED." >&2
  exit 2
}
scratch=$(mktemp -d) || discovery_error
trap 'rm -rf -- "$scratch"' EXIT
find . \( -name .git -o -name .lake \) -prune -o -type f \
  \( -name '*.ipkg' -o -name lakefile.lean -o -name lakefile.toml -o -name '*.agda-lib' \
     -o -name _CoqProject -o -name ROOT \) -print0 > "$scratch/projects" || discovery_error
while IFS= read -rd '' project; do
  case "${project##*/}" in
    *.ipkg) tool=idris2 ;;
    lakefile.*) tool=lake ;;
    *.agda-lib) tool=agda ;;
    _CoqProject) tool=coq_makefile; command -v rocq >/dev/null && tool=rocq ;;
    ROOT) tool=isabelle ;;
    *) discovery_error ;;
  esac
  projects+=("$project"); tools+=("$tool"); rundirs+=("${project%/*}")
done < "$scratch/projects"

if [ "${#projects[@]}" -eq 0 ]; then
  emit_status not_applicable
  echo "::notice::proof-runner-check: no proof toolchain detected (no project manifest found) — not applicable, no proofs were executed."
  exit 0
fi

missing=()
for t in "${tools[@]}"; do
  if [[ $t == rocq || $t == coq_makefile ]]; then command -v make >/dev/null || missing+=("make"); fi
  command -v "$t" >/dev/null 2>&1 || missing+=("$t (for its proof project)")
done
if [ "${#missing[@]}" -gt 0 ]; then
  emit_status not_run
  echo "::error::proof-runner-check: proof project(s) present (${projects[*]}) but not on PATH: ${missing[*]} — NO CHECK WAS PERFORMED (status=not_run). Install the toolchain before this step, or do not call this gate." >&2
  exit 2
fi

check_agda() (
  local project_dir=$1
  cd "$project_dir" || exit 1
  # Let Agda interpret the library's include roots and dependencies. Tests
  # outside those roots may deliberately contain uninhabited propositions.
  rc=0; agda --safe --ignore-interfaces -v 1 --build-library > "$scratch/agda.log" 2>&1 || rc=$?
  cat "$scratch/agda.log"
  [[ $rc == 0 ]] && grep -q '^Checking ' "$scratch/agda.log" ||
    { echo 'Agda did not successfully check a library module' >&2; exit 1; }
)
check_coq() (
  local project_dir=$1 compiler=$2
  cd "$project_dir" || exit 1
  # coq_makefile requires its output in the current directory. Never
  # overwrite a project makefile, even when users build concurrently.
  mf=$(mktemp .proof-runner.XXXXXXXX) || exit 1
  trap 'rm -f -- "$mf" "$mf.conf" ".$mf.d"' EXIT
  local generator=(coq_makefile)
  [[ $compiler != rocq ]] || generator=(rocq makefile)
  "${generator[@]}" -f _CoqProject -o "$mf" || exit 1
  sources=$("${generator[@]}" -sources-of -f _CoqProject) || exit 1
  grep -Eq '\.v([[:space:]]|$)' <<<"$sources" ||
    { echo 'Coq project contains no declared .v targets' >&2; exit 1; }
  make -B -f "$mf" all
)
check_isabelle() (
  local project_dir=$1
  cd "$project_dir" || exit 1
  isabelle sessions -D . > "$scratch/isabelle-sessions" || exit 1
  [[ -s $scratch/isabelle-sessions ]] ||
    { echo 'Isabelle found no sessions declared for this project' >&2; exit 1; }
  isabelle build -c -D .
)
fail=0
for i in "${!projects[@]}"; do
  case "${tools[$i]}" in
    idris2)
      echo "Running: idris2 --typecheck ${projects[$i]}"
      idris2 --typecheck "${projects[$i]}" \
        || { rc=$?; echo "::error::proof-runner-check: idris2 exited $rc on ${projects[$i]}."; fail=1; } ;;
    agda) check_agda "${rundirs[$i]}" || fail=1 ;;
    rocq|coq_makefile) check_coq "${rundirs[$i]}" "${tools[$i]}" || fail=1 ;;
    isabelle) check_isabelle "${rundirs[$i]}" || fail=1 ;;
    lake)
      echo "Running: (cd ${rundirs[$i]} && lake build)"
      (cd "${rundirs[$i]}" && lake build) \
        || { rc=$?; echo "::error::proof-runner-check: 'lake build' exited $rc in ${rundirs[$i]}."; fail=1; } ;;
  esac
done

if [ "$fail" -eq 1 ]; then
  emit_status failed
  exit 1
fi

emit_status passed
echo "Proof runner passed (${#projects[@]} proof project(s) actually executed and exited 0)."
