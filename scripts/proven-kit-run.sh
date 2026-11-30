#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
#
# proven-kit-run.sh KIT_DIR CATEGORY LANG ROOT REPORT
#
# Layer 3's side of the layer-2 contract (docs/design/LAYER2-CONTRACT.adoc, W49 S11): run
# `KIT_DIR/kit/run CATEGORY --lang LANG --root ROOT --report REPORT` and refuse every pass nobody counted.
# Exit: 0 performed and passed with a valid report (executed > 0, failed = 0); 1 failed, or exit and report
# contradict, or a pass without a valid report; 2 not every check was performed (kit exit 2: none ran, or the run stopped early; or the 
# kit could not be started). The caller treats 2 as a failure of the category, never as N/A.
set -uo pipefail
[[ $# -eq 5 ]] || { echo 'usage: proven-kit-run.sh KIT_DIR CATEGORY LANG ROOT REPORT' >&2; exit 2; }
kit=$1 cat=$2 lang=$3 root=$4 report=$5
[[ $cat =~ ^[a-z0-9][a-z0-9-]*$ ]] || { echo "::error::proven-kit: category '$cat' is not a standards category id" >&2; exit 2; }
[[ $lang =~ ^[a-z0-9][a-z0-9_-]*$ ]] || { echo "::error::proven-kit: language '$lang' is malformed" >&2; exit 2; }
command -v jq >/dev/null || { echo '::error::proven-kit: jq is required' >&2; exit 2; }
runner=$kit/kit/run
[[ -d $root ]] || { echo "::error::proven-kit: root $root does not exist" >&2; exit 2; }
[[ -f $runner && -x $runner ]] || { echo "::error::proven-kit: $runner is missing or not executable; no check performed" >&2; exit 2; }
rm -f -- "$report" || { echo "::error::proven-kit: cannot remove the stale report at $report" >&2; exit 2; }   # a stale report must never be mistaken for this run's evidence
mkdir -p "$(dirname -- "$report")" || { echo "::error::proven-kit: cannot create the report directory" >&2; exit 2; }
rc=0
"$runner" "$cat" --lang "$lang" --root "$root" --report "$report" || rc=$?
echo "proven-kit: $cat/$lang kit exit $rc"
case $rc in 0|1|2) ;; *) echo "::error::proven-kit: $cat/$lang kit exit $rc is not 0, 1 or 2; no check performed" >&2; exit 2 ;; esac
if [[ $rc == 2 ]]; then echo "::error::proven-kit: $cat/$lang: the kit exited 2 (no check performed, or the run stopped before all checks ran)" >&2; exit 2; fi
# The report is required for BOTH 0 and 1: a failure without a counted report is also unexplained.
[[ -s $report ]] || { echo "::error::proven-kit: $cat/$lang exit $rc but no report at $report" >&2; exit 1; }
valid=$(jq -r --arg cat "$cat" --arg lang "$lang" '
  if type != "object" then "report is not a JSON object"
  elif .schema != "proven/test-report/v2" then "schema is " + (.schema | tojson) + ", need proven/test-report/v2"
  elif .category != $cat then "category is " + (.category | tojson) + ", requested " + $cat
  elif .lang != $lang then "lang is " + (.lang | tojson) + ", requested " + $lang
  elif ([.executed, .passed, .failed, .skipped] | all(type == "number" and . == floor and . >= 0)) | not then "executed, passed, failed, skipped must be non-negative integers"
  elif (.not_performed | type) != "boolean" then "not_performed must be a boolean"
  elif .executed != (.passed + .failed) then "executed (" + (.executed | tostring) + ") is not passed + failed"
  else "ok" end' "$report" 2>/dev/null) || valid='report is not valid JSON'
if [[ $valid != ok ]]; then echo "::error::proven-kit: $cat/$lang report refused: $valid" >&2; exit 1; fi
read -r executed failed notperf < <(jq -r '[.executed, .failed, .not_performed] | @tsv' "$report")
if [[ $notperf == true ]]; then echo "::error::proven-kit: $cat/$lang: not_performed is true but the kit exit was $rc" >&2; exit 1; fi
if [[ $rc == 0 ]]; then
  ((executed > 0)) || { echo "::error::proven-kit: $cat/$lang exit 0 but executed is 0; that is not a pass" >&2; exit 1; }
  ((failed == 0)) || { echo "::error::proven-kit: $cat/$lang exit 0 but the report counts $failed failed" >&2; exit 1; }
  echo "proven-kit: $cat/$lang passed ($executed executed)"; exit 0
fi
((failed > 0)) || { echo "::error::proven-kit: $cat/$lang exit 1 but the report counts no failure" >&2; exit 1; }
echo "::error::proven-kit: $cat/$lang failed ($failed of $executed)"; exit 1
