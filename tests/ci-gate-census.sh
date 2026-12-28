#!/usr/bin/env bash
# Offline test of scripts/ci-gate-census.sh against a fake `gh` serving fixtures.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/profiles/ci-gate/o" "$tmp/fx"

cat >"$tmp/bin/gh" <<'GH'
#!/usr/bin/env bash
path=$2; shift 2; filter=.; [ "${1:-}" = --jq ] && filter=$2
f="$FX/$(printf '%s' "${path%%\?*}" | tr '/' '_')"
[ -f "$f" ] || { echo "HTTP 404 $path" >&2; exit 1; }
jq -r "$filter" "$f"
GH
chmod +x "$tmp/bin/gh"

put(){ printf '%s' "$2" >"$tmp/fx/$(printf '%s' "$1" | tr '/' '_')"; }
repo(){ # name, required-checks rules JSON, check names on main JSON
  : >"$tmp/profiles/ci-gate/o/$1.json"
  put "repos/o/$1" '{"default_branch":"main"}'
  put "repos/o/$1/rules/branches/main" "$2"
  put "repos/o/$1/rulesets" '[]'
  put "repos/o/$1/commits/main/statuses" '[]'
  put "repos/o/$1/commits/main/check-runs" "{\"check_runs\":$3}"
  put "repos/o/$1/pulls" '[]'
}
rule(){ printf '[{"type":"required_status_checks","parameters":{"required_status_checks":%s}}]' "$1"; }

repo commas "$(rule '[{"context":"Build, test | bench"}]')" '[{"name":"Build, test | bench"}]'
repo phantom "$(rule '[{"context":"CI / gate"}]')" '[{"name":"CI/gate"}]'
repo pronly "$(rule '[{"context":"Hypatia"}]')" '[]'
put repos/o/pronly/pulls '[{"head":{"sha":"abc"}}]'
put repos/o/pronly/commits/abc/statuses '[{"context":"Hypatia"}]'
put repos/o/pronly/commits/abc/check-runs '{"check_runs":[]}'
repo vacuous "$(rule '[]')" '[]'
repo ungated '[]' '[]'
repo broken "$(rule '[{"context":"x"}]')" '[]'
rm "$tmp/fx/repos_o_broken_commits_main_check-runs"

(cd "$tmp" && PATH="$tmp/bin:$PATH" FX="$tmp/fx" bash "$root/scripts/ci-gate-census.sh" "$tmp/out")

fail=0
expect(){ # repo class
  got=$(awk -F'\t' -v s="o/$1" '$1==s{print $2}' "$tmp/out/rows.tsv")
  if [ "$got" = "$2" ]; then echo "ok   $1 $2"; else echo "FAIL $1: want $2, got ${got:-nothing}"; fail=1; fi
}
expect commas OK
expect phantom PHANTOM
expect pronly OK
expect vacuous VACUOUS
expect ungated UNGATED
expect broken UNREADABLE
if grep -q 'on PR heads only: Hypatia' "$tmp/out/rows.tsv"; then echo "ok   PR-only note"; else echo "FAIL PR-only note"; fail=1; fi
# Six cells per data row: an unescaped pipe in a name would add one.
if grep '^|o/' "$tmp/out/census.adoc" | sed 's/\\|//g' | awk -F'|' 'NF!=7{bad=1}END{exit bad}'; then
  echo "ok   table cells"; else echo "FAIL table cells"; fail=1; fi
exit "$fail"
