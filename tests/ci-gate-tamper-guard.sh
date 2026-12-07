#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# Offline controls for the gate tamper guard: which files are gate files, the label logic, fail-closed
# errors, the CI/gate-tamper-guard publisher (Silence, Firing, a mutant per guard), and static guards
# showing that no workflow uses pull_request_target any more. `gh` is a fake driven by canned files.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
GUARD="$ROOT/scripts/ci-gate-tamper-guard.sh"
STATUS="$ROOT/scripts/ci-gate-tamper-status.sh"
GATE_WF="$ROOT/.github/workflows/ci-gate.yml"
SWEEP="$ROOT/scripts/ci-gate-sweep.sh"
PASS=0; FAIL=0
ok() { printf '  ok   %s\n' "$1"; PASS=$((PASS+1)); }
bad() { printf '  FAIL %s\n' "$1"; FAIL=$((FAIL+1)); }
chk() { [ "$2" = "$3" ] && ok "$1" || bad "$1: got '$2', expected '$3'"; }
WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT
D="$WORK/gh"; mkdir -p "$D/bin"
cat > "$D/bin/gh" <<'GH'
#!/usr/bin/env bash
D=${FAKEGH_DIR:?}
args="$*"; jqarg=''; prev=''
for a in "$@"; do [[ $prev == --jq ]] && jqarg=$a; prev=$a; done
case $args in
  *"/pulls?state=open"*)  echo "$args" >> "$D/pulls.calls"
    [[ ! -f $D/failpulls ]] || { echo "gh: HTTP 500 (pulls)" >&2; exit 1; }; jq -c "$jqarg" "$D/pulls.json" ;;
  *"/pulls/"*"/files"*)  [[ ! -f $D/failfiles ]] || { echo "gh: HTTP 500" >&2; exit 1; }; jq -c "$jqarg" "$D/files.json" ;;
  *"/issues/"*"/events"*) [[ ! -f $D/failevents ]] || { echo "gh: HTTP 500" >&2; exit 1; }; jq -c "$jqarg" "$D/events.json" ;;
  *"/collaborators/"*"/permission"*)
    [[ ! -f $D/failperm ]] || { echo "gh: HTTP 500" >&2; exit 1; }
    u=${args#*/collaborators/}; u=${u%%/*}; echo "$u" >> "$D/perm.reads"
    p=$(jq -r --arg u "$u" '.[$u] // empty' "$D/perms.json") && [[ -n $p ]] || { echo "gh: HTTP 404" >&2; exit 1; }
    echo "$p" ;;
  *"/pulls/"*"/commits"*) [[ ! -f $D/failcommits ]] || { echo "gh: HTTP 500" >&2; exit 1; }; jq -r "$jqarg" "$D/commits.json" ;;
  *"/pulls/"[0-9]*) [[ ! -f $D/failhead ]] || { echo "gh: HTTP 500 (pull)" >&2; exit 1; }
    n=${args#*/pulls/}; n=${n%%[!0-9]*}; jq -r --arg n "$n" --arg d "${FAKE_HEAD:-}" '.[$n] // $d' "$D/heads.json" ;;
  *"-X POST"*"/statuses/"*)
    [[ ! -f $D/failpost ]] || { echo "gh: HTTP 500 (post)" >&2; exit 1; }
    st=''; ds=''; cx=''
    for a in "$@"; do case $a in state=*) st=${a#state=} ;; description=*) ds=${a#description=} ;; context=*) cx=${a#context=} ;; esac; done
    printf '%s\t%s\t%s\n' "$cx" "$st" "$ds" >> "$D/posts.log" ;;
  *"/commits/"*"/status?per_page=100"*)
    [[ ! -f $D/failstatus ]] || { echo "gh: HTTP 500 (status)" >&2; exit 1; }
    [[ -f $D/standing ]] && cat "$D/standing"; exit 0 ;;
  *) echo "fake gh: unexpected call: $args" >&2; exit 1 ;;
esac
GH
chmod +x "$D/bin/gh"
files() { printf '%s\n' "$@" | jq -R '{filename: .}' | jq -s . > "$D/files.json"; }
events() { printf '%s\n' "$@" | jq -R 'split(" ") | {event: .[0], label: {name: .[1]}, created_at: .[2], actor: (if (.[3] // "boss") == "none" then null else {login: (.[3] // "boss")} end)}' | jq -s . > "$D/events.json"; }
commits() { printf '%s\n' "$@" | jq -R '{commit: {committer: {date: .}}}' | jq -s . > "$D/commits.json"; }
reset() { rm -f "$D"/fail* "$D/perm.reads"; printf '{"boss":"admin","dev":"write","mnt":"maintain","rdr":"read"}' > "$D/perms.json"; files README.adoc; events; commits 2026-11-17T10:00:00Z; }
run() { OUT=$(env PATH="$D/bin:$PATH" FAKEGH_DIR="$D" REPO=o/r PR_NUMBER=7 "$@" bash "$GUARD" 2>&1); RC=$?; }

echo "== which files are gate files =="
for f in .github/workflows/ci-gate.yml .github/workflows/ci-gate-caller.yml .github/workflows/ci-gate-tamper-guard.yml .github/workflows/ci-gate.yaml \
         scripts/check-required-contexts.sh scripts/ci-gate-verdict.sh scripts/ci-gate-tamper-guard.sh scripts/validate-ci-gate-profile.sh \
         templates/ci-gate-caller.yml profiles/ci-gate/hyperpolymath/mathesis.json profiles/ci-gate/validate.jq; do
  bash "$GUARD" --match "$f" > /dev/null && ok "gate file: $f" || bad "not recognised as a gate file: $f"
