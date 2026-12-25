#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
#
# ci-gate-caller.sh — render and drift-check the CI / gate caller in a consumer checkout.
#
#   ci-gate-caller.sh render --suite DIR --suite-sha <40hex> --repo OWNER/NAME --checkout DIR
#                            [--skip-consumer-checker] [--context CTX]
#   ci-gate-caller.sh check  --suite DIR --checkout DIR [--repo OWNER/NAME]
#
# render  Writes <checkout>/.github/workflows/ci-gate.yml from templates/ci-gate-caller.yml AS IT
#         WAS at <suite-sha> (git show from the local suite clone DIR; no network), with
#         __CICD_SUITE_SHA__ replaced. It refuses unless profiles/ci-gate/<owner>/<name>.json (exact case first, else exactly one case-insensitive match) exists
#         at that SHA and passes validate-ci-gate-profile.sh as it was at that SHA (the reusable workflow
#         validates with its own pinned revision's validator and schema). If the
#         checkout has .github/workflows/actions.lock, the reusable caller is listed as the EMPTY
#         file-level entry  '.github/workflows/ci-gate.yml': []  with no leaf record (a leaf record
#         fails `gh actions-lock` as "Unused lockfile entry", no entry as "not-pinned"). The retired
#         pull_request_target guard caller (.github/workflows/ci-gate-tamper-guard*.yml that calls
#         the suite) and its lock entry are removed. Idempotent: a second run changes nothing.
#
#         Finally, if <checkout>/scripts/check-lock-sync.sh exists it is run from the checkout (the
#         consumer's own lock gate; never vendored or replaced). If it fails, render exits 1 with
#         `REFUSED consumer-lock-checker` and its output, leaving the written files in place for the
#         operator. --skip-consumer-checker is the deliberate override; the summary says it was skipped.
#
# check   Writes nothing. Reports drift and exits 1 when there is any. Drift kinds (printed as
#         `DRIFT <kind>: <detail>`):
#           caller-missing        no .github/workflows/ci-gate.yml
#           pin-missing           the caller has no suite pin at all
#           pin-not-40hex         a suite pin that is not a lowercase 40-hex SHA
#           pin-inconsistent      the caller's suite pins differ from each other
#           pin-unknown-to-suite  the pinned SHA is not a commit in the suite clone
#           context-refused       the gate at the pin accepts only "CI / gate" and the caller passes another name
#                                 (render refuses the same combination before writing)
#           caller-differs        the caller differs from the template AT ITS OWN PINNED SHA
#           profile-missing       (only with --repo) no valid profile at the pinned SHA
#           lock-entry-missing    actions.lock has no ci-gate.yml entry
#           lock-entry-not-empty  actions.lock has a leaf record under ci-gate.yml (must be [])
#           lock-extra-entry      actions.lock still lists a retired guard caller
#           guard-caller-leftover a retired guard caller file is still present
#
# Needs bash, git, jq, and mikefarah (Go) yq v4. Fails closed: every error is non-zero and nothing
# is treated as clean unless it was positively checked.
# Exit: 0 ok/clean; 1 refusal or drift; 2 usage or tool error; 3 untested actions.lock schema.
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd) || { echo "ci-gate-caller.sh: cannot resolve its own directory" >&2; exit 2; }
SUITE_REPO=hyperpolymath/proven-cicd-and-workflows
CALLER_REL=.github/workflows/ci-gate.yml
SELF_CALLER_REL=.github/workflows/ci-gate-caller.yml   # the suite's own caller of its own reusable
LOCK_REL=.github/workflows/actions.lock
KNOWN_LOCK_VERSIONS="v0.0.2 v0.0.3"   # same list as deonboard-workflow.sh

