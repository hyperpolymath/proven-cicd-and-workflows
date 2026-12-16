#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
#
# renamed-repo-refs.sh: find (and rewrite) `uses:` references to repositories that were renamed or moved.
#
# GitHub Actions does not follow a repository rename or transfer for `uses:`: a caller naming the old coordinate is
# rejected at creation (0 jobs, "workflow was not found"). The renames are declared in config/repo-renames.json.
#
#   renamed-repo-refs.sh check   [--map FILE] [--exceptions FILE] [--verify-remote] PATH...
#   renamed-repo-refs.sh rewrite [--map FILE] [--allow-unadmitted-targets] [--suite-clone DIR] PATH...
#
# PATH is a file or a directory (searched for *.yml, *.yaml, *.adoc, *.md; .git, node_modules and target are skipped).
# A reference is a LINE that starts (after indentation, an optional `- `, and an optional quote) with `uses:` and names
# a mapped owner/repo followed by `/`, `@`, a quote, whitespace or the end of the line. A `uses:` inside a comment, or
# quoted in prose, is not a reference. Matching is case-insensitive (GitHub names are).
#
# check:   exit 0 when no reference names a renamed repo; 1 when one does (each printed as FILE:LINE: old -> new
#          [auto-fixable|needs-port]); 2 on a usage or input error.
#          --exceptions FILE   a reviewed ledger of references that cannot be fixed by renaming: matched by file, old
#                              coordinate and a substring of the line (never a line number), each with a reason. A
#                              listed reference is reported KNOWN and does not fail; a ledger entry that matches nothing
#                              is STALE and fails (the list can only shrink).
#          --verify-remote     also ask GitHub for the canonical name of every owner/repo these files `uses:` and fail on
#                              a redirect (full_name differs) or a missing repository; if it cannot be asked, exit 2.
# rewrite: edits the files in place, replacing only the owner/repo of an ADMITTED target; the path, the @ref (a SHA is
#          kept byte for byte) and the rest of the line are untouched, and a second run changes nothing. A mapped repo
#          whose target is not admitted by the estate Actions policy (target_admitted: false) is NOT rewritten, because
#          the result would still be refused: it is listed as needs-port and the exit status is 1. --allow-unadmitted-targets
#          rewrites those too (an explicit owner decision). precondition (optional string per map entry): something outside the
#          repository that must hold for the new name to work; it is printed (PRECONDITION line) whenever that entry is used. Exit 0 when nothing is left naming a renamed repo.
#          min_pin (optional, 40 hex, per map entry): the earliest suite commit whose reusables work under the NEW name.
#          A caller pinned at a full SHA that is not a descendant of min_pin would fail closed after a bare rename, so the
#          rewrite re-pins it to min_pin (and says so); a pin at or after min_pin is kept byte for byte. Deciding needs
#          the suite history: --suite-clone DIR. Without it, or when the SHA is unknown to the clone, such a line is NOT
#          rewritten and is reported NEEDS-PIN-CHECK (fail closed). A ref that is not a 40-hex SHA (@main, a placeholder)
#          has no pin to be wrong and is renamed as usual.
set -uo pipefail

die() { echo "renamed-repo-refs: $*" >&2; exit 2; }
here=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
mode=${1:-}; shift || true
[[ $mode == check || $mode == rewrite ]] || die "usage: $0 check|rewrite [options] PATH..."
map="$here/config/repo-renames.json"; exceptions=''; verify=0; allow_unadmitted=0; suite_clone=''; paths=()
while (($#)); do
  case $1 in
    --map) [[ $# -ge 2 ]] || die "--map needs a file"; map=$2; shift 2 ;;
    --exceptions) [[ $# -ge 2 && $mode == check ]] || die "--exceptions needs a file and is for check"; exceptions=$2; shift 2 ;;
    --verify-remote) [[ $mode == check ]] || die "--verify-remote is for check"; verify=1; shift ;;
    --allow-unadmitted-targets) [[ $mode == rewrite ]] || die "--allow-unadmitted-targets is for rewrite"; allow_unadmitted=1; shift ;;
    --suite-clone) [[ $# -ge 2 && $mode == rewrite ]] || die "--suite-clone needs a directory and is for rewrite"; suite_clone=$2; shift 2 ;;
    --) shift; paths+=("$@"); break ;;
    -*) die "unknown option $1" ;;
    *) paths+=("$1"); shift ;;
  esac
