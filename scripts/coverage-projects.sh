#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# Print the complete measured project denominator, one language and root per line.
set -euo pipefail
root=$(realpath -e -- "${1:?expected workspace}")
plan=$root/.proven/coverage-projects.json
digest=${PROVEN_COV_PROJECTS_SHA256:-}
declare -A manifests=([rust]=Cargo.toml [elixir]=mix.exs [js]=package.json)
if [[ -z $digest && ! -e $plan && ! -L $plan ]]; then
  for lang in rust elixir js; do
    file=$root/${manifests[$lang]}
    if [[ -f $file ]]; then
      [[ $(realpath -e -- "$file") == "$file" ]] || { echo "indirect manifest: $file" >&2; exit 2; }
      printf '%s\t.\n' "$lang"
    fi
  done
  exit 0
fi
[[ $digest =~ ^[0-9a-f]{64}$ && -f $plan && $(realpath -e -- "$plan") == "$plan" &&
   $(sha256sum < "$plan" | cut -d' ' -f1) == "$digest" ]] || { echo 'missing project list or digest mismatch' >&2; exit 2; }
rows=$(jq -ser '
  if length != 1 then error("expected one project list") else .[0] end |
  if type != "array" or any(.[]; keys != ["language","root"]
      or (.language != "rust" and .language != "elixir" and .language != "js")
      or (.root != "." and (.root | test("^[A-Za-z0-9_-][A-Za-z0-9_.-]*(/[A-Za-z0-9_-][A-Za-z0-9_.-]*)*\\z") | not)))
      or length != (unique | length)
  then error("unknown, duplicated or noncanonical workload") else map([.language,.root] | @tsv) | join("\n") end
' "$plan")
[[ -n $rows ]] || exit 0
while IFS=$'\t' read -r lang dir; do
  file=$root/$dir/${manifests[$lang]}
  [[ $dir != . ]] || file=$root/${manifests[$lang]}
  [[ -f $file && $(realpath -e -- "$file") == "$file" ]] || { echo "missing or indirect manifest: $file" >&2; exit 2; }
done <<<"$rows"
printf '%s\n' "$rows"
