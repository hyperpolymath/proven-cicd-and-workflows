#!/usr/bin/env bash
# Read-only census of the interim CI gate (E0.2). gh api REST GET only; bash + jq.
# Usage: scripts/ci-gate-census.sh [outdir]   -> outdir/rows.tsv, outdir/census.adoc
# Run from a directory holding profiles/ci-gate/<owner>/<repo>.json.
#
# Context names may contain commas, so every list here is one name per line.
# A required context absent from the default-branch head is looked for on the
# heads of the 5 most recently updated PRs into that branch before it is called
# PHANTOM. A failed read makes the repo UNREADABLE, never PHANTOM or OK.
set -u
out=${1:-census-out}; mkdir -p "$out"; : >"$out/rows.tsv"

get(){ gh api "$@" 2>"$out/.err"; }
why(){ head -c 120 "$out/.err" | tr '\t\n' '  '; }
row(){ printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$@" >>"$out/rows.tsv"; }
join(){ sed '/^$/d' | awk 'NR>1{printf "; "}{printf "%s",$0}'; }
missing(){ # $1 wanted, $2 present (one per line): wanted lines not present
  local c; while IFS= read -r c; do
    [ -z "$c" ] || grep -Fxq -- "$c" <<<"$2" || printf '%s\n' "$c"
  done <<<"$1"; }
# Every status context and check-run name on a commit, one per line.
produced(){ # $1 slug, $2 ref
  local kind jqf page pg
  for kind in statuses check-runs; do
    jqf='.[].context'; [ "$kind" = check-runs ] && jqf='.check_runs[].name'
    pg=1; while :; do
      page=$(get "repos/$1/commits/$2/$kind?per_page=100&page=$pg" --jq "$jqf") || return 1
      [ -z "$page" ] && break
      printf '%s\n' "$page"
      [ "$(wc -l <<<"$page")" -lt 100 ] && break
      pg=$((pg+1))
    done
  done; }

for p in profiles/ci-gate/*/*.json; do
  o=$(basename "$(dirname "$p")"); r=$(basename "$p" .json); slug="$o/$r"
  def=$(get "repos/$slug" --jq .default_branch) || { row "$slug" UNREADABLE - - - "default branch: $(why)"; continue; }
  rules=$(get "repos/$slug/rules/branches/$def") || { row "$slug" UNREADABLE - - - "rules: $(why)"; continue; }
  sets=$(get "repos/$slug/rulesets" --jq '[.[]|"\(.id):\(.name):\(.source_type)"]|join("; ")') || sets="(rulesets unreadable)"
  req=$(jq -r '[.[]|select(.type=="required_status_checks")|.parameters.required_status_checks[]?.context]|unique|.[]' <<<"$rules")
  nrule=$(jq '[.[]|select(.type=="required_status_checks")]|length' <<<"$rules")
  empty=$(jq '[.[]|select(.type=="required_status_checks" and ((.parameters.required_status_checks//[])|length==0))]|length' <<<"$rules")
  data=$(jq -r '[.[]|select(.type=="code_coverage" or .type=="code_quality")|.type]|unique|join(",")' <<<"$rules")
  prod=$(produced "$slug" "$def") || { row "$slug" UNREADABLE - - - "default head: $(why)"; continue; }
  prod=$(sed '/^$/d' <<<"$prod" | sort -u)
  gatectx=$(get "repos/$slug/contents/.github/workflows/ci-gate.yml" --jq .content | base64 -d 2>/dev/null | awk '/^[[:space:]]*context:/{v=$0; sub(/^[[:space:]]*context:[[:space:]]*/,"",v); if(v!=""){print "context=" v} else {w=6} next} w>0{w--; if($0 ~ /^[[:space:]]*default:/){d=$0; sub(/^[[:space:]]*default:[[:space:]]*/,"",d); print "default=" d; w=0}}' | join)
  [ -z "$gatectx" ] && gatectx="(no ci-gate.yml)"
  class=OK; miss=""; onpr=""
  if [ "$nrule" -eq 0 ] || { [ -z "$req" ] && [ "$empty" -eq 0 ]; }; then class=UNGATED
  elif [ -z "$req" ]; then class=VACUOUS
  else
    miss=$(missing "$req" "$prod")
    if [ -n "$miss" ]; then
      shas=$(get "repos/$slug/pulls?state=all&base=$def&sort=updated&direction=desc&per_page=5" --jq '.[].head.sha') \
        || { row "$slug" UNREADABLE - - - "pull requests: $(why)"; continue; }
      seen=""
      for sha in $shas; do
        more=$(produced "$slug" "$sha") || { seen=unreadable; break; }
        seen+="$more"$'\n'
      done
      [ "$seen" = unreadable ] && { row "$slug" UNREADABLE - - - "PR head: $(why)"; continue; }
      still=$(missing "$miss" "$seen")
      onpr=$(missing "$miss" "$still")
      miss=$still
      [ -n "$miss" ] && class=PHANTOM
    fi
  fi
  notes="rulesets: $sets"
  [ "$empty" -gt 0 ] && notes+="; EMPTY required_status_checks list x$empty"
  [ -n "$data" ] && notes+="; UNSATISFIABLE data rule: $data"
  [ -n "$onpr" ] && notes+="; on PR heads only: $(join <<<"$onpr")"
  [ -n "$miss" ] && notes+="; phantom: $(join <<<"$miss")"
  # Empty fields would collapse under IFS=tab below, so each defaults to "-".
  reqs=$(join <<<"$req"); prods=$(join <<<"$prod" | cut -c1-200)
  row "$slug" "$class" "${reqs:--}" "${prods:--}" "$gatectx" "$notes"
done

{ echo "= CI gate census (E0.2)"; echo; echo '[cols="2,1,2,2,1,3",options=header]'; echo '|==='
  echo '|repo|class|required|produced|ci-gate.yml context|notes'
  while IFS=$'\t' read -r a b c d e f; do
    printf '|%s|%s|%s|%s|%s|%s\n' "$a" "$b" "${c//|/\\|}" "${d//|/\\|}" "${e//|/\\|}" "${f//|/\\|}"
  done <"$out/rows.tsv"
  echo '|==='; echo; n=$(wc -l <"$out/rows.tsv"); echo "Counts (denominator $n repos):"; echo
  for k in OK PHANTOM VACUOUS UNGATED UNREADABLE; do echo "* $k: $(awk -F'\t' -v k=$k '$2==k' "$out/rows.tsv"|wc -l) of $n"; done; } >"$out/census.adoc"
