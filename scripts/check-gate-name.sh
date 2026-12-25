#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
#
# check-gate-name.sh PATH... (files or directories) - reject any spelling of the gate name other than "CI / gate".
#
# Reads `context:` values in workflow and template text (the first on each line) and every "context" string in
# JSON (ruleset required_status_checks). A value is gate-like when, ignoring case and surrounding space, it is
# ci, a slash or hyphen, gate; gate-like values pass only when byte-identical to the canonical name. Other
# contexts (scan / gitleaks and friends) are ignored. A directory is searched for .yml .yaml .json .template .txt.
#
# Exit 0: no variant. Exit 1: variants, one per line. Exit 2: usage, a missing path, no jq, or an unreadable file.
set -uo pipefail
export LC_ALL=C.UTF-8

CANONICAL='CI / gate'
GATE_LIKE='^[[:space:]]*[Cc][Ii][[:space:]]*[/-][[:space:]]*[Gg][Aa][Tt][Ee][[:space:]]*$'
# One match per line, leftmost: a quoted value, else a bare one.
CONTEXT_LINE="context:[[:space:]]*([\"']([^\"']+)[\"']|([^[:space:]\"'#,}]+))"

die() { echo "check-gate-name: $*" >&2; exit 2; }
[[ $# -ge 1 ]] || die 'usage: check-gate-name.sh PATH...'
command -v jq >/dev/null || die 'jq required'

bad=0 scanned=0
check_value() { # <value> <where>
  local value=$1 where=$2
  [[ $value =~ $GATE_LIKE && $value != "$CANONICAL" ]] || return 0
  # Show tabs and line breaks, which otherwise look like the canonical spacing.
  value=${value//$'\t'/\\t}; value=${value//$'\n'/\\n}; value=${value//$'\r'/\\r}
  printf "%s: gate-name variant '%s', canonical is '%s'\n" "$where" "$value" "$CANONICAL"
  bad=$((bad + 1))
}
scan_text() { # <file>
  local file=$1 line value n=0
  while IFS= read -r line || [[ -n $line ]]; do
    n=$((n + 1))
    [[ $line =~ $CONTEXT_LINE ]] || continue
    value=${BASH_REMATCH[2]:-${BASH_REMATCH[3]}}
    value=${value#"${value%%[![:space:]]*}"}; value=${value%"${value##*[![:space:]]}"}
    check_value "$value" "$file:$n"
  done < "$file"
}
scan_json() { # <file>; anything that is not exactly one JSON document is read as text
  local file=$1 values value
  # Values are NUL-terminated so that one holding a newline stays one value.
  if jq -es 'length == 1' "$file" >/dev/null 2>&1; then
    values=$(mktemp) || die 'mktemp failed'
    jq -j '.. | objects | .context | strings | . + "\u0000"' "$file" > "$values" || die "cannot read $file"
    while IFS= read -r -d '' value; do check_value "$value" "$file"; done < "$values"
    rm -f "$values"
  else
    scan_text "$file"
  fi
}
scan() { # <file>
  [[ -r $1 ]] || die "cannot read $1"
  scanned=$((scanned + 1))
  if [[ $1 == *.json ]]; then scan_json "$1"; else scan_text "$1"; fi
}

for arg in "$@"; do
  if [[ -f $arg ]]; then
    scan "$arg"
  elif [[ -d $arg ]]; then
    list=$(mktemp) || die 'mktemp failed'
    find "${arg%/}" \( -name '*.yml' -o -name '*.yaml' -o -name '*.json' -o -name '*.template' -o -name '*.txt' \) \
      -xtype f -print0 | sort -z > "$list" || die "cannot search $arg"
    while IFS= read -r -d '' file; do scan "$file"; done < "$list"
    rm -f "$list"
  else
    die "no such file or directory: $arg"
  fi
done

echo "checked $scanned files, gate-name variants found: $bad"
((bad == 0))