done
for f in .github/workflows/ci.yml .github/workflows/actions.lock .github/workflows/rust-ci.yml scripts/build.sh scripts/check-required.sh \
         docs/CI-GATE.adoc README.adoc src/ci-gate.yml profiles/other/x.json workflows/ci-gate.yml; do
  bash "$GUARD" --match "$f" > /dev/null && bad "wrongly a gate file: $f" || ok "not a gate file: $f"
done

echo "== no gate file touched: pass, no label needed =="
reset; files README.adoc src/main.rs; run
chk "ordinary pull request: exit 0" "$RC" 0
echo "== gate file touched =="
reset; files README.adoc .github/workflows/ci-gate.yml; run
chk "no label: exit 1" "$RC" 1
chk "no label: names the file and the owner-only rule" "$(grep -c "ci-gate.yml.*not applied.*Only the repository owner.*agents must not" <<<"$OUT")" 1
reset; files scripts/ci-gate-publish.sh; events "labeled gate-change-approved 2026-11-17T11:00:00Z"; commits 2026-11-17T10:00:00Z; run
chk "label applied after the newest commit: exit 0" "$RC" 0
reset; files scripts/ci-gate-publish.sh; events "labeled gate-change-approved 2026-11-17T09:00:00Z"; commits 2026-11-17T10:00:00Z; run
chk "label older than the newest commit: exit 1 (re-apply after every push)" "$RC" 1
chk "label older than the newest commit: says re-apply" "$(grep -c 're-apply it after every push' <<<"$OUT")" 1
reset; files scripts/ci-gate-publish.sh; events "labeled gate-change-approved 2026-11-17T11:00:00Z"; commits 2026-11-17T10:00:00Z 2026-11-17T11:30:00Z; run
chk "a later commit after the label clears it: exit 1" "$RC" 1
reset; files scripts/ci-gate-publish.sh; events "labeled gate-change-approved 2026-11-17T11:00:00Z" "unlabeled gate-change-approved 2026-11-17T11:05:00Z"; run
chk "labeled then unlabeled: exit 1" "$RC" 1
reset; files scripts/ci-gate-publish.sh; events "labeled gate-change-approved 2026-11-17T09:00:00Z" "unlabeled gate-change-approved 2026-11-17T09:05:00Z" "labeled gate-change-approved 2026-11-17T12:00:00Z"; run
chk "labeled, unlabeled, labeled again after the commit: exit 0" "$RC" 0
reset; files scripts/ci-gate-publish.sh; events "labeled other-label 2026-11-17T11:00:00Z"; run
chk "some other label: exit 1" "$RC" 1
reset; files scripts/ci-gate-publish.sh; events "labeled gate-change-approved 2026-11-17T11:00:00Z"; commits 2026-11-17T10:00:00Z; run APPROVAL_LABEL=custom-label
chk "the label name is configurable and the default label is then not enough: exit 1" "$RC" 1
reset; files scripts/ci-gate-publish.sh; events "labeled gate-change-approved 2026-11-17T11:00:00Z"; commits 2026-11-17T10:00:00Z; run
chk "label time equal to commit time is not enough (strictly after)" "$( commits 2026-11-17T11:00:00Z; run; echo $RC)" 1
echo "== the label counts only if its latest labeled event was by an admin =="
LBL="labeled gate-change-approved 2026-11-17T11:00:00Z"
reset; files scripts/ci-gate-publish.sh; events "$LBL boss"; run
chk "admin actor, label after the newest commit: exit 0" "$RC" 0
chk "admin actor: the permission endpoint was read for that login" "$(cat "$D/perm.reads")" boss
reset; files scripts/ci-gate-publish.sh; events "$LBL dev"; run
chk "write actor: exit 1" "$RC" 1
chk "write actor: says not admin and names the actor and permission" "$(grep -c "applied by 'dev' whose repository permission is 'write', not admin" <<<"$OUT")" 1
reset; files scripts/ci-gate-publish.sh; events "$LBL mnt"; run
chk "maintain actor: exit 1" "$RC" 1
chk "maintain actor: says not admin" "$(grep -c "permission is 'maintain', not admin" <<<"$OUT")" 1
reset; files scripts/ci-gate-publish.sh; events "$LBL rdr"; run
chk "read actor: exit 1" "$RC" 1
reset; files scripts/ci-gate-publish.sh; events "$LBL boss"; : > "$D/failperm"; run
chk "permission API error: exit 1" "$RC" 1
chk "permission API error: says no verdict" "$(grep -c 'could not read the repository permission of .boss.; no verdict' <<<"$OUT")" 1
reset; files scripts/ci-gate-publish.sh; events "$LBL stranger"; run
chk "actor unknown to the permission API (404): exit 1" "$RC" 1
reset; files scripts/ci-gate-publish.sh; events "$LBL none"; run
chk "no actor on the event (deleted account): exit 1" "$RC" 1
chk "no actor: never calls the permission endpoint" "$(cat "$D/perm.reads" 2>/dev/null | grep -c . || true)" 0
reset; files scripts/ci-gate-publish.sh; events "$LBL ../../x"; run
chk "a login that is not a login is refused before any URL is built" "$RC/$(cat "$D/perm.reads" 2>/dev/null | grep -c . || true)" "1/0"
reset; files scripts/ci-gate-publish.sh; events "labeled gate-change-approved 2026-11-17T09:00:00Z dev" "unlabeled gate-change-approved 2026-11-17T09:30:00Z boss" "labeled gate-change-approved 2026-11-17T11:00:00Z boss"; run
chk "the LATEST labeled event decides: an earlier write actor does not matter" "$RC" 0
reset; files scripts/ci-gate-publish.sh; events "labeled gate-change-approved 2026-11-17T09:00:00Z boss" "unlabeled gate-change-approved 2026-11-17T09:30:00Z boss" "labeled gate-change-approved 2026-11-17T11:00:00Z dev"; run
chk "the LATEST labeled event decides: an earlier admin does not rescue a later write actor" "$RC" 1
reset; files scripts/ci-gate-publish.sh; events "labeled gate-change-approved 2026-11-17T09:00:00Z boss"; commits 2026-11-17T10:00:00Z; run
chk "admin label older than the newest commit: still exit 1" "$RC" 1
reset; files README.adoc; events "$LBL dev"; run
chk "no gate file touched: the permission endpoint is not even read" "$RC/$(cat "$D/perm.reads" 2>/dev/null | grep -c . || true)" "0/0"

