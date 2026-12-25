#!/usr/bin/env bash
# Read-only census of the interim CI gate (E0.2). gh api REST GET only; bash + jq.
# Usage: scripts/ci-gate-census.sh [outdir]   -> outdir/census.tsv, outdir/census.adoc
set -u
out=${1:-census-out}; mkdir -p "$out"; : >"$out/rows.tsv"
for p in profiles/ci-gate/*/*.json; do
  o=$(basename "$(dirname "$p")"); r=$(basename "$p" .json); slug="$o/$r"
  err=""; get(){ gh api "$@" 2>"$out/.err" || { err="$(head -c 120 "$out/.err" | tr '\t\n' '  ')"; return 1; }; }
  def=$(get "repos/$slug" --jq .default_branch) || { printf '%s\tUNREADABLE\t-\t-\t-\tdefault branch: %s\n' "$slug" "$(head -c 120 "$out/.err" | tr "\t\n" "  ")" >>"$out/rows.tsv"; continue; }
  rules=$(get "repos/$slug/rules/branches/$def") || { printf '%s\tUNREADABLE\t-\t-\t-\trules: %s\n' "$slug" "$(head -c 120 "$out/.err" | tr "\t\n" "  ")" >>"$out/rows.tsv"; continue; }
  sets=$(get "repos/$slug/rulesets" --jq '[.[]|"\(.id):\(.name):\(.source_type)"]|join("; ")') || sets="(rulesets unreadable)"
  req=$(jq -r '[.[]|select(.type=="required_status_checks")|.parameters.required_status_checks[]?.context]|unique|join(", ")' <<<"$rules")
  nrule=$(jq '[.[]|select(.type=="required_status_checks")]|length' <<<"$rules")
  empty=$(jq '[.[]|select(.type=="required_status_checks" and ((.parameters.required_status_checks//[])|length==0))]|length' <<<"$rules")
  data=$(jq -r '[.[]|select(.type=="code_coverage" or .type=="code_quality")|.type]|unique|join(",")' <<<"$rules")
  st=$(get "repos/$slug/commits/$def/statuses?per_page=100" --jq '[.[].context]|unique|join(", ")') || st=""
  cr=""; pg=1; while :; do
    page=$(get "repos/$slug/commits/$def/check-runs?per_page=100&page=$pg" --jq '[.check_runs[].name]|join("\n")') || break
    [ -z "$page" ] && break; cr+="$page"$'\n'; [ "$(wc -l <<<"$page")" -lt 100 ] && break; pg=$((pg+1)); done
  prod=$( { jq -Rn --arg s "$st" '$s|split(", ")[]|select(length>0)'|jq -r .; printf '%s' "$cr"; } 2>/dev/null | sed '/^$/d' | sort -u)
  gatectx=$(get "repos/$slug/contents/.github/workflows/ci-gate.yml" --jq .content 2>/dev/null | base64 -d 2>/dev/null | awk '/^[[:space:]]*context:/{v=$0; sub(/^[[:space:]]*context:[[:space:]]*/,"",v); if(v!=""){print "context=" v} else {w=6} next} w>0{w--; if($0 ~ /^[[:space:]]*default:/){d=$0; sub(/^[[:space:]]*default:[[:space:]]*/,"",d); print "default=" d; w=0}}' | paste -sd'|')
  [ -z "$gatectx" ] && gatectx="(no ci-gate.yml)"
  class=OK; miss=""
  if [ "$nrule" -eq 0 ] || [ -z "$req" -a "$empty" -eq 0 ]; then class=UNGATED
  elif [ -z "$req" ]; then class=VACUOUS
  else
    while IFS= read -r c; do [ -z "$c" ] && continue
      grep -Fxq -- "$c" <<<"$prod" || miss+="$c; "; done < <(tr ',' '\n' <<<"$req" | sed 's/^ *//')
    [ -n "$miss" ] && class=PHANTOM
  fi
  notes="rulesets: $sets"; [ "$empty" -gt 0 ] && notes+="; EMPTY required_status_checks list x$empty"
  [ -n "$data" ] && notes+="; UNSATISFIABLE data rule: $data"; [ -n "$miss" ] && notes+="; phantom: $miss"
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$slug" "$class" "${req:--}" "$(tr '\n' ',' <<<"$prod" | cut -c1-200)" "$gatectx" "$notes" >>"$out/rows.tsv"
done
{ echo "= CI gate census (E0.2)"; echo; echo '[cols="2,1,2,2,1,3",options=header]'; echo '|==='
  echo '|repo|class|required|produced|ci-gate.yml context|notes'
  while IFS=$'\t' read -r a b c d e f; do printf '|%s|%s|%s|%s|%s|%s\n' "$a" "$b" "$c" "$d" "$e" "$f"; done <"$out/rows.tsv"
  echo '|==='; echo; n=$(wc -l <"$out/rows.tsv"); echo "Counts (denominator $n repos):"; echo
  for k in OK PHANTOM VACUOUS UNGATED UNREADABLE; do echo "* $k: $(awk -F'\t' -v k=$k '$2==k' "$out/rows.tsv"|wc -l) of $n"; done; } >"$out/census.adoc"