done
((${#paths[@]})) || die "no PATH given"
command -v jq > /dev/null || die "jq is required"

# --- the map: validated, because a wrong map would rewrite every caller wrongly -------------------------------------
[[ -f $map ]] || die "map $map is not a file"
jq -e '
  def coord: type == "string" and test("^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9_.-]+$");
  .schema == "proven/repo-renames/v1" and (.renames | type == "array" and length > 0)
  and (.renames | all(.[]; (.from | coord) and (.to | coord) and (.target_admitted | type == "boolean") and ((.precondition == null) or (.precondition | type == "string" and length > 0))
        and ((.min_pin == null) or (.min_pin | type == "string" and test("^[0-9a-f]{40}$")))
        and ((.from | ascii_downcase) != (.to | ascii_downcase))))
  and ([.renames[].from | ascii_downcase] | (length == (unique | length)))
  and ([.renames[].to | ascii_downcase] as $tos | [.renames[].from | ascii_downcase] | all(.[]; . as $f | $tos | index($f) | not))
' "$map" > /dev/null 2>&1 || die "map $map is not a valid proven/repo-renames/v1 (schema, coordinates, boolean target_admitted, no duplicate or chained rename)"
mapfile -t froms < <(jq -r '.renames[].from' "$map")
mapfile -t tos < <(jq -r '.renames[].to' "$map")
mapfile -t adm < <(jq -r '.renames[].target_admitted' "$map")
mapfile -t minpin < <(jq -r '.renames[] | (.min_pin // "")' "$map")
mapfile -t precond < <(jq -r '.renames[] | (.precondition // "")' "$map")
declare -A hit=()
# a rename that works only where something outside the repository holds (precondition) says so, once per run, per entry used
precondition_notes() {
  local i
  for i in "${!froms[@]}"; do
    [[ -n ${hit[$i]:-} && -n ${precond[$i]:-} ]] || continue
    echo "PRECONDITION ${froms[$i]} -> ${tos[$i]}: ${precond[$i]} (cannot be verified from here: Actions settings are unreadable from a session; the old coordinate is dead for every caller, so the repoint is never worse)"
  done
}

# the files to read
files=()
for p in "${paths[@]}"; do
  if [[ -f $p ]]; then files+=("$p")
  elif [[ -d $p ]]; then
    while IFS= read -r -d '' f; do files+=("$f"); done < <(find "$p" \( -name .git -o -name node_modules -o -name target \) -prune -o -type f \
      \( -name '*.yml' -o -name '*.yaml' -o -name '*.adoc' -o -name '*.md' \) -print0 | sort -z)
  else die "$p is not a file or directory"; fi
done

esc() { printf '%s' "$1" | sed -E 's/[][\.*^$(){}?+|/]/\\&/g'; }
# one regex per map entry: <prefix>(OLD)(terminator)
ref_re() { printf '^([[:space:]]*(-[[:space:]]+)?uses:[[:space:]]*["'"'"']?)(%s)(/|@|["'"'"'[:space:]]|$)' "$(esc "$1")"; }

# found: "<file>\t<line>\t<index>\t<text>" for every reference
found=()
for f in "${files[@]}"; do
  for i in "${!froms[@]}"; do
    while IFS=: read -r n text; do
      [[ -n $n ]] && found+=("$f"$'\t'"$n"$'\t'"$i"$'\t'"$text")
    done < <(grep -n -i -E "$(ref_re "${froms[$i]}")" "$f" 2> /dev/null)
  done
done

# --- rewrite ------------------------------------------------------------------------------------------------------------
if [[ $mode == rewrite ]]; then
  changed=0
  for i in "${!froms[@]}"; do
    [[ ${adm[$i]} == true || $allow_unadmitted == 1 ]] || continue
    re=$(ref_re "${froms[$i]}"); to=${tos[$i]}
    for f in "${files[@]}"; do
      grep -q -i -E "$re" "$f" 2> /dev/null || continue
      tmp=$(mktemp) || die "cannot create a temporary file"
      sedre=$(printf '%s' "$re" | sed 's/#/\\#/g'); sedto=$(printf '%s' "$to" | sed 's/[&#\\]/\\&/g')
      if [[ -z ${minpin[$i]:-} ]]; then
        sed -E "s#$sedre#\\1$sedto\\4#I" "$f" > "$tmp" || { rm -f "$tmp"; die "sed failed on $f"; }
      else
        # per line: a full-SHA pin must be at or after min_pin, else it is re-pinned to min_pin; unprovable pins stay put
        cat "$f" > "$tmp"
        while IFS=: read -r n _; do
          [[ -n $n ]] || continue
          sha=$(sed -n "${n}p" "$f" | grep -oE -m1 "@[0-9a-fA-F]{40}([^0-9a-fA-F]|$)" | head -n1 | cut -c2-41 | tr 'A-F' 'a-f')
          pin=''
          if [[ -n $sha ]]; then
            # the answer is only trustworthy from a FULL clone that holds both the pin and the floor: in a shallow clone a
            # "not an ancestor" can just mean the history was cut, and `merge-base --is-ancestor` exits 1 (no) or 128 (error)
            if [[ -z $suite_clone ]] || [[ $(git -C "$suite_clone" rev-parse --is-shallow-repository 2> /dev/null) != false ]] \
               || ! git -C "$suite_clone" cat-file -e "$sha^{commit}" 2> /dev/null || ! git -C "$suite_clone" cat-file -e "${minpin[$i]}^{commit}" 2> /dev/null; then
              echo "NEEDS-PIN-CHECK $f:$n: pin ${sha:0:7} cannot be compared with ${minpin[$i]:0:7} (give --suite-clone a FULL (not shallow) clone that holds both); not rewritten"; continue
            fi
            git -C "$suite_clone" merge-base --is-ancestor "${minpin[$i]}" "$sha" 2> /dev/null; anc=$?
            case $anc in 0) ;; 1) pin=${minpin[$i]} ;; *) echo "NEEDS-PIN-CHECK $f:$n: the ancestry of ${sha:0:7} against ${minpin[$i]:0:7} could not be determined (git exit $anc); not rewritten"; continue ;; esac
          fi
          sed -i -E "${n}s#$sedre#\\1$sedto\\4#I" "$tmp"
          if [[ -n $pin ]]; then
            sed -i -E "${n}s#@$sha#@$pin#I" "$tmp"; echo "re-pinned $f:$n: ${sha:0:7} is older than ${pin:0:7} (the first commit that accepts the new name) -> ${pin:0:7}"
          fi
        done < <(grep -n -i -E "$re" "$f")
      fi
      if ! cmp -s "$f" "$tmp"; then cat "$tmp" > "$f"; changed=$((changed + 1)); hit[$i]=1; echo "rewrote $f: ${froms[$i]} -> $to"; fi
      rm -f "$tmp"
    done
  done
  # what still names a renamed repo
  left=0
  for f in "${files[@]}"; do
    for i in "${!froms[@]}"; do
      while IFS=: read -r n _; do
        [[ -n $n ]] || continue; left=$((left + 1))
        echo "NEEDS-PORT $f:$n: ${froms[$i]} -> ${tos[$i]} (the target is not admitted by the estate Actions policy: port the workflow under an admitted owner; see config/repo-renames.json)"
      done < <(grep -n -i -E "$(ref_re "${froms[$i]}")" "$f" 2> /dev/null)
    done
  done
  precondition_notes
  echo "renamed-repo-refs: $changed file(s) rewritten, $left reference(s) left that a rename cannot fix"
  ((left == 0)); exit