echo "-- a rename counts through its old name --"
printf '%s\n' '[{"filename":"docs/x.adoc","previous_filename":".github/workflows/ci-gate.yml"}]' > "$D/files.json"; events; run
chk "renamed away from a gate file: exit 1" "$RC" 1
echo "== errors fail closed =="
reset; files .github/workflows/ci-gate.yml; : > "$D/failfiles"; run
chk "files API error: exit 1" "$RC" 1
reset; files .github/workflows/ci-gate.yml; : > "$D/failevents"; run
chk "events API error on a gate-file PR: exit 1" "$RC" 1
reset; files .github/workflows/ci-gate.yml; events "labeled gate-change-approved 2026-11-17T11:00:00Z"; : > "$D/failcommits"; run
chk "commits API error: exit 1" "$RC" 1
reset; run PR_NUMBER=abc
chk "bad PR number: exit 1" "$RC" 1
reset; files README.adoc; run REPO=example/.github
chk "dot-prefixed repository: exit 0" "$RC" 0
reset; files README.adoc; run REPO=example/.github-private
chk "dot-prefixed name with more: exit 0" "$RC" 0
for coordinate in /repo owner/ owner/repo/extra owner//repo -owner/repo 'owner/repo?x' a/. a/.. ../x /x a/b/c; do
  reset; run REPO="$coordinate"
  chk "malformed coordinate $coordinate: exit 1" "$RC" 1
done
reset; run REPO=notacoordinate
chk "bad repo: exit 1" "$RC" 1
reset; run APPROVAL_LABEL='a b;c'
chk "bad label name: exit 1" "$RC" 1
reset; seq 1 3000 | sed 's|^|f|' > /dev/null; jq -n '[range(0;3000) | {filename: ("f" + tostring)}]' > "$D/files.json"; run
chk "3000 changed files cannot be checked: exit 1" "$RC" 1
reset; jq -n '[range(0;2999) | {filename: ("f" + tostring), previous_filename: ("old" + tostring)}]' > "$D/files.json"; run
chk "2999 renamed files count once each: exit 0" "$RC" 0
jq '.[0].previous_filename = "scripts/ci-gate-publish.sh"' "$D/files.json" > "$D/renamed.json"; mv "$D/renamed.json" "$D/files.json"; run
chk "old protected path still detected among 2999 renames" "$RC/$(grep -c "scripts/ci-gate-publish.sh.*not applied" <<< "$OUT")" "1/1"
reset; jq -n '[range(0;3000) | {filename: ("f" + tostring), previous_filename: ("old" + tostring)}]' > "$D/files.json"; run
chk "3000 renamed files reach the API record limit: exit 1" "$RC" 1
reset; files .github/workflows/ci-gate.yml; events "labeled gate-change-approved 2026-11-17T11:00:00Z"; : > "$D/commits.json"; echo '[]' > "$D/commits.json"; run
chk "no commits listed: exit 1" "$RC" 1
chk "the guard never applies a label: it calls only read endpoints" "$(grep -c -- '-X \(POST\|PUT\|PATCH\|DELETE\)\|--method' "$GUARD")" 0

echo "== the guard's result file: the one channel for its verdict =="
gres() { # [VAR=value ...] -> RC, OUT, GR (the result file's contents, or 'none')
  rm -f "$D/gres.json"
  OUT=$(env PATH="$D/bin:$PATH" FAKEGH_DIR="$D" REPO=o/r PR_NUMBER=7 GUARD_RESULT="$D/gres.json" "$@" bash "$GUARD" 2>&1); RC=$?
  GR=$(cat "$D/gres.json" 2> /dev/null || echo none)
}
reset; files README.adoc; gres
chk "clean PR: verdict ok, no paths" "$RC $GR" '0 {"verdict":"ok","paths":[]}'
reset; files scripts/ci-gate-publish.sh; gres
chk "gate file, no label: verdict unapproved with the path" "$RC $GR" '1 {"verdict":"unapproved","paths":["scripts/ci-gate-publish.sh"]}'
reset; files scripts/ci-gate-publish.sh; events "labeled gate-change-approved 2026-11-17T11:00:00Z"; gres
chk "gate file, admin label after the newest commit: verdict approved (exit 0), the path is kept" "$RC $GR" '0 {"verdict":"approved","paths":["scripts/ci-gate-publish.sh"]}'
reset; files scripts/ci-gate-publish.sh; events "labeled gate-change-approved 2026-11-17T11:00:00Z dev"; gres
chk "write-permission actor: unapproved, not an error" "$RC $(jq -r .verdict <<< "$GR")" "1 unapproved"
reset; files scripts/ci-gate-publish.sh; events "labeled gate-change-approved 2026-11-17T09:00:00Z"; gres
chk "label older than the newest commit: unapproved" "$RC $(jq -r .verdict <<< "$GR")" "1 unapproved"
reset; files scripts/ci-gate-publish.sh; events "labeled gate-change-approved 2026-11-17T11:00:00Z boss"; : > "$D/failperm"; gres
chk "the permission read fails: error (fail closed), not unapproved" "$RC $GR" '1 {"verdict":"error","paths":[]}'
reset; files scripts/ci-gate-publish.sh; : > "$D/failevents"; gres
chk "the label events cannot be read: error" "$RC $(jq -r .verdict <<< "$GR")" "1 error"
reset; files scripts/ci-gate-publish.sh; : > "$D/failfiles"; gres
chk "the changed files cannot be read: error" "$RC $(jq -r .verdict <<< "$GR")" "1 error"
reset; gres PR_NUMBER=abc
chk "a bad PR number: error" "$RC $(jq -r .verdict <<< "$GR")" "1 error"
reset; printf '%s\n' '[{"filename":"a/.github/workflows/ci-gate.yml"},{"filename":"scripts/ci-gate-x\n.sh"}]' > "$D/files.json"; gres
chk "a file name with a newline cannot be split into harmless pieces: error (fail closed)" "$RC $(jq -r .verdict <<< "$GR")" "1 error"
reset; files .github/workflows/ci-gate.yml; gres GUARD_RESULT=/nonexistent/dir/result.json
chk "an unwritable result file does not change the exit code (the caller then finds no result: fail closed)" "$RC" 1
reset; files .github/workflows/ci-gate.yml; gres GUARD_RESULT=
chk "no GUARD_RESULT: the guard behaves as before (exit 1, nothing written)" "$RC" 1

