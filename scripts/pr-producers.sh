#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
#
# pr-producers.sh - producer map for required contexts (CI programme W49, work package S1b; design
# Appendix A step 9). For each context it answers: which workflow at the base tip produces it, and does
# that workflow run on pull requests unconditionally? Read-only. Derives no verdict.
#
# Usage:
#   bash scripts/pr-producers.sh --dir DIR --context C [--context C ...]
#   bash scripts/pr-producers.sh --repo OWNER/REPO --ref SHA --context C [--context C ...]
#   (DIR holds *.yml / *.yaml workflow files; --repo reads them from the API at SHA, GET only.)
# Output: JSON {"<context>": {exists, conditional, workflow, on_pull_request, via}} on stdout, the shape
# `pr-evidence.sh --producers FILE` takes. Exit 0 ok; 2 usage or tool error; 3 unreadable.
#
# A context is produced by, in this order of evidence (via):
#   job            a job whose display name (name: or key; `${{ ... }}` read as a wildcard) equals it;
#   reusable       a job that calls a reusable workflow: local callee jobs give "<caller> / <callee job>",
#                  a remote callee gives the prefix "<caller> / " (any name below it counts, so a remote
#                  call is never called a phantom for want of reading it);
#   text           the context string appears, QUOTED, in a workflow file (a status posted by a script,
#                  such as the gate's own context). Weaker evidence, still `exists: true`: the map may
#                  err towards "has a producer", never towards a false Phantom.
# `conditional` is true when the producing workflow does not trigger on pull_request, filters
# pull_request by paths / paths-ignore, or the job has an `if:`. `on_pull_request` says whether it triggers.
# Not decided here: whether a matching workflow was actually enabled, or a name built from a matrix
# whose values are not literal (wildcarded).
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
usage() { echo 'usage: pr-producers.sh (--dir DIR | --repo OWNER/REPO --ref SHA) --context C [--context C ...]' >&2; exit 2; }
dir='' repo='' ref='' contexts=()
while (($#)); do
  case $1 in
    --dir) [[ $# -ge 2 && -d $2 ]] || usage; dir=$2; shift 2 ;;
    --repo) [[ $# -ge 2 && $2 =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || usage; repo=$2; shift 2 ;;
    --ref) [[ $# -ge 2 && $2 =~ ^[0-9a-f]{40}$ ]] || usage; ref=$2; shift 2 ;;
    --context) [[ $# -ge 2 && -n $2 ]] || usage; contexts+=("$2"); shift 2 ;;
    *) usage ;;
  esac
done
((${#contexts[@]})) || usage
[[ -n $dir || (-n $repo && -n $ref) ]] || usage
[[ -z $dir || -z $repo ]] || usage
for tool in jq yq; do command -v "$tool" > /dev/null || { echo "$tool is required" >&2; exit 2; }; done
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

# YAML to JSON with either yq flavour (mikefarah v4, or the Python yq that prints JSON by default).
if yq --version 2> /dev/null | grep -qi mikefarah; then yaml2json() { yq -o=json '.' "$1"; }
else yaml2json() { yq '.' "$1"; }; fi

if [[ -n $repo ]]; then
  # shellcheck source=scripts/ci-gate-api.sh
  source "$ROOT/scripts/ci-gate-api.sh"
  dir=$WORK/wf; mkdir -p "$dir"
  # GitHub answers 404 for a private repository the token cannot see as well as for a missing path: prove
  # the repository and the revision are readable BEFORE a 404 on the directory may mean "no workflows".
  api_request GET "repos/$repo/commits/$ref" || { echo "pr-producers: $repo at $ref is not readable (HTTP ${API_CODE:-?}); no map written" >&2; exit 3; }
  rc=0; api_request GET "repos/$repo/contents/.github/workflows?ref=$ref" || rc=$?
  if ((rc != 0)); then
    # With a readable revision, no workflow directory is an answer (nothing produces anything).
    if [[ ${API_CODE:-} == 404 ]]; then echo '[]' > "$WORK/list.json"; else echo "pr-producers: cannot list workflows at $ref (rc $rc)" >&2; exit 3; fi
  else cp "$API_BODY" "$WORK/list.json"; fi
  while IFS= read -r p; do
    # Any direct child with a workflow extension; the name is URL-encoded in the request path.
    [[ $p =~ ^\.github/workflows/[^/]+\.ya?ml$ ]] || continue
    enc=$(jq -rn --arg v "${p##*/}" '$v|@uri')
    api_request GET "repos/$repo/contents/.github/workflows/$enc?ref=$ref" || { echo "pr-producers: cannot read $p" >&2; exit 3; }
    jq -r '.content' "$API_BODY" | base64 -d > "$dir/${p##*/}" || { echo "pr-producers: $p is not base64" >&2; exit 3; }
  done < <(jq -r '.[] | select(.type == "file") | .path' "$WORK/list.json")
fi

# One JSON document per workflow file: {path, raw_has: {}, doc}. The raw text is searched per context below.
: > "$WORK/docs.jsonl"
shopt -s nullglob
files=("$dir"/*.yml "$dir"/*.yaml)
for f in "${files[@]}"; do
  base=$(basename "$f")
  yaml2json "$f" > "$WORK/one.json" 2> "$WORK/one.err" || { echo "pr-producers: cannot parse $base: $(head -c 200 "$WORK/one.err")" >&2; exit 3; }
  jq -c --arg path ".github/workflows/$base" '{path: $path, doc: .}' "$WORK/one.json" >> "$WORK/docs.jsonl"
done

# The structural index: every (workflow, job) with its display-name pattern.
jq -s '
  def expr_to_re: gsub("\\$\\{\\{[^}]*\\}\\}"; "@@W@@") | gsub("(?<c>[.\\[\\]()*+?{}|^$\\\\])"; "\\" + .c) | gsub("@@W@@"; ".*");
  def triggers($d): ($d.on // $d["true"] // {}) | if type == "string" then {(.): null} elif type == "array" then (map({(.): null}) | add // {}) elif type == "object" then . else {} end;
  def wf_name($w): $w.doc.name // ($w.path | split("/") | last);
  . as $all
  | [ $all[] | . as $w | (triggers($w.doc)) as $t
      | ($t | has("pull_request")) as $onpr
      | ($onpr and ((($t.pull_request // {}) | type == "object") and (($t.pull_request | has("paths")) or ($t.pull_request | has("paths-ignore"))))) as $filtered
      | ($w.doc.jobs // {} | to_entries[]) as $j
      | { workflow: $w.path, key: $j.key, name: ($j.value.name // $j.key), has_if: ($j.value | has("if")),
          uses: ($j.value.uses // null), on_pull_request: $onpr, path_filtered: $filtered,
          workflow_call_only: (($t | keys) == ["workflow_call"]) } ]
  | map(. + {re: ("^" + (.name | tostring | expr_to_re) + "$")}) ' "$WORK/docs.jsonl" > "$WORK/index.json"

# Resolve local reusable callees: callee jobs become "<caller name> / <callee job name>".
jq -n --slurpfile idx "$WORK/index.json" '
  def expr_to_re: gsub("\\$\\{\\{[^}]*\\}\\}"; "@@W@@") | gsub("(?<c>[.\\[\\]()*+?{}|^$\\\\])"; "\\" + .c) | gsub("@@W@@"; ".*");
  $idx[0] as $i
  | [ $i[] | select(.uses != null) as $c
      | if ($c.uses | test("^\\./\\.github/workflows/[^/]+\\.ya?ml$")) then
          ($c.uses | ltrimstr("./")) as $callee
          | ( [ $i[] | select(.workflow == $callee) ] ) as $cj
          | if ($cj | length) == 0 then {kind: "reusable", re: ("^" + ($c.name | tostring | expr_to_re) + " / "), caller: $c, callee_if: false}
            else $cj[]
              # A callee job that itself calls a reusable workflow has no check of its own: its checks carry
              # one more " / " level, so match it as a prefix. A plain callee job is an exact match.
              | {kind: "reusable", callee_if: .has_if,
                 re: ("^" + (($c.name | tostring | expr_to_re) + " / " + (.name | tostring | expr_to_re)) + (if .uses != null then "( / |$)" else "$" end)),
                 caller: $c} end
        else {kind: "reusable", re: ("^" + ($c.name | tostring | expr_to_re) + " / "), caller: $c, callee_if: false} end ]' > "$WORK/reusable.json"

out='{}'
for c in "${contexts[@]}"; do
  hits=$(jq -n -c --arg c "$c" --slurpfile idx "$WORK/index.json" --slurpfile ru "$WORK/reusable.json" '
    [ ($idx[0][] | select(.uses == null and (.workflow_call_only | not)) | select(.re as $r | $c | test($r))
         | {via: "job", workflow, conditional: (.has_if or .path_filtered or (.on_pull_request | not)), on_pull_request}),
      ($ru[0][] | select(.re as $r | $c | test($r)) | . as $m | .caller
         # the callee job'"'"'s own `if:` counts: a skipped callee job is not a check on the pull request
         | {via: "reusable", workflow, conditional: (.has_if or $m.callee_if or .path_filtered or (.on_pull_request | not)), on_pull_request}) ]')
  # Prefer a producer that runs on pull requests unconditionally.
  best=$(jq -c 'sort_by(.conditional, (.via != "job")) | first // null' <<< "$hits")
  if [[ $best == null ]]; then
    # Text evidence: the context QUOTED in a workflow file (e.g. a status the workflow posts). Every matching
    # file is compared, and the same selection rule applies: an unconditional pull-request producer wins.
    twl='[]'
    for f in "${files[@]}"; do
      if grep -qF -e "\"$c\"" -e "'$c'" "$f"; then twl=$(jq -c --arg w ".github/workflows/$(basename "$f")" '. + [$w]' <<< "$twl"); fi
    done
    best=$(jq -n -c --argjson twl "$twl" --slurpfile idx "$WORK/index.json" '
      [ $twl[] as $w | [$idx[0][] | select(.workflow == $w)] | select(length > 0)
        | {via: "text", workflow: $w, on_pull_request: (.[0].on_pull_request),
           conditional: (any(.[]; .path_filtered) or (.[0].on_pull_request | not))} ]
      | sort_by(.conditional) | first // null')
  fi
  if [[ $best == null || -z $best ]]; then
    entry='{"exists":false,"conditional":false,"workflow":null,"on_pull_request":false,"via":"none"}'
  else
    entry=$(jq -c '{exists: true, conditional, workflow, on_pull_request, via}' <<< "$best")
  fi
  out=$(jq -c --arg k "$c" --argjson e "$entry" '. + {($k): $e}' <<< "$out")
done
jq . <<< "$out"