fi

# --- check --------------------------------------------------------------------------------------------------------------
declare -A used_exc=()
exc_n=0
if [[ -n $exceptions ]]; then
  [[ -f $exceptions ]] || die "exceptions ledger $exceptions is not a file"
  jq -e '.schema == "proven/repo-renames-exceptions/v1" and (.exceptions | type == "array")
         and (.exceptions | all(.[]; (.file | type == "string" and length > 0) and (.from | type == "string") and (.match | type == "string" and length > 0)
              and (.reason | type == "string" and length >= 20)))' "$exceptions" > /dev/null 2>&1 \
    || die "exceptions ledger $exceptions is not valid (schema proven/repo-renames-exceptions/v1; each entry needs file, from, match and a reason of at least 20 characters)"
  exc_n=$(jq '.exceptions | length' "$exceptions")
fi
bad=0 known=0
for rec in ${found[@]+"${found[@]}"}; do
  IFS=$'\t' read -r f n i text <<<"$rec"
  kind=$([[ ${adm[$i]} == true ]] && echo auto-fixable || echo needs-port)
  matched=''; hit[$i]=1
  if ((exc_n > 0)); then
    for ((k = 0; k < exc_n; k++)); do
      ef=$(jq -r ".exceptions[$k].file" "$exceptions"); efrom=$(jq -r ".exceptions[$k].from" "$exceptions"); em=$(jq -r ".exceptions[$k].match" "$exceptions")
      if [[ ${f#./} == "${ef#./}" || $f == */"$ef" ]] && [[ ${froms[$i],,} == "${efrom,,}" ]] && [[ $text == *"$em"* ]]; then matched=$k; break; fi
    done
  fi
  if [[ -n $matched ]]; then
    used_exc[$matched]=1; known=$((known + 1))
    echo "KNOWN $f:$n: ${froms[$i]} -> ${tos[$i]} [$kind] (ledger: $(jq -r ".exceptions[$matched].reason" "$exceptions" | cut -c1-120))"
  else
    bad=$((bad + 1)); echo "$f:$n: ${froms[$i]} -> ${tos[$i]} [$kind]"
  fi
done
stale=0
for ((k = 0; k < exc_n; k++)); do
  [[ -n ${used_exc[$k]:-} ]] || { stale=$((stale + 1)); echo "STALE exception $(jq -c ".exceptions[$k] | {file, from, match}" "$exceptions"): it matches no reference; remove it from the ledger"; }
done

precondition_notes
# --verify-remote: canonical-name check of every distinct owner/repo these files `uses:`
remote_bad=0
if ((verify)); then
  command -v gh > /dev/null || die "--verify-remote needs gh"
  mapfile -t used < <(for f in "${files[@]}"; do
    grep -h -i -E '^[[:space:]]*(-[[:space:]]+)?uses:[[:space:]]*["'"'"']?[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9_.-]+' "$f" 2> /dev/null \
      | sed -E "s/^[[:space:]]*(-[[:space:]]+)?uses:[[:space:]]*[\"']?([A-Za-z0-9][A-Za-z0-9-]*\/[A-Za-z0-9_.-]+).*/\2/"; done | sort -u)
  for c in ${used[@]+"${used[@]}"}; do
    out=$("${RENAMES_REMOTE_CMD:-gh}" api "repos/$c" --jq .full_name 2> "${TMPDIR:-/tmp}/renames-remote.err") || {
      if grep -q -E 'HTTP 404|Not Found' "${TMPDIR:-/tmp}/renames-remote.err"; then remote_bad=$((remote_bad + 1)); echo "REMOTE $c: no such repository (a renamed repo is reached through a redirect, which Actions does not follow)"; continue; fi
      die "cannot verify $c: $(head -c 200 "${TMPDIR:-/tmp}/renames-remote.err")"; }
    if [[ ${out,,} != "${c,,}" ]]; then remote_bad=$((remote_bad + 1)); echo "REMOTE $c: the canonical name is $out (a redirect; Actions does not follow it)"; fi
  done
fi
echo "renamed-repo-refs: ${#files[@]} file(s) read; $bad reference(s) to a renamed repository, $known known (ledger), $stale stale ledger entr$([[ $stale == 1 ]] && echo y || echo ies), $remote_bad remote mismatch(es)"
((bad == 0 && stale == 0 && remote_bad == 0))