echo "== every workflow the profile names is a gate file =="
PROF="$WORK/prof.json"; printf '{"checks":[{"job":"Build","workflow":".github/workflows/build.yml"},{"job":"Test","workflow":".github/workflows/test.yml"},{"job":"Lint","workflow":".github/workflows/test.yml"}],"repository":"o/r","schema_version":2}' > "$PROF"
for f in .github/workflows/build.yml .github/workflows/test.yml; do
  PROFILE="$PROF" bash "$GUARD" --match "$f" > /dev/null && ok "profile workflow is protected: $f" || bad "profile workflow not protected: $f"
done
for f in .github/workflows/other.yml .github/workflows/build.yml.bak 'x/.github/workflows/build.yml'; do
  PROFILE="$PROF" bash "$GUARD" --match "$f" > /dev/null && bad "wrongly protected: $f" || ok "not protected: $f"
done
bash "$GUARD" --match .github/workflows/build.yml > /dev/null && bad "without PROFILE the profile's workflows are protected" || ok "control: without PROFILE only the static list applies"
printf '{"checks":[{"job":"B","workflow":".github/workflows/*.yml"}],"repository":"o/r","schema_version":2}' > "$WORK/glob.json"
PROFILE="$WORK/glob.json" bash "$GUARD" --match .github/workflows/anything.yml > /dev/null && bad "a profile path was used as a glob" || ok "a profile path is compared literally, never as a glob"
reset; files .github/workflows/build.yml; gres PROFILE="$PROF"
chk "a PR that rewrites a profile's producer workflow is unapproved with that path" "$RC $GR" '1 {"verdict":"unapproved","paths":[".github/workflows/build.yml"]}'
reset; files .github/workflows/build.yml; gres
chk "control: the same PR without PROFILE is not noticed (the gap this closes)" "$RC" 0
for bad_profile in '{"checks":[]}' 'not json' '{"checks":[{"job":"x"}]}' '{"checks":[{"workflow":""}]}' '{"checks":{"a":1}}'; do
  printf '%s' "$bad_profile" > "$WORK/badprof.json"; reset; files README.adoc; gres PROFILE="$WORK/badprof.json"
  chk "a profile the guard cannot read ($bad_profile): error, even for an ordinary PR" "$RC $(jq -r .verdict <<< "$GR")" "1 error"
done
reset; files README.adoc; gres PROFILE="$WORK/missing.json"
chk "a missing profile: error" "$RC $(jq -r .verdict <<< "$GR")" "1 error"

