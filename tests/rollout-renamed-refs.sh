#!/bin/bash
# SPDX-License-Identifier: MPL-2.0
# Behaviour tests for rollout_renamed_refs.sh (fake estate) and the tracker's embedded rename block
# (must equal the admitted entries of config/repo-renames.json, and must behave like the script).
set -uo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
pass=0 fail=0
ok(){ pass=$((pass+1)); }
bad(){ fail=$((fail+1)); echo "FAIL: $*" >&2; }
eq(){ [ "$2" = "$3" ] && ok || bad "$1: expected [$3] got [$2]"; }
t=$(mktemp -d); trap 'rm -rf "$t"' EXIT
# a fixture suite clone with real history: OLDPIN < FLOOR (= the map's min_pin) < NEWPIN
suite="$t/suite"; mkdir -p "$suite"; git init -q "$suite"
cp -r "$root/scripts" "$suite/"; mkdir "$suite/config"; cp "$root/rollout_renamed_refs.sh" "$suite/"
g(){ git -C "$suite" -c user.name=t -c user.email=t@t -c commit.gpgsign=false "$@"; }
g commit -q --allow-empty -m old; OLDPIN=$(g rev-parse HEAD)
g commit -q --allow-empty -m floor; FLOOR=$(g rev-parse HEAD)
g commit -q --allow-empty -m newer; NEWPIN=$(g rev-parse HEAD)
jq --arg f "$FLOOR" '(.renames[] | select(.from == "hyperpolymath/cicd-suite") | .min_pin) = $f' "$root/config/repo-renames.json" > "$suite/config/repo-renames.json"
sha=$NEWPIN

mk(){ # repo name, workflow body
  mkdir -p "$t/estate/$1/.github/workflows"; git -C "$t/estate/$1" init -q 2>/dev/null
  printf '%s\n' "$2" > "$t/estate/$1/.github/workflows/ci.yml"
}
mk old   "jobs:
  a:
    uses: hyperpolymath/cicd-suite/.github/workflows/x.yml@$sha # cicd-suite main"
mk oldpin "jobs:
  a:
    uses: hyperpolymath/cicd-suite/.github/workflows/x.yml@$OLDPIN # pre-floor"
mk clean "jobs:
  a:
    uses: hyperpolymath/proven-cicd-and-workflows/.github/workflows/x.yml@$sha"
mk std   "jobs:
  a:
    uses: hyperpolymath/standards/.github/workflows/y.yml@$sha"
mkdir -p "$t/estate/not-a-repo/.github"
cp "$t/estate/old/.github/workflows/ci.yml" "$t/estate/old.orig"

export HYPER_REPOS="$t/estate" CICD_SUITE="$suite"
out=$("$root/rollout_renamed_refs.sh" 2>&1); eq "dry run exits 1 on stale" "$?" 1
grep -q "== $t/estate/old" <<<"$out" && ok || bad "dry run names old"
grep -q "== $t/estate/clean" <<<"$out" && bad "clean repo listed" || ok
cmp -s "$t/estate/old/.github/workflows/ci.yml" "$t/estate/old.orig" && ok || bad "dry run modified a file"

out=$("$root/rollout_renamed_refs.sh" 2>&1)
grep -q "PRECONDITION hyperpolymath/standards -> metadatastician/standards: .*widen-actions-allowlist.sh.*cannot be verified" <<<"$out" && ok || bad "dry run does not print the standards precondition"
out=$("$root/rollout_renamed_refs.sh" --apply 2>&1); eq "apply finishes (standards is admitted with a precondition)" "$?" 0
grep -q "uses: hyperpolymath/proven-cicd-and-workflows/.github/workflows/x.yml@$sha # cicd-suite main" "$t/estate/old/.github/workflows/ci.yml" && ok || bad "old not rewritten with SHA kept"
grep -q "uses: metadatastician/standards/.github/workflows/y.yml@$sha" "$t/estate/std/.github/workflows/ci.yml" && ok || bad "standards not repointed with SHA kept"
grep -q "PRECONDITION hyperpolymath/standards" <<<"$out" && ok || bad "apply does not print the precondition"
grep -q "uses: hyperpolymath/proven-cicd-and-workflows/.github/workflows/x.yml@$FLOOR # pre-floor" "$t/estate/oldpin/.github/workflows/ci.yml" && ok || bad "pre-floor pin not re-pinned to the floor"
grep -q "re-pinned.*oldpin" <<<"$out" && ok || bad "re-pin not announced"
[ -z "$(git -C "$t/estate/old" log 2>/dev/null)" ] && ok || bad "script committed something"
out=$("$root/rollout_renamed_refs.sh" --apply 2>&1); eq "second apply: nothing left" "$?" 0
grep -q "== $t/estate/old" <<<"$out" && bad "idempotency: old re-listed" || ok

