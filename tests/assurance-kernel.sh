#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# The positive compilation and the rejected contradictory theorem are
# separate evidence. No compiler means NOT RUN (exit 2), never a pass.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
if ! command -v idris2 >/dev/null 2>&1; then
  echo "assurance-kernel: idris2 missing; NOT RUN" >&2
  exit 2
fi
cd "$root"
idris2 --version
idris2 --build assurance-kernel.ipkg

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
cp -R src "$tmp/src"
cp assurance-kernel.ipkg "$tmp/assurance-kernel.ipkg"
# Baseline the copied tree before injecting the contradiction; a broken copy
# must not masquerade as a valid negative proof observation.
if ! (cd "$tmp" && idris2 --build assurance-kernel.ipkg) >"$tmp/baseline.log" 2>&1; then
  echo "FAIL: isolated baseline did not compile before mutation" >&2
  cat "$tmp/baseline.log" >&2
  exit 1
fi

# Each contradictory theorem is compiled independently against the baseline.
# A stale error from one mutation must not count as rejection of another one.
reject_proof() {
  local theorem="$1" proposition="$2"
  cp "$root/src/Assurance/Verdict.idr" "$tmp/src/Assurance/Verdict.idr"
  printf '\n%s : %s\n%s = Refl\n' "$theorem" "$proposition" "$theorem" \
    >> "$tmp/src/Assurance/Verdict.idr"
  if (cd "$tmp" && idris2 --build assurance-kernel.ipkg) >"$tmp/negative.log" 2>&1; then
    echo "FAIL: Idris2 accepted the contradictory proof $theorem" >&2
    exit 1
  fi
  # A generic failing build is not a negative-control result. Demand both
  # a real Idris2 diagnostic and its attribution to this false theorem.
  if ! grep -Fq "$theorem" "$tmp/negative.log" ||
     ! grep -Eq 'Error|error' "$tmp/negative.log"; then
    echo "FAIL: negative build was not a diagnosed $theorem rejection" >&2
    cat "$tmp/negative.log" >&2
    exit 1
  fi
  echo "ok: real compiler rejected $theorem"
}

reject_proof counterfeitEmptyPass 'decide [] = Passed'
reject_proof counterfeitPendingAdvisoryPass \
  'decide [MkObservation Mandatory Applies CompletedSuccess CurrentRevision AdmissionVerified, MkObservation Advisory Applies NeverStarted CurrentRevision AdmissionVerified] = Passed'
reject_proof counterfeitStaleAdvisoryPass \
  'decide [MkObservation Mandatory Applies CompletedSuccess CurrentRevision AdmissionVerified, MkObservation Advisory Applies CompletedSuccess PreviousRevision AdmissionVerified] = Passed'

# Assurance.Registry: the same two kinds of control for the declared-check judge.
registry=src/Assurance/Registry.idr
restore_sources() {
  cp "$root/src/Assurance/Verdict.idr" "$tmp/src/Assurance/Verdict.idr"
  cp "$root/$registry" "$tmp/$registry"
}

reject_registry_proof() {
  local theorem="$1" proposition="$2"
  restore_sources
  printf '\n%s : %s\n%s = Refl\n' "$theorem" "$proposition" "$theorem" >> "$tmp/$registry"
  if (cd "$tmp" && idris2 --build assurance-kernel.ipkg) >"$tmp/negative.log" 2>&1; then
    echo "FAIL: Idris2 accepted the contradictory proof $theorem" >&2
    exit 1
  fi
  if ! grep -Fq "$theorem" "$tmp/negative.log" || ! grep -Eq 'Error|error' "$tmp/negative.log"; then
    echo "FAIL: negative build was not a diagnosed $theorem rejection" >&2
    cat "$tmp/negative.log" >&2
    exit 1
  fi
  echo "ok: real compiler rejected $theorem"
}

