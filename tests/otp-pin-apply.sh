#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# Controls for scripts/otp-pin-apply.sh: known shapes move, anything else fails
# loudly and leaves every file as it was.
set -uo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
tool=$root/scripts/otp-pin-apply.sh
t=$(mktemp -d)
trap 'rm -rf "$t"' EXIT
fail=0
ok() { echo "ok: $1"; }
bad() { echo "FAIL: $1"; sed 's/^/    /' "$t/log"; fail=1; }

mk() {
    rm -rf "$t/r"; mkdir -p "$t/r/.github/workflows"
    cat > "$t/r/.github/workflows/hypatia-scan.yml" <<'YML'
      # main's); OTP 27.3.4.19 scanned both trees cleanly.
      - name: Setup Elixir 1.19.4 / OTP 27.3.4.19 for Hypatia scanner
          otp-version: '27.3.4.19'
          key: hypatia-sarif-${{ runner.os }}-otp27.3.4.19-elx1194-${{ env.HYPATIA_SHA }}
YML
    cat > "$t/r/.github/workflows/dogfood-gate.yml" <<'YML'
      - name: Setup Elixir 1.19.4 / OTP 27.3.4.19 for Hypatia oracle
          otp-version: '27.3.4.19'
          key: hypatia-oracle-${{ runner.os }}-otp27.3.4.19-elx1194-51539abf3d2472b955da9b051a68c5971f6cfa22
YML
    cp -r "$t/r" "$t/orig"
}
same() { diff -r "$t/orig" "$t/r" > /dev/null; }
# run EXPECTED-STATUS NAME ARGS...
run() {
    local want=$1 name=$2 got=0
    shift 2
    bash "$tool" "$@" > "$t/log" 2>&1 || got=$?
    if [[ $got == "$want" ]]; then ok "$name (exit $got)"; else bad "$name: exit $got, want $want"; fi
}
fresh() { rm -rf "$t/orig"; mk; }
resnap() { rm -rf "$t/orig"; cp -r "$t/r" "$t/orig"; }

fresh
run 0 "dry run" "$t/r"
if same; then ok "dry run writes nothing"; else bad "dry run wrote"; fi
run 0 "apply" --apply "$t/r"
left=$(grep -rh '27\.3\.4\.19' "$t/r" | grep -vc '^ *#')
moved=$(grep -rh '27\.3\.4\.21' "$t/r" | wc -l)
if [[ $left == 0 && $moved == 6 ]]; then ok "six live lines moved, none left"; else bad "moved=$moved left=$left"; fi
if grep -q '# main.*27\.3\.4\.19' "$t/r/.github/workflows/hypatia-scan.yml"; then ok "comment kept"; else bad "comment rewritten"; fi
resnap
run 0 "second apply" --apply "$t/r"
if same; then ok "idempotent"; else bad "second apply changed files"; fi

# negative NAME: after a mutation, apply must fail, say UNKNOWN and write nothing.
negative() {
    local name=$1
    resnap
    run 1 "$name" --apply "$t/r"
    if grep -q '^UNKNOWN' "$t/log" && same; then ok "$name: named, nothing written"; else bad "$name: not named, or wrote"; fi
}
fresh; sed -i "s/otp-version: '27.3.4.19'/otp-version: \"27.3.4.19\"/" "$t/r/.github/workflows/dogfood-gate.yml"
negative "double-quoted version"
fresh; sed -i "s/otp-version: '27.3.4.19'/otp-version: 27.3.4.19/" "$t/r/.github/workflows/hypatia-scan.yml"
negative "unquoted version"
fresh; echo "          otp-version: '27.3.4.19'" > "$t/r/.github/workflows/static-analysis-gate.yml"
negative "another workflow"
fresh; echo 'HYPATIA_OTP=27.3.4.19' > "$t/r/.github/hypatia.pin"
negative "pin file"
fresh; sed -i 's/-otp27\.3\.4\.19-elx1194-/-elx1194-/' "$t/r/.github/workflows/hypatia-scan.yml"
negative "cache key without the release"

run 2 "no checkout" "$t/nowhere"
exit $fail