echo "== ci-gate-tamper-status.sh returns a verdict through a result file and posts nothing =="
SHA=$(printf 'b%.0s' $(seq 40))
MOVED=$(printf 'c%.0s' $(seq 40))
OTHER=$(printf 'd%.0s' $(seq 40))
SUT="$STATUS"
SUITE_T="$WORK/suite"; mkdir -p "$SUITE_T/scripts" "$SUITE_T/profiles/ci-gate/o"; cp "$GUARD" "$SUITE_T/scripts/"
printf '{"checks":[{"job":"Build","workflow":".github/workflows/build.yml"}],"repository":"o/r","schema_version":2}' > "$SUITE_T/profiles/ci-gate/o/r.json"
# A small REST layer over the fake gh (the real one is exercised end to end by tests/ci-gate.sh): api_list and
# api_request with the contract the status script relies on.
cat > "$WORK/lib.sh" <<'LIB'
api_list() { local path=$1 sel=$2; ( set -o pipefail; gh api --paginate "$path" --jq '.[]' | jq -sc '.' ); }
api_request() { local sha; sha=$(gh api "$2" --jq .head.sha) || return 1; API_BODY=$(mktemp "${TMPDIR:-/tmp}/body.XXXXXX"); printf '{"head":{"sha":"%s"}}' "$sha" > "$API_BODY"; }
LIB
RES="$WORK/result.json"
pub() { # [VAR=value ...] -> PRC, POUT, V (verdict), VP (prs), VPATHS (paths), NP (statuses posted: must be 0)
  : > "$D/posts.log"; rm -f "$RES"
  POUT=$(env PATH="$D/bin:$PATH" FAKEGH_DIR="$D" FAKE_HEAD="$SHA" REPO=o/r HEAD_SHA="$SHA" PR_NUMBERS=7 SUITE="$SUITE_T" RESULT="$RES" CI_GATE_STATUS_LIB="$WORK/lib.sh" "$@" bash "$SUT" 2>&1); PRC=$?
  V=$(jq -r '.verdict // "none"' "$RES" 2> /dev/null || echo none); VP=$(jq -r '.prs | map(tostring) | join(" ")' "$RES" 2> /dev/null || true)
  VPATHS=$(jq -r '.paths | join(",")' "$RES" 2> /dev/null || true); NP=$(grep -c . "$D/posts.log")
}
preset() { reset; rm -f "$D/standing" "$D/posts.log" "$D/failhead" "$D/pulls.calls"; echo '{}' > "$D/heads.json"; echo '[]' > "$D/pulls.json"; }
# plist <number>:<sha> ... -> the open-pull-request listing (other fields as GitHub sends them)
plist() { printf '%s\n' "$@" | jq -R 'select(length > 0) | split(":") | {number: (.[0] | tonumber), head: {sha: .[1]}, state: "open"}' | jq -s . > "$D/pulls.json"; }
# lpub: the workflow_run / pull_request mode, PR_NUMBERS unset, so the script lists the open pull requests itself.
upub() { : > "$D/posts.log"; rm -f "$RES"
  POUT=$(env -u PR_NUMBERS PATH="$D/bin:$PATH" FAKEGH_DIR="$D" FAKE_HEAD="$SHA" REPO=o/r HEAD_SHA="$SHA" SUITE="$SUITE_T" RESULT="$RES" CI_GATE_STATUS_LIB="$WORK/lib.sh" "$@" bash "$SUT" 2>&1); PRC=$?
  V=$(jq -r '.verdict // "none"' "$RES" 2> /dev/null || echo none); VP=$(jq -r '.prs | map(tostring) | join(" ")' "$RES" 2> /dev/null || true)
  VPATHS=$(jq -r '.paths | join(",")' "$RES" 2> /dev/null || true); NP=$(grep -c . "$D/posts.log"); NL=$(grep -c . "$D/pulls.calls" 2> /dev/null || true); NL=${NL:-0}
}
# Each case returns 0 when the script behaves; the mutants below must make one fail. The script must NEVER post (NP == 0).
case_silence()      { preset; pub; [[ $PRC == 0 && $V == ok && $NP == 0 ]]; }
case_firing()       { preset; files .github/workflows/ci-gate.yml; pub; [[ $PRC == 0 && $V == unapproved && $VP == 7 && $VPATHS == .github/workflows/ci-gate.yml && $NP == 0 ]]; }
case_approved()     { preset; files scripts/ci-gate-publish.sh; events "labeled gate-change-approved 2026-11-17T11:00:00Z"; pub; [[ $PRC == 0 && $V == ok && $VP == 7 ]]; }
case_one_of_two()   { preset; files .github/workflows/ci-gate.yml; pub PR_NUMBERS="7 7 9"; [[ $PRC == 0 && $V == unapproved && $VP == '7 9' ]]; }
case_no_pr()        { preset; pub PR_NUMBERS=''; [[ $PRC == 0 && $V == ok && $VP == '' && ! -e $D/pulls.calls ]]; }
case_bad_number()   { preset; pub PR_NUMBERS='7 0x9'; [[ $PRC == 0 && $V == error ]]; }
case_bad_sha()      { preset; pub HEAD_SHA=abc; [[ $PRC == 0 && $V == error ]]; }
case_bad_repo()     { preset; pub REPO='a/..'; [[ $PRC == 0 && $V == error && $POUT == *'REPO is not an owner/name'* ]]; }
case_no_guard()     { preset; pub SUITE="$WORK/empty"; [[ $PRC == 0 && $V == error && $POUT == *'guard script is missing'* ]]; }
case_no_profile()   { preset; files README.adoc; rm -f "$WORK/noprof/profiles/ci-gate/o/r.json"; mkdir -p "$WORK/noprof/scripts" "$WORK/noprof/profiles/ci-gate/o"
  printf '#!/usr/bin/env bash\necho "{\\"verdict\\":\\"ok\\",\\"paths\\":[]}" > "$GUARD_RESULT"\n' > "$WORK/noprof/scripts/ci-gate-tamper-guard.sh"
  pub SUITE="$WORK/noprof"; [[ $PRC == 0 && $V == error && $POUT == *'profile is missing'* ]]; }
case_no_lib()       { preset; pub CI_GATE_STATUS_LIB=/nonexistent; [[ $PRC == 0 && $V == error && $POUT == *'REST layer is unreadable'* ]]; }
case_no_result()    { preset; pub RESULT=; [[ $PRC == 1 ]]; }
case_guard_error()  { preset; touch "$D/failfiles"; pub; [[ $PRC == 0 && $V == error && $VP == 7 && $NP == 0 ]]; }
case_profile_wf()   { preset; files .github/workflows/build.yml; pub; [[ $V == unapproved && $VPATHS == .github/workflows/build.yml ]]; }
case_moved()        { preset; files .github/workflows/ci-gate.yml; echo "{\"7\":\"$MOVED\"}" > "$D/heads.json"; pub; [[ $PRC == 0 && $V == ok && $POUT == *"#7 now heads $MOVED"* ]]; }
case_moved_one()    { preset; files .github/workflows/ci-gate.yml; echo "{\"7\":\"$MOVED\"}" > "$D/heads.json"; pub PR_NUMBERS="7 9"; [[ $PRC == 0 && $V == unapproved && $VP == 9 ]]; }
case_head_fail()    { preset; touch "$D/failhead"; pub; [[ $PRC == 0 && $V == error && $VP == 7 ]]; }
case_head_fail_keeps() { preset; files .github/workflows/ci-gate.yml; touch "$D/failhead"; pub; [[ $V == unapproved && $VPATHS == .github/workflows/ci-gate.yml ]]; }
# a guard that prints a clean-looking line and exits non-zero without a result file, or exits 0 with an unapproved result:
case_forged_stdout() { preset; files README.adoc; mkdir -p "$WORK/forge/scripts" "$WORK/forge/profiles/ci-gate/o"; cp "$SUITE_T/profiles/ci-gate/o/r.json" "$WORK/forge/profiles/ci-gate/o/"
  printf '#!/usr/bin/env bash\necho "gate tamper guard: no gate file is touched by this pull request"; echo "{\\"verdict\\":\\"ok\\"}"; exit 1\n' > "$WORK/forge/scripts/ci-gate-tamper-guard.sh"
  pub SUITE="$WORK/forge"; [[ $PRC == 0 && $V == error ]]; }