die()  { echo "ci-gate-caller.sh: $*" >&2; exit "${2:-1}"; }
usage() { sed -n '4,8p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2; exit 2; }

command -v git >/dev/null || die 'git required' 2
command -v jq  >/dev/null || die 'jq required' 2
yq --version 2>/dev/null | grep -q mikefarah || die 'mikefarah yq v4 required (https://github.com/mikefarah/yq); another yq is on PATH' 2

[[ $# -ge 1 ]] || usage
mode=$1; shift
[[ $mode == render || $mode == check ]] || usage
suite='' sha='' repo='' checkout='' ctx='' ctx_given=0
skip_checker=0
DEFAULT_CTX="CI / gate"
# The commit-status context the caller publishes. Same guard as ci-gate.yml (1 to 128 characters, an
# alphanumeric first, then [A-Za-z0-9._/-] with single interior spaces), so "CI/gate" and "CI / gate" pass.
valid_ctx() { local c=$1; (( ${#c} >= 1 && ${#c} <= 128 )) && [[ $c =~ ^[A-Za-z0-9]([A-Za-z0-9._/-]|\ [A-Za-z0-9._/-]){0,127}$ ]]; }
while [[ $# -gt 0 ]]; do
  if [[ $1 == --skip-consumer-checker ]]; then skip_checker=1; shift; continue; fi
  [[ $# -ge 2 ]] || die "option $1 needs a value" 2
  case $1 in
    --suite) suite=$2 ;; --suite-sha) sha=$2 ;; --repo) repo=$2 ;; --checkout) checkout=$2 ;; --context) ctx=$2; ctx_given=1 ;;
    *) die "unknown option $1" 2 ;;
  esac
  shift 2
done
[[ $ctx_given == 0 ]] || valid_ctx "$ctx" || die "--context '$ctx' is not a valid commit-status context (1-128 chars; single interior spaces)" 2
[[ $mode == render || $ctx_given == 0 ]] || die "--context is a render option; check reads the context from the caller" 2
[[ -n $suite && -d $suite ]]       || die '--suite DIR (a local clone of the suite) is required' 2
[[ -n $checkout && -d $checkout ]] || die '--checkout DIR is required and must exist' 2
git -C "$suite" rev-parse --git-dir >/dev/null 2>&1 || die "--suite $suite is not a git repository" 2
if [[ -n $repo ]]; then
  [[ $repo =~ ^[A-Za-z0-9][A-Za-z0-9._-]*/[A-Za-z0-9][A-Za-z0-9._-]*$ && $repo != *..* ]] \
    || die "--repo '$repo' is not OWNER/NAME" 2
fi
is_sha() { [[ $1 =~ ^[0-9a-f]{40}$ ]]; }

TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
wf_dir="$checkout/.github/workflows"
caller="$checkout/$CALLER_REL"
lock="$checkout/$LOCK_REL"

# True when the reusable AS IT WAS at $1 refuses every context but DEFAULT_CTX: a caller pinned there with another
# name gets no verdict at all. Read from the pinned revision, so an older pin keeps its legacy name.
pin_fixes_name() {
  git -C "$suite" show "$1:.github/workflows/ci-gate.yml" > "$TMP/reusable.yml" 2>/dev/null || return 1
  # shellcheck disable=SC2016  # the literal text of the guard, not an expansion
  grep -qF '"$CONTEXT" == "CI / gate"' "$TMP/reusable.yml"
}

# Template as it was at $1, with the pin substituted, into $2. Returns non-zero when absent.
render_template() {
  local at=$1 out=$2 c=${3:-$DEFAULT_CTX}
  git -C "$suite" cat-file -e "${at}^{commit}" 2>/dev/null || return 3
  git -C "$suite" show "${at}:templates/ci-gate-caller.yml" > "$out.raw" 2>/dev/null || return 4
  grep -q '__CICD_SUITE_SHA__' "$out.raw" || return 5
  sed "s/__CICD_SUITE_SHA__/$at/g; s|context: \"$DEFAULT_CTX\"|context: \"$c\"|g" "$out.raw" > "$out"
  ! grep -q '__CICD_SUITE_SHA__' "$out" || return 5
}
# Profile for $2 (any case of owner/name; exact case first, then exactly one case-insensitive match) at $1 into $3, validated with the validator and schema AS THEY WERE at $1 (the
# reusable workflow validates with the files at its own pinned SHA). 0 valid; 1 missing or invalid;
# a pinned revision without the validator is a refusal too.
profile_ok() {
  local at=$1 r=$2 out=$3 c=${4:-$DEFAULT_CTX} v=$TMP/validator-$1 m n
  PROFILE_AMBIGUOUS=
  if ! git -C "$suite" show "${at}:profiles/ci-gate/${r}.json" > "$out" 2>/dev/null; then
    # GitHub owner and repository names are case-insensitive. The exact-case path is tried first; only when it
    # is missing is the pinned tree listed (local, no network) and compared in lowercase. Exactly one match is
    # used; none is a plain miss; two or more are ambiguous and refuse (PROFILE_AMBIGUOUS names them).
    m=$(git -C "$suite" ls-tree -r --name-only "$at" -- profiles/ci-gate/ 2>/dev/null | LC_ALL=C awk -v w="profiles/ci-gate/${r,,}.json" 'tolower($0) == w') || return 1
    n=$(grep -c . <<<"$m" || true)
    if [[ $n -gt 1 ]]; then PROFILE_AMBIGUOUS=$(tr '\n' ' ' <<<"$m"); return 1; fi
    [[ $n -eq 1 ]] || return 1
    git -C "$suite" show "${at}:$m" > "$out" 2>/dev/null || return 1
  fi
  if [[ ! -d $v ]]; then
    mkdir -p "$v/scripts" "$v/profiles/ci-gate" || return 1
    git -C "$suite" show "${at}:scripts/validate-ci-gate-profile.sh" > "$v/scripts/validate-ci-gate-profile.sh" 2>/dev/null \
      && git -C "$suite" show "${at}:profiles/ci-gate/validate.jq" > "$v/profiles/ci-gate/validate.jq" 2>/dev/null \
      || { rm -rf "$v"; return 1; }
  fi
  bash "$v/scripts/validate-ci-gate-profile.sh" "$out" "$r" "$c" >/dev/null 2>&1 || return 1
}
# True when workflow file $1 has a job whose `uses:` is the suite's tamper-guard reusable (block or
# flow style; parsed, not grepped). An unparseable file is an error, not "no".
calls_guard() {
  local u
  u=$(yq -r '(.jobs // {}) | to_entries | .[] | .value.uses // ""' "$1") || die "cannot parse $1" 2
  # GitHub resolves owner and repository case-insensitively; the workflow path stays case-sensitive.
  local line prefix rest
  while IFS= read -r line; do
    prefix=${line%%/.github/*}; rest=${line#*/.github/}
    [[ $line == */.github/* && ${prefix,,} == "${SUITE_REPO,,}" ]] || continue
    [[ $rest =~ ^workflows/ci-gate-tamper-guard\.ya?ml@ ]] && return 0
  done <<<"$u"
  return 1
}
# Retired guard callers present on disk: files named ci-gate-tamper-guard*.yml|yaml that call the suite.
guard_files() {
  local f
  for f in "$wf_dir"/ci-gate-tamper-guard*.yml "$wf_dir"/ci-gate-tamper-guard*.yaml; do
    [[ -f $f ]] || continue
    if calls_guard "$f"; then echo "$f"; fi
  done
  return 0
}
# Lock keys of retired guard callers: guard-named keys whose file is gone, or still calls the suite.
# A guard-named file that does NOT call the suite keeps its record.
retired_lock_keys() {
  local k keys
  keys=$(yq '.workflows | keys | .[] | select(test("^\\.github/workflows/ci-gate-tamper-guard[^/]*\\.ya?ml$"))' "$lock") || die "cannot read workflow keys of $lock" 3
  while IFS= read -r k; do
    [[ -n $k ]] || continue
    if [[ ! -f $checkout/$k ]] || calls_guard "$checkout/$k"; then echo "$k"; fi
  done <<<"$keys"
}
# collect ARRAY FUNCTION: fill ARRAY with FUNCTION's lines. Runs outside process substitution so a
# failure inside FUNCTION (an unparseable workflow) stops the script instead of reading as "none".
collect() {
  local -n _arr=$1; local out
  out=$("$2") || die "cannot inspect workflows ($2 failed); nothing was concluded" 2
  _arr=(); [[ -z $out ]] || mapfile -t _arr <<<"$out"
}
lock_check_schema() {
  local v
  v=$(yq '.version' "$lock") || die "$lock is unreadable" 3
  case " $KNOWN_LOCK_VERSIONS " in *" $v "*) ;; *) die "actions.lock schema '$v' is untested (tested: $KNOWN_LOCK_VERSIONS)" 3 ;; esac
  [[ $(yq '.workflows | tag' "$lock") == '!!map' ]] || die "$lock has no workflows map" 3
}
lock_state() { # ci-gate.yml entry: absent | empty | leaf (a yq error is an error, never "absent")
  local has val
  has=$(w=$CALLER_REL yq '.workflows | has(strenv(w))' "$lock") || die "cannot read $lock" 3
  if [[ $has != true ]]; then echo absent; return 0; fi
  val=$(w=$CALLER_REL yq -o=json -I0 '.workflows[strenv(w)]' "$lock") || die "cannot read $lock" 3
  if [[ $val == '[]' ]]; then echo empty; else echo leaf; fi
}

# ------------------------------------------------------------------------------------------ render
if [[ $mode == render ]]; then
  [[ -n $sha && -n $repo ]] || die 'render needs --suite-sha and --repo' 2
  is_sha "$sha" || die "--suite-sha must be a lowercase 40-hex commit SHA, got '$sha'"
  render_template "$sha" "$TMP/caller.yml" "${ctx:-$DEFAULT_CTX}" || {
    case $? in
      3) die "suite commit $sha not found in $suite" ;;
      4) die "templates/ci-gate-caller.yml does not exist at $sha" ;;
      *) die "template at $sha has no __CICD_SUITE_SHA__ placeholder" ;;
    esac
  }
  if [[ ${ctx:-$DEFAULT_CTX} != "$DEFAULT_CTX" ]] && pin_fixes_name "$sha"; then
    die "the gate at $sha accepts only '$DEFAULT_CTX', not '$ctx'; refusing to render a gate that would produce no verdict"
  fi
  profile_ok "$sha" "$repo" "$TMP/profile.json" "${ctx:-$DEFAULT_CTX}" \
    || die "${PROFILE_AMBIGUOUS:+ambiguous profile for $repo at $sha: ${PROFILE_AMBIGUOUS}differ only in case; }profiles/ci-gate/$repo.json is missing or invalid at $sha; refusing to render a gate that would fail closed"
  [[ ! -f $lock ]] || lock_check_schema   # refuse an untested lock before anything is written
  collect guards guard_files              # inspect every guard-named workflow before anything is written
  retired=(); [[ ! -f $lock ]] || collect retired retired_lock_keys
  mkdir -p "$wf_dir" || die "cannot create $wf_dir"
  changes=()
  if [[ -f $caller ]] && cmp -s "$TMP/caller.yml" "$caller"; then
    changes+=("unchanged: $CALLER_REL (pin ${sha:0:12})")
  else
    if ! { cp "$TMP/caller.yml" "$caller.tmp.$$" && mv "$caller.tmp.$$" "$caller"; }; then
      rm -f -- "$caller.tmp.$$"; die "cannot write $caller"
    fi
    changes+=("wrote: $CALLER_REL (pin ${sha:0:12})")
  fi

  if [[ -f $lock ]]; then
    # Retired guard callers: drop their lock entries (deonboard prunes now-unreferenced dependencies).
    for rel in "${retired[@]}"; do
      bash "$ROOT/scripts/deonboard-workflow.sh" "$checkout" "$rel" >/dev/null
      changes+=("removed lock entry: $rel")
    done
    st=$(lock_state) || die "cannot read lock state" 3
    case $st in
      empty) changes+=("unchanged: $LOCK_REL has '$CALLER_REL': []") ;;
      leaf)
        bash "$ROOT/scripts/deonboard-workflow.sh" "$checkout" "$CALLER_REL" >/dev/null
        changes+=("replaced leaf record under $CALLER_REL in $LOCK_REL") ;;
    esac
    st=$(lock_state) || die "cannot read lock state" 3
    if [[ $st == absent ]]; then
      # Insert at its sorted position among the existing keys; no other key moves.
      all_keys=$(yq '.workflows | keys | .[]' "$lock") || die "cannot read workflow keys of $lock" 3
      i=0
      while IFS= read -r k; do
        [[ -n $k ]] || continue
        # LC_ALL=C byte order, the order gh actions-lock writes
        [[ $(printf '%s\n%s\n' "$k" "$CALLER_REL" | LC_ALL=C sort | head -1) == "$k" && $k != "$CALLER_REL" ]] && i=$((i+1)) || break
      done <<<"$all_keys"
      w=$CALLER_REL n=$i yq -i -I4 '
        .workflows = (
          ((.workflows | to_entries) as $e
           | ($e | .[0:(env(n) | tonumber)]) + [{"key": strenv(w), "value": []}] + ($e | .[(env(n) | tonumber):]))
          | from_entries)
        | (.workflows[strenv(w)] | key) style="single"' "$lock"
      changes+=("added '$CALLER_REL': [] to $LOCK_REL")
    fi
    st=$(lock_state) || die "cannot read lock state" 3
    [[ $st == empty ]] || die "internal: lock entry for $CALLER_REL is not the empty entry after edit" 1
  else
    changes+=("no $LOCK_REL: lock not touched")
  fi
  for g in "${guards[@]}"; do
    rm -f -- "$g"; changes+=("removed retired guard caller: ${g#"$checkout"/}")
  done
  cc=$checkout/scripts/check-lock-sync.sh; cc_rc=0
  if [[ -f $cc ]]; then
    if [[ $skip_checker -eq 1 ]]; then
      changes+=("SKIPPED consumer lock checker scripts/check-lock-sync.sh (--skip-consumer-checker)")
    else
      cc_out=$(cd "$checkout" && bash scripts/check-lock-sync.sh 2>&1) || cc_rc=$?
      [[ $cc_rc -ne 0 ]] || changes+=("consumer lock checker scripts/check-lock-sync.sh passed")
    fi
  fi
  printf 'ci-gate-caller render %s @ %s\n' "$repo" "$sha"
  printf '  %s\n' "${changes[@]}"
  if [[ $cc_rc -ne 0 ]]; then
    echo "REFUSED consumer-lock-checker: scripts/check-lock-sync.sh exited $cc_rc; the files above were written and are left in place" >&2
    printf '%s\n' "$cc_out" >&2
    exit 1
  fi
  exit 0
fi

# ------------------------------------------------------------------------------------------- check
drift=0
flag() { echo "DRIFT $1: $2"; drift=1; }
collect guards guard_files
for g in "${guards[@]}"; do flag guard-caller-leftover "${g#"$checkout"/} still calls the suite's tamper guard"; done

# The suite's OWN repository: .github/workflows/ci-gate.yml is the reusable itself, not a caller, so there is no
# suite pin and no lock entry to find. Its caller is , and it must call the reusable LOCALLY
# (a self-pin would be a second pin to drift: see the header of that file).
self=0; [[ -n $repo && $repo == "$SUITE_REPO" ]] && self=1
if ((self)); then
  sc=$checkout/$SELF_CALLER_REL
  if [[ ! -f $sc ]]; then
    flag self-caller-missing "$SELF_CALLER_REL does not exist"
  else
    uses_all=$(sed -nE "s#^[[:space:]]*(-[[:space:]]+)?uses:[[:space:]]*['\"]?([^[:space:]'\"#]+).*#\2#p" "$sc") || die "cannot read $sc" 2
    if [[ -z $uses_all ]]; then flag self-caller-not-local "$SELF_CALLER_REL has no uses: line"
    elif grep -qvxF "./.github/workflows/ci-gate.yml" <<<"$uses_all"; then
      flag self-caller-not-local "$SELF_CALLER_REL calls something other than ./.github/workflows/ci-gate.yml: $(grep -vxF "./.github/workflows/ci-gate.yml" <<<"$uses_all" | sort -u | tr '\n' ' ')"
    fi
  fi
elif [[ ! -f $caller ]]; then
  flag caller-missing "$CALLER_REL does not exist"
else
  pins_txt=$(sed -nE "s#^[[:space:]]*(-[[:space:]]+)?uses:[[:space:]]*['\"]?$SUITE_REPO/\.github/workflows/ci-gate\.yml@([^[:space:]'\"#]+).*#\2#p" "$caller" | sort -u) || die "cannot read $caller" 2
  mapfile -t pins <<<"$pins_txt"; [[ -n $pins_txt ]] || pins=()
  if [[ ${#pins[@]} -eq 0 ]]; then
    flag pin-missing "$CALLER_REL has no 'uses: $SUITE_REPO/.github/workflows/ci-gate.yml@<sha>'"
  elif [[ ${#pins[@]} -gt 1 ]]; then
    flag pin-inconsistent "multiple suite pins: ${pins[*]}"
  elif ! is_sha "${pins[0]}"; then
    flag pin-not-40hex "'${pins[0]}' is not a lowercase 40-hex SHA"
  else
    pin=${pins[0]}
    # The context is a per-repository value (a legacy repository whose ruleset still spells it "CI/gate"): read it from the
    # caller itself, require ONE valid value, and compare against the template rendered with that value.
    cctx=$DEFAULT_CTX
    ctx_txt=$(sed -nE 's/^[[:space:]]*context:[[:space:]]*"([^"]*)"[[:space:]]*(#.*)?$/\1/p' "$caller" | sort -u) || die "cannot read $caller" 2
    if [[ -n $ctx_txt ]]; then
      if [[ $(wc -l <<<"$ctx_txt") -gt 1 ]]; then flag context-inconsistent "$CALLER_REL carries different contexts: $(tr '\n' '|' <<<"$ctx_txt")"
      elif ! valid_ctx "$ctx_txt"; then flag context-invalid "'$ctx_txt' is not a valid commit-status context"
      else cctx=$ctx_txt; fi
    fi
    if [[ $cctx != "$DEFAULT_CTX" ]] && pin_fixes_name "$pin"; then
      flag context-refused "the gate at pin ${pin:0:12} accepts only '$DEFAULT_CTX', not '$cctx': it would produce no verdict"
    fi
    if render_template "$pin" "$TMP/expected.yml" "$cctx"; then
      cmp -s "$TMP/expected.yml" "$caller" || flag caller-differs "$CALLER_REL differs from templates/ci-gate-caller.yml at its own pin ${pin:0:12}"
    else
      case $? in
        3) flag pin-unknown-to-suite "pin $pin is not a commit in the suite clone $suite" ;;
        *) flag pin-unknown-to-suite "no usable templates/ci-gate-caller.yml at pin $pin" ;;
      esac
    fi
    if [[ -n $repo ]]; then
      profile_ok "$pin" "$repo" "$TMP/profile.json" "$cctx" || flag profile-missing "${PROFILE_AMBIGUOUS:+ambiguous profile (${PROFILE_AMBIGUOUS}differ only in case): }profiles/ci-gate/$repo.json missing or invalid at pin ${pin:0:12}"
    fi
  fi
fi

if [[ -f $lock ]]; then
  lock_check_schema
  st=$(lock_state) || die "cannot read lock state" 3
  # In the suite itself the reusable is not a caller: its lock state is not drift.
  ((self)) && st=empty
  case $st in
    absent) flag lock-entry-missing "$LOCK_REL has no '$CALLER_REL' entry (gh actions-lock: not-pinned)" ;;
    leaf)   flag lock-entry-not-empty "$LOCK_REL has a leaf record under '$CALLER_REL'; it must be [] (gh actions-lock: Unused lockfile entry)" ;;
  esac
  collect retired retired_lock_keys
  for k in "${retired[@]}"; do
    flag lock-extra-entry "$LOCK_REL lists retired guard caller '$k'"
  done
else
  echo "note: no $LOCK_REL; lock checks not run"
fi
[[ -n $repo ]] || echo "note: no --repo; profile check not run"
if [[ $drift -eq 0 ]]; then echo "clean: $checkout"; exit 0; fi
exit 1