# an entry whose target is NOT admitted stays needs-port (a suite whose map says so), unless the owner opts in
suite2="$t/suite2"; cp -r "$suite" "$suite2"
jq '(.renames[] | select(.from == "hyperpolymath/standards") | .target_admitted) = false' "$suite/config/repo-renames.json" > "$suite2/config/repo-renames.json"
mk std2 "jobs:
  a:
    uses: hyperpolymath/standards/.github/workflows/y.yml@$sha"
export CICD_SUITE="$suite2"
out=$("$root/rollout_renamed_refs.sh" --apply 2>&1); eq "unadmitted target: apply exits 1" "$?" 1
grep -q "hyperpolymath/standards/" "$t/estate/std2/.github/workflows/ci.yml" && ok || bad "unadmitted target rewritten without opt-in"
grep -q "NEEDS-PORT\|need a port" <<<"$out" && ok || bad "no needs-port report"
"$root/rollout_renamed_refs.sh" --apply --allow-unadmitted-targets >/dev/null 2>&1; eq "apply with opt-in finishes" "$?" 0
grep -q "metadatastician/standards/.github/workflows/y.yml@$sha" "$t/estate/std2/.github/workflows/ci.yml" && ok || bad "unadmitted target not repointed with opt-in"
export CICD_SUITE="$suite"
"$root/rollout_renamed_refs.sh" >/dev/null 2>&1; eq "clean estate dry run exits 0" "$?" 0

# the suite clone itself is skipped
mkdir -p "$t/self/.github/workflows" && git -C "$t/self" init -q
cp "$t/estate/old.orig" "$t/self/.github/workflows/ci.yml"
cp -r "$suite/scripts" "$suite/config" "$t/self/"
HYPER_REPOS="$t" CICD_SUITE="$t/self" "$root/rollout_renamed_refs.sh" >/dev/null 2>&1; eq "suite clone skipped" "$?" 0
CICD_SUITE="$t/none" "$root/rollout_renamed_refs.sh" >/dev/null 2>&1; eq "missing suite exits 2" "$?" 2
"$root/rollout_renamed_refs.sh" --bogus >/dev/null 2>&1; eq "bad flag exits 2" "$?" 2

# tracker embedded block: drift against the map, then behaviour
tpl="$root/templates/track-estate-audit.yml"
blk=$(awk '/# >>> renamed-repos/{f=1} f{print} /# <<< renamed-repos/{f=0}' "$tpl" | sed 's/^          //')
[ -n "$blk" ] && ok || bad "marker block missing"
embedded=$(sed -n "/^RENAMES='/,/'\$/p" <<<"$blk" | sed "s/^RENAMES='//; s/'\$//" | sed 's/^ *//' | sort)
want=$(jq -r '.renames[] | select(.target_admitted != null) | "\(.from)|\(.to)|\(.target_admitted)|\(.precondition // "")"' "$root/config/repo-renames.json" | sort)
eq "tracker map equals config/repo-renames.json" "$embedded" "$want"

fx="$t/fx"; mkdir -p "$fx/.github/workflows" "$fx/.github/actions/z"
cat > "$fx/.github/workflows/a.yml" <<Y
jobs:
  a:
    uses: hyperpolymath/cicd-suite/.github/workflows/x.yml@$sha # keep
  b:
    uses: "HyperPolymath/CICD-Suite/.github/workflows/q.yml@$sha"
  c:
    uses: hyperpolymath/cicd-suite-extras/.github/workflows/x.yml@$sha
  d:
    uses: hyperpolymath/standards/.github/workflows/y.yml@$sha