case_inconsistent() { preset; files README.adoc; mkdir -p "$WORK/incon/scripts" "$WORK/incon/profiles/ci-gate/o"; cp "$SUITE_T/profiles/ci-gate/o/r.json" "$WORK/incon/profiles/ci-gate/o/"
  printf '#!/usr/bin/env bash\necho "{\\"verdict\\":\\"unapproved\\",\\"paths\\":[\\"a\\"]}" > "$GUARD_RESULT"; exit 0\n' > "$WORK/incon/scripts/ci-gate-tamper-guard.sh"
  pub SUITE="$WORK/incon"; [[ $PRC == 0 && $V == error ]]; }
# The listing mode: every open pull request (forks included) headed by the SHA. Fork PR #12 is never in workflow_run.pull_requests.
case_list_fork_fails() { preset; files .github/workflows/ci-gate.yml; plist "7:$SHA" "12:$SHA" "13:$OTHER"; echo "{\"7\":\"$SHA\",\"12\":\"$SHA\"}" > "$D/heads.json"; upub
  [[ $PRC == 0 && $NL == 1 && $V == unapproved && $VP == '7 12' ]]; }
case_list_fork_only() { preset; files .github/workflows/ci-gate.yml; plist "12:$SHA"; echo "{\"12\":\"$SHA\"}" > "$D/heads.json"; upub
  [[ $PRC == 0 && $V == unapproved && $VP == 12 ]]; }
case_list_clean()   { preset; files README.adoc; plist "7:$SHA" "12:$SHA" "13:$OTHER"; echo "{\"7\":\"$SHA\",\"12\":\"$SHA\"}" > "$D/heads.json"; upub
  [[ $PRC == 0 && $V == ok && $VP == '7 12' ]]; }
case_list_other_head() { preset; files .github/workflows/ci-gate.yml; plist "13:$OTHER" "14:$OTHER"; upub
  [[ $PRC == 0 && $V == ok && $VP == '' && $NL == 1 && $POUT == *'nothing to judge'* ]]; }
case_list_empty()   { preset; upub; [[ $PRC == 0 && $V == ok ]]; }
case_list_fail()    { preset; files README.adoc; plist "7:$SHA"; touch "$D/failpulls"; upub; [[ $PRC == 0 && $V == error ]]; }
case_list_malformed() { preset; echo '[{"number":7,"head":{"sha":"x"}},{"head":{"sha":"y"}}]' > "$D/pulls.json"; upub; [[ $PRC == 0 && $V == error ]]; }
case_list_garbage() { preset; echo '{"message":"Not Found"}' > "$D/pulls.json"; upub; [[ $PRC == 0 && $V == error ]]; }
case_list_badnumber() { preset; files README.adoc; echo "[{\"number\":0,\"head\":{\"sha\":\"$SHA\"}}]" > "$D/pulls.json"; upub; [[ $PRC == 0 && $V == error ]]; }
case_list_pages()   { preset; files README.adoc; plist "7:$SHA"; echo "{\"7\":\"$SHA\"}" > "$D/heads.json"; upub; [[ $NL == 1 && $(cat "$D/pulls.calls") == *'--paginate'*'state=open'*'per_page=100'* ]]; }
case_sweep_list_unused() { preset; files README.adoc; pub; [[ $PRC == 0 && $V == ok && ! -e $D/pulls.calls ]]; }
case_sweep_empty_no_list() { preset; plist "7:$SHA"; pub PR_NUMBERS=''; [[ $PRC == 0 && $V == ok && ! -e $D/pulls.calls ]]; }
# the pull_request job's own pull request augments the listing and is deduplicated against it
case_hint_added()   { preset; files .github/workflows/ci-gate.yml; plist; echo "{\"7\":\"$SHA\"}" > "$D/heads.json"; upub PR_NUMBER=7; [[ $PRC == 0 && $V == unapproved && $VP == 7 ]]; }
case_hint_dedup()   { preset; files .github/workflows/ci-gate.yml; plist "7:$SHA"; echo "{\"7\":\"$SHA\"}" > "$D/heads.json"; upub PR_NUMBER=7; [[ $V == unapproved && $VP == 7 ]]; }
case_hint_moved()   { preset; files .github/workflows/ci-gate.yml; plist; echo "{\"7\":\"$MOVED\"}" > "$D/heads.json"; upub PR_NUMBER=7; [[ $V == ok && $VP == '' ]]; }
case_hint_bad()     { preset; files README.adoc; plist; upub PR_NUMBER='7; rm'; [[ $V == error ]]; }
case_hint_with_set() { preset; files .github/workflows/ci-gate.yml; echo "{\"7\":\"$SHA\"}" > "$D/heads.json"; pub PR_NUMBERS='' PR_NUMBER=7; [[ $V == unapproved && $VP == 7 && ! -e $D/pulls.calls ]]; }
CASES=(case_list_fork_fails case_list_fork_only case_list_clean case_list_other_head case_list_empty case_list_fail case_list_malformed
       case_list_garbage case_list_badnumber case_list_pages case_sweep_list_unused case_sweep_empty_no_list
       case_hint_added case_hint_dedup case_hint_moved case_hint_bad case_hint_with_set
       case_silence case_firing case_approved case_one_of_two case_no_pr case_bad_number case_bad_sha case_bad_repo
       case_no_guard case_no_profile case_no_lib case_no_result case_guard_error case_profile_wf
       case_moved case_moved_one case_head_fail case_head_fail_keeps case_forged_stdout case_inconsistent)
