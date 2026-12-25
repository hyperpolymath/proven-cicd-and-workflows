#!/usr/bin/env bash
set -u; G="$(dirname "$0")/../scripts/dogfood-guard.sh"; pass=0; fail=0
t(){ d=$(mktemp -d); eval "$2"; if bash "$G" "$d" >/dev/null 2>&1; then r=0; else r=1; fi
  if [ "$r" = "$3" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL case: $1"; fi; rm -rf "$d"; }
t "deed present passes" 'echo "(deed (name x))" > "$d/x_chora.deed"' 0
t "missing deed fails (positive control)" ':' 1
t "a2ml-only fails (deprecated not deed)" 'echo x > "$d/0-AI-MANIFEST.a2ml"' 1
t "empty deed fails" 'touch "$d/x_chora.deed"' 1
t "k9 without marker fails" 'echo "(deed (name x))" > "$d/x_chora.deed"; echo "{}" > "$d/a.k9.ncl"' 1
t "k9 with marker passes" 'echo "(deed (name x))" > "$d/x_chora.deed"; echo "{k9=true}" > "$d/a.k9.ncl"' 0
echo "dogfood-guard tests: $pass passed, $fail failed"; [ $fail -eq 0 ]