Y
printf 'runs:\n  using: composite\n  steps:\n    - uses: hyperpolymath/cicd-suite/actions/k@%s\n' "$sha" > "$fx/.github/actions/z/action.yml"
mkdir -p "$fx/.github/workflows"; printf 'jobs:\n  y:\n    uses: hyperpolymath/cicd-suite/.github/workflows/q.yml@%s\n' "$sha" > "$fx/.github/workflows/b.yaml"
runblk(){ (cd "$fx" && set +e; eval "$blk"; echo "changed=$renamed_changed stuck=$stuck") 2>&1; }
r=$(runblk)
grep -q "changed=1 stuck=1" <<<"$r" && ok || bad "tracker block result: $r"
grep -q "uses: metadatastician/standards/.github/workflows/y.yml@$sha" "$fx/.github/workflows/a.yml" && ok || bad "tracker did not repoint the admitted standards ref"
grep -q "::warning file=.github/workflows/a.yml::hyperpolymath/standards -> metadatastician/standards works only if" <<<"$r" && ok || bad "tracker did not print the precondition: $r"
grep -c "proven-cicd-and-workflows" "$fx/.github/workflows/a.yml" | grep -qx 2 && ok || bad "tracker rewrote wrong count"
grep -q "proven-cicd-and-workflows/.github/workflows/x.yml@$sha # keep" "$fx/.github/workflows/a.yml" && ok || bad "tracker lost SHA/comment"
grep -q "uses: \"hyperpolymath/proven-cicd-and-workflows/.github/workflows/q.yml@$sha\"" "$fx/.github/workflows/a.yml" && ok || bad "tracker mixed-case/quoted not rewritten"
grep -q "cicd-suite-extras" "$fx/.github/workflows/a.yml" && ok || bad "tracker touched cicd-suite-extras"
grep -q "hyperpolymath/cicd-suite/actions/k@$sha" "$fx/.github/actions/z/action.yml" && ok || bad "tracker renamed a non-workflow line whose pin it cannot move"
grep -q "::error file=.github/actions/z/action.yml,line=4::" <<<"$r" && ok || bad "unrenamed composite ref not annotated"
grep -q "uses: hyperpolymath/cicd-suite/.github/workflows/q.yml@$sha" "$fx/.github/workflows/b.yaml" && ok || bad "tracker renamed a *.yaml caller its pin loop would not move"
grep -q "::error file=.github/workflows/b.yaml,line=3::" <<<"$r" && ok || bad "the *.yaml caller was not flagged as stuck: $r"
sum1=$(find "$fx" -type f | sort | xargs cat | sha256sum)
r2=$(runblk); grep -q "changed=0 stuck=1" <<<"$r2" && ok || bad "tracker not idempotent: $r2"
eq "second run changes nothing" "$(find "$fx" -type f | sort | xargs cat | sha256sum)" "$sum1"
# the tracker must still be valid YAML and its script valid bash
if command -v yq >/dev/null && yq --version 2>&1 | grep -q mikefarah; then
  yq '.' "$tpl" >/dev/null && ok || bad "tracker not valid yaml"
fi

# --- the whole tracker script against shimmed gh/git: a standards-only consumer still gets its PR (no cicd-suite caller needed)
runfull() { # <dir name> -> runs the tracker's run: script in a fresh clone of $t/e2e/<name>.git; PR calls are logged
  local n=$1 w="$t/e2e/$1-work"; rm -rf "$w"; mkdir -p "$w/bin"
  cat > "$w/bin/gh" <<SH
#!/bin/bash
case "\$1 \$2" in
  "auth setup-git") exit 0 ;;
  "repo view") echo main ;;
  "repo clone") git clone -q "$t/e2e/$n.git" repo ;;
  "pr list") exit 0 ;;
  "pr create"|"pr edit") echo "\$*" >> "$w/pr.log" ;;
  *) echo "unexpected gh \$*" >&2; exit 1 ;;