for c in "${CASES[@]}"; do "$c" && ok "$c" || bad "$c (rc=$PRC verdict=$V prs='$VP' paths='$VPATHS' posts=$NP)"; done
chk "the script writes no status at all: no POST, no publisher, no context" "$(grep -cE -- '-X (POST|PUT|PATCH|DELETE)|statuses|post_status|gh api -X' "$STATUS")" 0
chk "no CI/gate-tamper-guard context exists in the script's code" "$(grep -vE '^[[:space:]]*#' "$STATUS" | grep -c 'CI/gate-tamper-guard')" 0

echo "== mutants: each guard in the publisher is killed by a case =="
# <case> <description> <literal old>|||<new>: the mutant must make the case fail.
mutant() {
  local c=$1 what=$2 old=$3 new=$4 m="$WORK/mutant.sh"
  perl -e 'local $/; open(F, "<", $ARGV[0]) or die "cannot read\n"; $s = <F>; close F; $o = $ARGV[1]; $n = $ARGV[3]; $c = 0; $i = -1; $c++ while ($i = index($s, $o, $i + 1)) >= 0; die "pattern not unique\n" if $c < 1; $i = index($s, $o); substr($s, $i, length $o) = $n; open(G, ">", $ARGV[2]) or die "cannot write\n"; print G $s; close G' \
    "$STATUS" "$old" "$m" "$new" || { bad "mutant '$what': anchor not found (the publisher changed; update the mutant)"; return; }
  SUT=$m; if "$c" > /dev/null 2>&1; then bad "mutant survived: $what ($c still passes)"; else ok "mutant killed: $what (by $c)"; fi; SUT=$STATUS
}
mutant case_firing      'an unapproved verdict is not recorded'         '    1:unapproved)'                             '    1:never)'
mutant case_guard_error 'a guard error is ignored'                       '    *) bad+=("$n") ;;'                         '    *) : ;;'
mutant case_one_of_two  'only the first pull request is judged'          'for n in "${prs[@]}"; do'$'\n''  g='         'for n in "${prs[@]:0:1}"; do'$'\n''  g='
mutant case_bad_number  'a malformed pull request number is accepted'    "[[ \$n =~ ^[1-9][0-9]{0,9}\$ ]] || error"   'true || error'
mutant case_bad_sha     'the head SHA is not checked'                    '|| error '"'"'HEAD_SHA is not a 40-hex commit'"'"   '|| true '"'"'HEAD_SHA is not a 40-hex commit'"'"
mutant case_bad_repo    'the repository coordinate is not checked'       '|| error '"'"'REPO is not'                       '|| true '"'"'REPO is not'
mutant case_no_guard    'a missing guard script is not refused'          "|| error 'the guard script is missing"         "|| true 'the guard script is missing"
mutant case_no_profile  'a missing profile is not refused'               "[[ -s \$PROFILE ]] || error"                  "true || error"
mutant case_no_lib      'an unreadable REST layer is not refused'        "|| error 'the REST layer is unreadable'"      '|| true'
mutant case_no_pr       'no pull request still lists'                    'if ((${#prs[@]} == 0)); then'                  'if ((${#prs[@]} < 0)); then'
mutant case_moved       'a moved head is still judged'                   '&& $now != "$HEAD_SHA" ]]; then'              '&& $now == never ]]; then'
mutant case_head_fail   'a failed head read counts as the same head'     "now=''"$'\n''  if api_request'                 'now=$HEAD_SHA'$'\n''  if api_request'
mutant case_moved_one   'a moved pull request is still counted'          '    continue'$'\n''  fi'$'\n''  judged+=("$n")' '    :'$'\n''  fi'$'\n''  judged+=("$n")'
mutant case_head_fail_keeps 'an unreadable head hides an unapproved verdict' '|| [[ $rc:$v == 1:unapproved ]]'          '|| false'
mutant case_list_fork_fails 'the workflow_run mode does not list (a fork PR goes unjudged)' 'if [[ -z ${PR_NUMBERS+x} ]]; then' 'if false; then'
mutant case_sweep_empty_no_list 'an empty PR_NUMBERS lists instead of meaning none' 'if [[ -z ${PR_NUMBERS+x} ]]; then' 'if [[ -z ${PR_NUMBERS:-} ]]; then'
mutant case_list_fork_fails 'the listing is not narrowed to the head SHA' 'select(.head.sha == $h)'                       'select(.head.sha != "")'
mutant case_list_fail      'a failed listing is not an error'            "    error 'could not list the open pull requests'" '    prs=()'
mutant case_list_malformed 'a malformed listing entry is accepted'       'if all(.[]; type == "object"'                 'if true or all(.[]; type == "object"'
mutant case_hint_added     'the hint is ignored'                          '[[ -z ${PR_NUMBER:-} ]] || prs+=("$PR_NUMBER")' ':'
mutant case_hint_with_set  'the hint is ignored when the list is given'   '[[ -z ${PR_NUMBER:-} ]] || prs+=("$PR_NUMBER")' ':'
mutant case_inconsistent   'exit 0 with an unapproved result is a pass'   '    0:ok | 0:approved) ;;'                     '    0:*) ;;'
mutant case_firing         'the paths are dropped'                        'write_result unapproved "${unapproved[*]}" "${paths[@]}"' 'write_result unapproved "${unapproved[*]}"'

