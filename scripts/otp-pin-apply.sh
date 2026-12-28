#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# Move a repository's copied Hypatia lanes from OTP 27.3.4.19 to 27.3.4.21
# (CVE-2026-133560, metadatastician/standards#1900).
#
# Fixed releases (GHSA-75q3-ppwc-2ghp): 27.3.4.21, 28.5.0.10, 29.2 or later.
# Estate target: 27.3.4.21 for Hypatia lanes. A repository that must stay on
# OTP 28 should pin 28.5.0.11 (builds.hex.pm has it for Ubuntu 22.04 and
# 24.04); Hypatia has not been tested on it. This script does not move 28.x.
#
#   otp-pin-apply.sh [--apply] <checkout>     without --apply: dry run
#
# Only exact line shapes from the two rsr-template workflows are rewritten.
# Any other live line naming the old release is UNKNOWN: nothing is written and
# the exit status is 1, so a drifted copy is never silently skipped. Comment
# lines are kept: they record what was measured. It edits a checkout only; it
# does not commit, push or open a pull request.
# Exit: 0 changed or nothing to do, 1 unknown variant, 2 usage.
set -euo pipefail

apply=0
[[ ${1:-} == --apply ]] && { apply=1; shift; }
[[ $# -eq 1 && -d $1/.github ]] || { echo "usage: otp-pin-apply.sh [--apply] <checkout with .github>" >&2; exit 2; }
root=$1

old='27\.3\.4\.19'
# One ERE per known shape, matched against the whole line.
shapes=(
    "^ +otp-version: '$old'\$"
    "^ +- name: Setup Elixir 1\\.19\\.4 / OTP $old for Hypatia (scanner|oracle)\$"
    "^ +key: hypatia-(sarif|oracle)-\\$\\{\\{ runner\\.os \\}\\}-otp$old-elx1194-(\\$\\{\\{ env\\.HYPATIA_SHA \\}\\}|[0-9a-f]{40})\$"
)

known_shape() {
    local line=$1 re
    for re in "${shapes[@]}"; do
        [[ $line =~ $re ]] && return 0
    done
    return 1
}

unknown=0
changes=()
while IFS= read -r -d '' file; do
    rel=${file#"$root"/}
    n=0 touched=0
    while IFS= read -r line || [[ -n $line ]]; do
        n=$((n + 1))
        [[ $line =~ $old ]] || continue
        [[ $line =~ ^[[:space:]]*# ]] && { printf 'KEEP\t%s:%d\n' "$rel" "$n"; continue; }
        case $rel in
            .github/workflows/hypatia-scan.yml | .github/workflows/dogfood-gate.yml)
                if known_shape "$line"; then
                    printf 'CHANGE\t%s:%d\n' "$rel" "$n"
                    touched=1
                    continue
                fi ;;
            *) ;; # any other file: the line is UNKNOWN below
        esac
        printf 'UNKNOWN\t%s:%d\t%s\n' "$rel" "$n" "$line"
        unknown=1
    done < "$file"
    if [[ $touched == 1 ]]; then
        changes+=("$file")
        # A Hypatia cache key without the release would restore the old BEAM.
        while IFS= read -r line; do
            printf 'UNKNOWN\t%s\tcache key does not name the OTP release: %s\n' "$rel" "$line"
            unknown=1
        done < <(grep -E '^ +key: .*hypatia' "$file" | grep -vE 'otp27\.3\.4\.(19|21)' || true)
    fi
done < <(find "$root/.github" -type f \( -name '*.yml' -o -name '*.yaml' -o -name '*.pin' \) -print0 | sort -z)

if [[ $unknown == 1 ]]; then
    echo "otp-pin-apply: unknown variant, nothing written" >&2
    exit 1
fi
if [[ ${#changes[@]} == 0 ]]; then
    echo "otp-pin-apply: nothing to change"
    exit 0
fi
if [[ $apply == 0 ]]; then
    echo "otp-pin-apply: dry run, ${#changes[@]} file(s) would change"
    exit 0
fi
for file in "${changes[@]}"; do
    # Comment lines are excluded by the address.
    sed -i -E "/^[[:space:]]*#/!s/$old/27.3.4.21/g" "$file"
done
echo "otp-pin-apply: changed ${#changes[@]} file(s)"