esac
SH
  cat > "$w/bin/git" <<SH
#!/bin/bash
if [ "\$1" = ls-remote ] && [[ "\$2" == https://* ]]; then printf '%s\tHEAD\n' "$NEWPIN"; exit 0; fi
exec $(command -v git) "\$@"
SH
  chmod +x "$w/bin/gh" "$w/bin/git"
  ( cd "$w" && PATH="$w/bin:$PATH" GITHUB_REPOSITORY=acme/consumer WRITE_TOKEN=x BRANCH=ci/track-estate-audit BOT_EMAIL=bot@example.com GH_TOKEN=x \
      bash -c "$(yq -r '.jobs.bump.steps[] | select(.name | test("Move every")) | .run' "$tpl")" ) > "$w/out.log" 2>&1
  return $?
}
mkrepo() { # <name> <workflow body>
  local n=$1 s="$t/e2e/$1-seed"; rm -rf "$s" "$t/e2e/$n.git"; mkdir -p "$s/.github/workflows" "$t/e2e"
  printf '%s\n' "$2" > "$s/.github/workflows/ci.yml"
  git init -q -b main "$s"; git -C "$s" -c user.name=t -c user.email=t@t -c commit.gpgsign=false add -A
  git -C "$s" -c user.name=t -c user.email=t@t -c commit.gpgsign=false commit -q -m seed
  git clone -q --bare "$s" "$t/e2e/$n.git"
}
mkrepo std "jobs:
  a:
    uses: hyperpolymath/standards/.github/workflows/y.yml@$sha"
runfull std; rc=$?
eq "standards-only consumer: tracker exits 0 (rename-only PR, no cicd-suite caller required)" "$rc" 0
grep -q "ci: repoint renamed repositories" "$t/e2e/std-work/pr.log" 2> /dev/null && ok || bad "no rename-only PR was opened: $(tail -3 "$t/e2e/std-work/out.log")"
git -C "$t/e2e/std.git" show ci/track-estate-audit:.github/workflows/ci.yml 2> /dev/null | grep -q "uses: metadatastician/standards/.github/workflows/y.yml@$sha" && ok || bad "the pushed branch does not hold the repointed caller"
mkrepo none "jobs:
  a:
    uses: actions/checkout@$sha"
runfull none; rc=$?
eq "a consumer with nothing to do and no suite caller still fails loudly (exit 1)" "$rc" 1
[ ! -f "$t/e2e/none-work/pr.log" ] && ok || bad "a PR was opened for nothing"
mkrepo mix "jobs:
  a:
    uses: hyperpolymath/cicd-suite/.github/workflows/x.yml@$OLDPIN"
runfull mix; rc=$?
eq "cicd-suite caller: renamed and moved to the suite HEAD in one PR" "$rc" 0
git -C "$t/e2e/mix.git" show ci/track-estate-audit:.github/workflows/ci.yml 2> /dev/null | grep -q "uses: hyperpolymath/proven-cicd-and-workflows/.github/workflows/x.yml@$NEWPIN" && ok || bad "mix: not renamed and re-pinned to HEAD"
grep -q "track cicd-suite" "$t/e2e/mix-work/pr.log" 2> /dev/null && ok || bad "mix: the normal title was not used"

OLDPIN_UP=$(tr 'a-f' 'A-F' <<<"$OLDPIN")
mkrepo up "jobs:
  a:
    uses: hyperpolymath/cicd-suite/.github/workflows/x.yml@$OLDPIN_UP"
runfull up; rc=$?
eq "an UPPERCASE-hex pin is renamed and advanced to the suite HEAD (never left below the floor)" "$rc" 0
git -C "$t/e2e/up.git" show ci/track-estate-audit:.github/workflows/ci.yml 2> /dev/null | grep -q "uses: hyperpolymath/proven-cicd-and-workflows/.github/workflows/x.yml@$NEWPIN" && ok || bad "uppercase pin not advanced: $(tail -3 "$t/e2e/up-work/out.log")"

echo "rollout-renamed-refs: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