echo "== static guards: no pull_request_target; the guard is part of CI/gate and no context of its own =="
# The owned-runner routing expression (docs/OWNED-RUNNERS.adoc) names
# pull_request_target to keep such jobs off owned hardware; it is not a trigger.
# Only that exact text is removed before the search.
# shellcheck disable=SC2016  # the ${{ is literal text to find, not an expansion
ROUTE_EXPR=$(grep -F '  "${{ ' "$ROOT/tests/estate-runner-routing.mjs" | head -1 | sed 's/^  "//;s/";$//')
code() { grep -vE '^[[:space:]]*#' "$1" | ROUTE_EXPR="$ROUTE_EXPR" perl -pe 'BEGIN { $e = $ENV{ROUTE_EXPR} } s/\Q$e\E//g'; }
for f in "$ROOT"/.github/workflows/*.yml "$ROOT"/templates/*.yml; do
  code "$f" | grep -q 'pull_request_target' && bad "$(basename "$f") still uses pull_request_target"
done
ok "no workflow or template in the suite triggers on pull_request_target"
for f in .github/workflows/ci-gate-tamper-guard.yml .github/workflows/ci-gate-tamper-guard-caller.yml templates/ci-gate-tamper-guard-caller.yml; do
  [ -e "$ROOT/$f" ] && bad "$f still exists" || ok "$f is removed"
  jq -e --arg p "$f" 'any(.workflows[]; .path == $p)' "$ROOT/config/workflow-lock-scope.json" >/dev/null && bad "lock scope still lists $f" || ok "lock scope does not list $f"
done
for s in ci-gate-tamper-guard.sh ci-gate-tamper-status.sh; do
  grep -qE "^          fetch scripts/$s$" "$GATE_WF" && ok "the gate fetches $s from the suite at its own commit" || bad "the gate does not fetch $s"
done
! grep -q 'Publish the gate tamper guard status' "$GATE_WF" && ok "the gate has no separate tamper-guard step any more" || bad "the gate still has a separate tamper-guard step"
for f in "$ROOT"/scripts/*.sh "$ROOT"/.github/workflows/ci-gate*.yml "$ROOT"/templates/ci-gate-caller.yml; do
  [[ $(basename "$f") == ci-gate-tamper-guard.sh ]] && continue
  code "$f" | grep -q 'CI/gate-tamper-guard' && bad "$(basename "$f") still names the CI/gate-tamper-guard context"
done
ok "no script, workflow or template (outside comments) names a CI/gate-tamper-guard context"
pub_code=$(code "$ROOT/scripts/ci-gate-publish.sh")
grep -q 'ci-gate-tamper-status.sh' <<< "$pub_code" && ok "the publisher runs the tamper status script and folds its verdict in" || bad "the publisher does not run the tamper status script"
grep -qE 'curl' <<< "$pub_code" && bad "the publisher has a raw curl" || ok "the publisher has no raw curl (REST layer only)"
grep -q 'PR_NUMBER' "$GATE_WF" && grep -qE '^      PR_NUMBER: \$\{\{ github.event.pull_request.number \}\}$' "$GATE_WF" && ok "the gate hands the pull_request job's own pull request number to the publisher (env, never inline)" || bad "the gate does not pass PR_NUMBER"
grep -q 'ci-gate-tamper-status.sh\|PR_NUMBERS' "$SWEEP" && ok "the sweep hands the guard each head's pull requests" || bad "the sweep does not hand over the pull requests"
for f in "$STATUS" "$GATE_WF" "$ROOT/docs/CI-GATE.adoc" "$ROOT/scripts/ci-gate-publish.sh"; do
  grep -q 'AGENTS MUST NEVER APPLY TH\(E\|AT\) \(APPROVAL \)\?LABEL\|[Aa]gents must never apply it\|AGENTS NEVER APPLY' "$f" && ok "$(basename "$f") says agents must never apply the label" || bad "$(basename "$f") lacks the agents-never-apply note"
done
code "$STATUS" | grep -qE 'actions/checkout|github\.actor|sender\.login' && bad "the script checks out code or trusts an actor field" || ok "the script checks out nothing and trusts no actor field"

echo "== the approval label name: one default, said the same everywhere =="
chk "the default is defined exactly once, in the script" "$(grep -c 'APPROVAL_LABEL:-' "$GUARD")" 1
DEFAULT_LABEL=$(sed -n 's/^APPROVAL_LABEL=\${APPROVAL_LABEL:-\([^}]*\)}$/\1/p' "$GUARD")
chk "the script's default label" "$DEFAULT_LABEL" gate-change-approved
for f in "$STATUS" "$GATE_WF" "$ROOT/templates/ci-gate-caller.yml" "$ROOT/.github/workflows/ci-gate-caller.yml" "$ROOT/docs/CI-GATE.adoc"; do
  b=$(basename "$f")
  others=$(grep -oE '[a-z]+(-[a-z]+)*-approved\b' "$f" | sort -u | grep -vxF "$DEFAULT_LABEL" || true)
  [ -z "$others" ] && ok "$b names no approval label but the default" || bad "$b names another approval label: $others"
done
echo
printf 'ci-gate-tamper-guard: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