# Weaken one definition; the named theorem must be what no longer checks. A
# weakening that changes nothing is a broken control, not a survived one.
weaken_registry() {
  local label="$1" theorem="$2" script="$3"
  restore_sources
  sed "$script" "$root/$registry" > "$tmp/$registry"
  if cmp -s "$root/$registry" "$tmp/$registry"; then
    echo "FAIL: weakening '$label' did not change the source" >&2
    exit 1
  fi
  if (cd "$tmp" && idris2 --build assurance-kernel.ipkg) >"$tmp/negative.log" 2>&1; then
    echo "FAIL: every proof still checks with '$label'" >&2
    exit 1
  fi
  if ! grep -Fq "$theorem" "$tmp/negative.log"; then
    echo "FAIL: '$label' broke something other than $theorem" >&2
    cat "$tmp/negative.log" >&2
    exit 1
  fi
  echo "ok: '$label' breaks $theorem"
}

reject_registry_proof counterfeitDroppedCheckPass \
  'judge Registry.two [green 0] = Passed'
reject_registry_proof counterfeitEmptyRegistryPass \
  'judge (the (List (Entry Nat)) []) [green 0] = Passed'
reject_registry_proof counterfeitUndeclaredReceiptPass \
  'judge Registry.two [green 0, green 7] = Passed'

weaken_registry 'success over zero items is credited' zeroItemsNotCredited \
  's/^credited CompletedSuccess (S _) WentRed = /credited CompletedSuccess _ WentRed = /'
weaken_registry 'a control that stayed green is credited' staleControlNotCredited \
  's/^credited CompletedSuccess (S _) WentRed = .*/&\ncredited CompletedSuccess (S _) StayedGreen = CompletedSuccess/'
weaken_registry 'an unexercised control is credited' unexercisedNotCredited \
  's/^credited CompletedSuccess (S _) WentRed = .*/&\ncredited CompletedSuccess (S _) NotExercised = CompletedSuccess/'
weaken_registry 'silence counts as success' missingReceiptCannotPass \
  's/^resolved \[r\] = .*/resolved [] = (CompletedSuccess, CurrentRevision, AdmissionVerified)\n&/'
weaken_registry 'the first of two receipts wins' conflictingReceiptsCannotPass \
  's/^resolved \[r\] = /resolved (r :: _) = /'
weaken_registry 'nothing is ever credited' allReportedPasses \
  's/^credited CompletedSuccess (S _) WentRed = .*/credited CompletedSuccess (S _) WentRed = NeverStarted/'

# Assurance.VerdictLaws: weaken the verdict itself. Each of these left every theorem in
# Assurance.Verdict standing, because those cover chosen observations at the head of the list.
weaken_verdict() {
  local label="$1" theorem="$2" script="$3" verdict=src/Assurance/Verdict.idr
  restore_sources
  sed "$script" "$root/$verdict" > "$tmp/$verdict"
  if cmp -s "$root/$verdict" "$tmp/$verdict"; then
    echo "FAIL: weakening '$label' did not change the source" >&2
    exit 1
  fi
  if (cd "$tmp" && idris2 --build assurance-kernel.ipkg) >"$tmp/negative.log" 2>&1; then
    echo "FAIL: every proof still checks with '$label'" >&2
    exit 1
  fi
  if ! grep -Fq "$theorem" "$tmp/negative.log"; then
    echo "FAIL: '$label' broke something other than $theorem" >&2
    cat "$tmp/negative.log" >&2
    exit 1
  fi
  echo "ok: '$label' breaks $theorem"
}

weaken_verdict 'a skipped conditional check is acceptable' requiredAndAcceptable \
  's/^acceptable _ = False$/acceptable (MkObservation Conditional Applies Skipped _ _) = True\n&/'
weaken_verdict 'a conditional success from an old revision is acceptable' requiredAndAcceptable \
  's/^acceptable _ = False$/acceptable (MkObservation Conditional Applies CompletedSuccess PreviousRevision AdmissionVerified) = True\n&/'
