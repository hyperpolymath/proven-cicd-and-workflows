#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# Offline, read-only advisory receipt. Exit 0 ready, 1 in progress, 2 malformed.
set -eu -o pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
[[ $# == 2 || ( $# == 3 && $3 == --markdown ) ]] || { echo 'usage: pr-readiness.sh POLICY SNAPSHOT [--markdown]' >&2; exit 2; }
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
for input in "$1" "$2"; do jq -se 'length==1 and (.[0]|type=="object")' "$input" >/dev/null || exit 2; done
if jq -e '.evidence!=null' "$2" >/dev/null; then
  jq '.evidence' "$2" > "$tmp/evidence"
  errors=$(jq -r --slurpfile schema "$root/docs/design/pr-verdict/evidence.schema.json" -f "$root/scripts/json-schema-lite.jq" "$tmp/evidence") || exit 2
  [[ -z $errors ]] || { echo "$errors" >&2; exit 2; }
fi
# Hash the original report text before parsing. Extra supplied reports carry
# no weight. Their names are JSON keys and never become filesystem paths.
jq -c '.reports|to_entries[]' "$2" > "$tmp/report-rows" || exit 2
: > "$tmp/reports"
while IFS= read -r entry; do
  jq -e '.value|type=="object" and (.raw|type=="string") and (.url|type=="string")' <<<"$entry" >/dev/null || exit 2
  digest=$(jq -jr '.value.raw' <<<"$entry" | sha256sum | cut -d' ' -f1) || exit 2
  jq -c --arg digest "$digest" '.value.digest=$digest' <<<"$entry" >> "$tmp/reports"
done < "$tmp/report-rows"
jq -s 'from_entries' "$tmp/reports" > "$tmp/admitted"
jq -en --slurpfile reports "$tmp/admitted" -L "$root/scripts" --slurpfile p "$1" --slurpfile b "$2" 'include "pr-readiness"; readiness($p[0];$b[0];$reports[0])' > "$tmp/receipt" || exit 2
if [[ ${3:-} == --markdown ]]; then
  jq -r 'def safe: @html | gsub("[\\r\\n|]"; " "); "## " + .overall, "",
    (.repo + " PR #" + (.pr|tostring) + " at `" + .head_sha + "` (" + .checked_at + ")"), "",
    "| Requirement | Status | Evidence |", "|---|---|---|",
    (.requirements[] | "| " + (.requirement|safe) + " | " + .status + " | " + (.applicability_reason|safe)
    + (if .evidence_url then " ([source](" + .evidence_url + "))" else "" end) + " |")' "$tmp/receipt"
else cat "$tmp/receipt"; fi
jq -e '.overall=="READY_FOR_APPROVAL"' "$tmp/receipt" >/dev/null
