#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# scripts/renamed-repo-refs.sh: planted old-name callers are rewritten (positive) and flagged (negative); the @ref/SHA is
# unchanged byte for byte; a second run changes nothing; what must not match does not; the exceptions ledger, the map
# validation and the remote canonical-name check each have a control. Offline: --verify-remote runs against a fake gh.
set -uo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
tool="$root/scripts/renamed-repo-refs.sh"
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
pass=0 bad=0
ok() { pass=$((pass + 1)); echo "ok   $*"; }
no() { bad=$((bad + 1)); echo "FAIL $*"; }
chk() { [[ $2 == "$3" ]] && ok "$1" || no "$1 (got '$2', want '$3')"; }
command -v jq > /dev/null || { echo "renamed-repo-refs: jq is required"; exit 2; }
S1=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa; S2=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb; S3=cccccccccccccccccccccccccccccccccccccccc
OLD=hyperpolymath/cicd-suite NEW=hyperpolymath/proven-cicd-and-workflows STD=hyperpolymath/standards
jq 'del(.renames[].min_pin)' "$root/config/repo-renames.json" > "$work/nopin.json"
jq '(.renames[] | select(.from == "hyperpolymath/standards") | .target_admitted) = false | del(.renames[].precondition)' "$work/nopin.json" > "$work/unadm.json"

# ---- a planted estate: every old-name form that must be found and rewritten ----------------------------------------------
mkdir -p "$work/plant/.github/workflows" "$work/plant/.github/actions/x"
cat > "$work/plant/.github/workflows/a-rust.yml" <<YML
name: rust
on: pull_request
jobs:
  rust:
    uses: $OLD/.github/workflows/rust-ci.yml@$S1 # cicd-suite main
  quoted:
    uses: "$OLD/.github/workflows/creusot-gate.yml@$S2"
  single:
    uses: '$OLD/.github/workflows/spark-gate.yml@$S3'
  steps-form:
    runs-on: ubuntu-latest
    steps:
      - uses: $OLD/actions/sonarcloud-result-check@$S1
      - uses:   hyperpolymath/CICD-Suite/actions/x@$S2
      - name: branch ref
        uses: $OLD/.github/workflows/y.yml@main
YML
cat > "$work/plant/.github/actions/x/action.yml" <<YML
name: x
runs:
  using: composite
  steps:
    - uses: $OLD/actions/z@$S3
      shell: bash
YML
cp "$work/plant/.github/workflows/a-rust.yml" "$work/orig.yml"

# ---- negative: check flags them, with file:line, as auto-fixable --------------------------------------------------------
out=$(bash "$tool" check "$work/plant"); rc=$?
chk "check fails (exit 1) on planted old-name callers" "$rc" 1
for ln in 5 7 9 13 14 16; do grep -q "a-rust.yml:$ln: $OLD -> $NEW \[auto-fixable\]" <<<"$out" || grep -q "a-rust.yml:$ln: hyperpolymath/cicd-suite -> $NEW \[auto-fixable\]" <<<"$out" && ok "flagged line $ln of a-rust.yml" || no "line $ln of a-rust.yml not flagged: $(grep -c . <<<"$out") lines"; done
grep -q "action.yml:5: $OLD -> $NEW \[auto-fixable\]" <<<"$out" && ok "a composite action's uses: is flagged too" || no "composite action not flagged"
chk "the summary counts all 7 references" "$(sed -n 's/.*; \([0-9]*\) reference(s) to a renamed repository.*/\1/p' <<<"$out")" 7

# ---- positive: rewrite fixes them; SHA/ref and the rest of every line are untouched --------------------------------------
cp -r "$work/plant" "$work/fixed"
bash "$tool" rewrite --map "$work/nopin.json" "$work/fixed" > "$work/rw.out"; rc=$?
chk "rewrite exits 0 when it leaves nothing behind" "$rc" 0
chk "after the rewrite, check is clean" "$(bash "$tool" check "$work/fixed" > /dev/null; echo $?)" 0
# every @ref is byte-identical, in order
refs() { grep -o '@[A-Za-z0-9._-]*' "$1" | tr '\n' ' '; }
chk "every @ref/SHA is byte-identical after the rewrite (a-rust.yml)" "$(refs "$work/fixed/.github/workflows/a-rust.yml")" "$(refs "$work/plant/.github/workflows/a-rust.yml")"
chk "every @ref/SHA is byte-identical after the rewrite (composite action)" "$(refs "$work/fixed/.github/actions/x/action.yml")" "$(refs "$work/plant/.github/actions/x/action.yml")"
# the ONLY difference per line is the coordinate: undo it and the file must equal the original
sed -E "s#$NEW#$OLD#g" "$work/fixed/.github/workflows/a-rust.yml" | sed 's#hyperpolymath/CICD-Suite#hyperpolymath/cicd-suite#I' > "$work/undone.yml"
sed 's#hyperpolymath/CICD-Suite#hyperpolymath/cicd-suite#I' "$work/orig.yml" > "$work/orig.norm.yml"
cmp -s "$work/undone.yml" "$work/orig.norm.yml" && ok "only the owner/repo changed: reversing it restores the original byte for byte (comments, quotes, indentation kept)" || no "the rewrite changed more than the coordinate"
grep -q "uses: \"$NEW/.github/workflows/creusot-gate.yml@$S2\"" "$work/fixed/.github/workflows/a-rust.yml" && ok "a double-quoted uses: keeps its quotes" || no "quotes were lost"
grep -q "uses:   $NEW/actions/x@$S2" "$work/fixed/.github/workflows/a-rust.yml" && ok "a mixed-case old name is rewritten and the odd spacing kept" || no "mixed-case form not rewritten as expected"
grep -q "@main" "$work/fixed/.github/workflows/a-rust.yml" && ok "a branch ref (@main) is kept" || no "@main was lost"
# idempotent
cp -r "$work/fixed" "$work/fixed2"; out2=$(bash "$tool" rewrite --map "$work/nopin.json" "$work/fixed2"); rc=$?
chk "a second rewrite exits 0" "$rc" 0
diff -r "$work/fixed" "$work/fixed2" > /dev/null && ok "a second rewrite changes no byte (idempotent)" || no "a second rewrite changed something"
grep -q "0 file(s) rewritten" <<<"$out2" && ok "and says so" || no "second run did not report 0 files rewritten"

# ---- must NOT match -----------------------------------------------------------------------------------------------------
mkdir -p "$work/clean/.github/workflows"
cat > "$work/clean/.github/workflows/b.yml" <<YML
name: clean
# uses: $OLD/.github/workflows/rust-ci.yml@$S1   (a comment: not a reference)
jobs:
  a:
    uses: $NEW/.github/workflows/rust-ci.yml@$S1
  b:
    uses: ${OLD}-extras/.github/workflows/x.yml@$S1
  c:
    uses: some-fork/cicd-suite/.github/workflows/x.yml@$S1
  d:
    uses: ./.github/workflows/local.yml
  e:
    uses: actions/checkout@$S1
  f:
    steps:
      - name: prose mentioning uses: $OLD/actions/x@$S1 in a name
        run: echo "uses: $OLD/actions/x@$S1"
      - uses: actions/checkout@$S1
        with:
          repository: $OLD
YML
chk "comments, a longer repo name, another owner's same-named repo, local, actions/*, prose, run: text and a checkout repository: are NOT flagged" "$(bash "$tool" check "$work/clean" > /dev/null; echo $?)" 0
cp -r "$work/clean" "$work/clean2"; bash "$tool" rewrite --map "$work/nopin.json" "$work/clean2" > /dev/null; diff -r "$work/clean" "$work/clean2" > /dev/null && ok "rewrite leaves every one of those lines untouched" || no "rewrite touched a line it must not"

# ---- an unadmitted target (a map entry with target_admitted:false is reported needs-port, never rewritten) ----------------
mkdir -p "$work/std/.github/workflows"
printf 'jobs:\n  t:\n    uses: %s/.github/workflows/spark-theatre-gate.yml@%s\n' "$STD" "$S1" > "$work/std/.github/workflows/s.yml"
out=$(bash "$tool" check --map "$work/unadm.json" "$work/std"); chk "check flags an unadmitted target as needs-port" "$(grep -c '\[needs-port\]' <<<"$out")" 1
cp -r "$work/std" "$work/std1"; out=$(bash "$tool" rewrite --map "$work/unadm.json" "$work/std1"); rc=$?
chk "rewrite does NOT repoint it and exits 1" "$rc" 1
grep -q "NEEDS-PORT" <<<"$out" && diff -r "$work/std" "$work/std1" > /dev/null && ok "it is listed NEEDS-PORT and the file is untouched" || no "needs-port handling wrong"
cp -r "$work/std" "$work/std2"; bash "$tool" rewrite --map "$work/unadm.json" --allow-unadmitted-targets "$work/std2" > /dev/null; rc=$?
chk "--allow-unadmitted-targets (the owner's explicit choice) repoints it and exits 0" "$rc" 0
grep -q "uses: metadatastician/standards/.github/workflows/spark-theatre-gate.yml@$S1" "$work/std2/.github/workflows/s.yml" && ok "with the SHA kept" || no "the standards rewrite lost or changed the SHA"

# ---- the shipped map: standards -> metadatastician is admitted WITH a precondition (admission is per caller) ---------------
out=$(bash "$tool" check "$work/std"); chk "shipped map: standards is auto-fixable, not needs-port" "$(grep -c '\[auto-fixable\]' <<<"$out")/$(grep -c 'needs-port' <<<"$out")" "1/0"
grep -q "PRECONDITION hyperpolymath/standards -> metadatastician/standards: .*widen-actions-allowlist.sh.*cannot be verified" <<<"$out" && ok "check prints the precondition and says it cannot be verified" || no "no precondition in check output: $out"
cp -r "$work/std" "$work/std3"; out=$(bash "$tool" rewrite --map "$root/config/repo-renames.json" "$work/std3"); rc=$?
chk "rewrite repoints it (SHA kept) and exits 0" "$rc" 0
grep -q "uses: metadatastician/standards/.github/workflows/spark-theatre-gate.yml@$S1" "$work/std3/.github/workflows/s.yml" && ok "standards rewritten with the SHA byte for byte" || no "standards rewrite wrong"
grep -q "PRECONDITION hyperpolymath/standards" <<<"$out" && ok "rewrite prints the precondition too" || no "no precondition in rewrite output"
out2=$(bash "$tool" rewrite "$work/std3"); grep -q PRECONDITION <<<"$out2" && no "a no-op rewrite repeated the precondition" || ok "a second rewrite is silent about it (nothing used the entry)"
printf 'jobs:\n  t:\n    uses: %s/.github/workflows/x.yml@%s\n' "$NEW" "$S1" > "$work/clean/.github/workflows/zz.yml"; out=$(bash "$tool" check "$work/clean"); rm -f "$work/clean/.github/workflows/zz.yml"
grep -q PRECONDITION <<<"$out" && no "precondition printed for a clean tree" || ok "no precondition noise when no standards reference exists"
chk "a non-string precondition is refused (exit 2)" "$(jq '(.renames[1].precondition) = 5' "$root/config/repo-renames.json" > "$work/badpre.json"; bash "$tool" check --map "$work/badpre.json" "$work/clean" > /dev/null 2>&1; echo $?)" 2

# ---- the exceptions ledger -----------------------------------------------------------------------------------------------
ledger() { printf '{"schema":"proven/repo-renames-exceptions/v1","exceptions":[%s]}\n' "$1" > "$work/ledger.json"; }
entry='{"file":"s.yml","from":"hyperpolymath/standards","match":"spark-theatre-gate.yml@","reason":"needs the theatre check ported under an admitted owner"}'
ledger "$entry"; out=$(bash "$tool" check --exceptions "$work/ledger.json" "$work/std"); rc=$?
chk "a reviewed exception makes the known reference pass (exit 0) and is reported KNOWN" "$rc/$(grep -c '^KNOWN' <<<"$out")" "0/1"
ledger '{"file":"s.yml","from":"hyperpolymath/standards","match":"no-such-text","reason":"needs the theatre check ported under an admitted owner"}'
out=$(bash "$tool" check --exceptions "$work/ledger.json" "$work/std"); rc=$?
chk "an exception whose match text is wrong does not hide the reference (exit 1) and is STALE" "$rc/$(grep -c '^STALE' <<<"$out")" "1/1"
ledger "$entry"; out=$(bash "$tool" check --exceptions "$work/ledger.json" "$work/clean"); rc=$?
chk "an exception that matches nothing is STALE and fails (the list can only shrink)" "$rc/$(grep -c '^STALE' <<<"$out")" "1/1"
ledger '{"file":"s.yml","from":"hyperpolymath/cicd-suite","match":"spark-theatre-gate.yml@","reason":"needs the theatre check ported under an admitted owner"}'
chk "an exception for another renamed repo does not cover it" "$(bash "$tool" check --exceptions "$work/ledger.json" "$work/std" > /dev/null; echo $?)" 1
ledger '{"file":"s.yml","from":"hyperpolymath/standards","match":"spark-theatre-gate.yml@","reason":"too short"}'
chk "a ledger entry without a real reason is refused (exit 2)" "$(bash "$tool" check --exceptions "$work/ledger.json" "$work/std" > /dev/null 2>&1; echo $?)" 2
chk "a ledger of the wrong schema is refused (exit 2)" "$(echo '{"schema":"x","exceptions":[]}' > "$work/ledger.json"; bash "$tool" check --exceptions "$work/ledger.json" "$work/std" > /dev/null 2>&1; echo $?)" 2

# ---- the map is validated (a wrong map would rewrite every caller wrongly) ----------------------------------------------
badmap() { printf '%s\n' "$2" > "$work/map.json"; chk "map refused (exit 2): $1" "$(bash "$tool" check --map "$work/map.json" "$work/clean" > /dev/null 2>&1; echo $?)" 2; }
badmap "wrong schema"        '{"schema":"x","renames":[{"from":"a/b","to":"c/d","target_admitted":true}]}'
badmap "no renames"          '{"schema":"proven/repo-renames/v1","renames":[]}'
badmap "a malformed coordinate" '{"schema":"proven/repo-renames/v1","renames":[{"from":"a b","to":"c/d","target_admitted":true}]}'
badmap "from equals to"      '{"schema":"proven/repo-renames/v1","renames":[{"from":"a/b","to":"A/B","target_admitted":true}]}'
badmap "a duplicate from"    '{"schema":"proven/repo-renames/v1","renames":[{"from":"a/b","to":"c/d","target_admitted":true},{"from":"A/B","to":"e/f","target_admitted":true}]}'
badmap "a chained rename"    '{"schema":"proven/repo-renames/v1","renames":[{"from":"a/b","to":"c/d","target_admitted":true},{"from":"c/d","to":"e/f","target_admitted":true}]}'
badmap "target_admitted not a boolean" '{"schema":"proven/repo-renames/v1","renames":[{"from":"a/b","to":"c/d","target_admitted":"yes"}]}'
chk "the shipped map is valid" "$(bash "$tool" check "$work/clean" > /dev/null 2>&1; echo $?)" 0
# a custom map drives the tool (the map, not the code, decides)
printf '%s\n' '{"schema":"proven/repo-renames/v1","renames":[{"from":"acme/old","to":"acme/new","target_admitted":true}]}' > "$work/map.json"
mkdir -p "$work/cm"; printf 'jobs:\n  j:\n    uses: acme/old/.github/workflows/x.yml@%s\n' "$S1" > "$work/cm/c.yml"
bash "$tool" rewrite --map "$work/map.json" "$work/cm" > /dev/null; grep -q "uses: acme/new/.github/workflows/x.yml@$S1" "$work/cm/c.yml" && ok "a custom map is honoured" || no "custom map not honoured"

# ---- min_pin: a pin older than the first commit that accepts the new name is re-pinned; a newer one is kept ---------------
suite="$work/suite"; git init -q "$suite"
g() { git -C "$suite" -c user.name=t -c user.email=t@t -c commit.gpgsign=false "$@"; }
g commit -q --allow-empty -m old; OLDPIN=$(g rev-parse HEAD)
g commit -q --allow-empty -m floor; FLOOR=$(g rev-parse HEAD)
g commit -q --allow-empty -m newer; NEWPIN=$(g rev-parse HEAD)
g checkout -q -b side "$OLDPIN"; g commit -q --allow-empty -m sidebranch; SIDE=$(g rev-parse HEAD); g checkout -q -
jq --arg f "$FLOOR" '(.renames[] | select(.from == "hyperpolymath/cicd-suite") | .min_pin) = $f' "$root/config/repo-renames.json" > "$work/pinmap.json"
UNKNOWN=dddddddddddddddddddddddddddddddddddddddd
mkdir -p "$work/pin/.github/workflows"
cat > "$work/pin/.github/workflows/p.yml" <<YML
jobs:
  old:
    uses: $OLD/.github/workflows/x.yml@$OLDPIN # old pin
  new:
    uses: $OLD/.github/workflows/x.yml@$NEWPIN # new pin
  floor:
    uses: $OLD/.github/workflows/x.yml@$FLOOR
  side:
    uses: $OLD/.github/workflows/x.yml@$SIDE
  branch:
    uses: $OLD/.github/workflows/x.yml@main
  unknown:
    uses: $OLD/.github/workflows/x.yml@$UNKNOWN
YML
cp -r "$work/pin" "$work/pin-noclone"
out=$(bash "$tool" rewrite --map "$work/pinmap.json" --suite-clone "$suite" "$work/pin"); rc=$?
pf="$work/pin/.github/workflows/p.yml"
chk "min_pin: an unknown pin keeps the exit status at 1 (fail closed)" "$rc" 1
grep -q "uses: $NEW/.github/workflows/x.yml@$FLOOR # old pin" "$pf" && ok "a pin older than min_pin is re-pinned to min_pin (name rewritten, comment kept)" || no "old pin not re-pinned: $(sed -n 3p "$pf")"
grep -q "uses: $NEW/.github/workflows/x.yml@$NEWPIN # new pin" "$pf" && ok "a pin after min_pin is kept byte for byte" || no "new pin changed"
grep -q "uses: $NEW/.github/workflows/x.yml@$FLOOR\$" "$pf" && ok "a pin AT min_pin is kept" || no "floor pin changed"
grep -q "uses: $NEW/.github/workflows/x.yml@$FLOOR\$" "$pf" && [[ $(grep -c "@$FLOOR" "$pf") == 3 ]] && ok "a pin on a side branch that does not descend from min_pin is re-pinned" || no "side-branch pin not re-pinned"
grep -q "uses: $NEW/.github/workflows/x.yml@main" "$pf" && ok "a non-SHA ref has no pin to be wrong: renamed only" || no "@main line not renamed"
grep -q "uses: $OLD/.github/workflows/x.yml@$UNKNOWN" "$pf" && ok "a pin the clone does not hold is NOT rewritten" || no "unknown pin was rewritten"
grep -q "NEEDS-PIN-CHECK.*:13:" <<<"$out" && ok "and is reported NEEDS-PIN-CHECK with its line" || no "no NEEDS-PIN-CHECK report: $out"
grep -c "re-pinned" <<<"$out" | grep -qx 2 && ok "two re-pins are announced (old and side)" || no "re-pin announcements: $out"
snap=$(cat "$pf"); bash "$tool" rewrite --map "$work/pinmap.json" --suite-clone "$suite" "$work/pin" > /dev/null
[[ $(cat "$pf") == "$snap" ]] && ok "a second rewrite changes nothing (idempotent)" || no "second rewrite changed the file"
out=$(bash "$tool" rewrite --map "$work/pinmap.json" "$work/pin-noclone"); rc=$?
chk "without --suite-clone no SHA-pinned line is rewritten (exit 1)" "$rc" 1
grep -q "uses: $OLD/.github/workflows/x.yml@$NEWPIN" "$work/pin-noclone/.github/workflows/p.yml" && ok "the pin cannot be compared, so the old name stays (never a bare rename of an unprovable pin)" || no "renamed without a clone"
grep -q "uses: $NEW/.github/workflows/x.yml@main" "$work/pin-noclone/.github/workflows/p.yml" && ok "yet @main is renamed without a clone" || no "@main not renamed without clone"
# min_pin / precondition belong to THEIR entry even when an earlier entry has none (alignment of the per-entry arrays)
printf '%s\n' '{"schema":"proven/repo-renames/v1","renames":[{"from":"acme/a","to":"acme/b","target_admitted":true},{"from":"acme/c","to":"acme/d","target_admitted":true,"min_pin":"'"$FLOOR"'","precondition":"p must hold"}]}' > "$work/order.json"
mkdir -p "$work/ord/.github/workflows"
printf 'jobs:\n  a:\n    uses: acme/a/.github/workflows/x.yml@%s\n  c:\n    uses: acme/c/.github/workflows/x.yml@%s\n' "$OLDPIN" "$OLDPIN" > "$work/ord/.github/workflows/o.yml"
out=$(bash "$tool" rewrite --map "$work/order.json" --suite-clone "$suite" "$work/ord"); rc=$?
grep -q "uses: acme/b/.github/workflows/x.yml@$OLDPIN" "$work/ord/.github/workflows/o.yml" && ok "an entry without min_pin keeps its pin" || no "entry 0 was re-pinned or not renamed"
grep -q "uses: acme/d/.github/workflows/x.yml@$FLOOR" "$work/ord/.github/workflows/o.yml" && ok "the second entry's min_pin applies to the second entry" || no "second entry's min_pin misapplied"
grep -q "PRECONDITION acme/c -> acme/d: p must hold" <<<"$out" && ok "and so does its precondition" || no "precondition misaligned: $out"
# a SHALLOW suite clone cannot prove ancestry (a cut history reads as "not an ancestor"): never re-pin or rename from it
git clone -q --depth 2 "file://$suite" "$work/shallow" 2> /dev/null
mkdir -p "$work/shal/.github/workflows"
printf 'jobs:\n  n:\n    uses: %s/.github/workflows/x.yml@%s\n' "$OLD" "$NEWPIN" > "$work/shal/.github/workflows/s.yml"
snap=$(cat "$work/shal/.github/workflows/s.yml")
out=$(bash "$tool" rewrite --map "$work/pinmap.json" --suite-clone "$work/shallow" "$work/shal"); rc=$?
chk "a shallow clone: exit 1 (fail closed)" "$rc" 1
[[ $(cat "$work/shal/.github/workflows/s.yml") == "$snap" ]] && ok "a shallow clone never downgrades or renames a newer pin" || no "a newer pin was changed from a shallow clone"
grep -q "NEEDS-PIN-CHECK.*FULL" <<<"$out" && ok "and says a FULL clone is needed" || no "no NEEDS-PIN-CHECK for a shallow clone: $out"
# a full clone that lacks the FLOOR commit cannot judge either (map floor not in the clone)
jq '(.renames[] | select(.from == "hyperpolymath/cicd-suite") | .min_pin) = "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"' "$work/pinmap.json" > "$work/nofloor.json"
cp -r "$work/shal" "$work/shal2"; out=$(bash "$tool" rewrite --map "$work/nofloor.json" --suite-clone "$suite" "$work/shal2"); rc=$?
chk "a clone that does not hold the floor commit: exit 1" "$rc" 1
[[ $(cat "$work/shal2/.github/workflows/s.yml") == "$snap" ]] && ok "and leaves the pin alone (the floor is unavailable, which is not proof of a downgrade)" || no "pin changed although the floor is missing"
chk "the shipped map floors cicd-suite at ccc2914" "$(jq -r '.renames[] | select(.from == "hyperpolymath/cicd-suite") | .min_pin' "$root/config/repo-renames.json")" ccc291461f2a0eecc96112c186a6bcab8720341e
jq '(.renames[0].min_pin) = "abc"' "$root/config/repo-renames.json" > "$work/badpin.json"
chk "a malformed min_pin is refused (exit 2)" "$(bash "$tool" check --map "$work/badpin.json" "$work/clean" > /dev/null 2>&1; echo $?)" 2

# ---- usage ---------------------------------------------------------------------------------------------------------------
chk "no PATH is refused (exit 2)" "$(bash "$tool" check > /dev/null 2>&1; echo $?)" 2
chk "a missing path is refused (exit 2)" "$(bash "$tool" check "$work/nope" > /dev/null 2>&1; echo $?)" 2
chk "an unknown mode is refused (exit 2)" "$(bash "$tool" fix "$work/clean" > /dev/null 2>&1; echo $?)" 2
chk "--allow-unadmitted-targets is refused on check (exit 2)" "$(bash "$tool" check --allow-unadmitted-targets "$work/clean" > /dev/null 2>&1; echo $?)" 2
# directories: .git, node_modules and target are skipped; yml/yaml/adoc/md are read
mkdir -p "$work/dir/.git" "$work/dir/node_modules/p" "$work/dir/target" "$work/dir/docs"
for d in .git node_modules/p target; do printf 'uses: %s/x@%s\n' "$OLD" "$S1" > "$work/dir/$d/f.yml"; done
printf '    - uses: %s/actions/x@%s\n' "$OLD" "$S1" > "$work/dir/docs/snippet.adoc"
out=$(bash "$tool" check "$work/dir"); chk ".git, node_modules and target are skipped; a doc snippet is read" "$(grep -c 'snippet.adoc:1:' <<<"$out")/$(grep -c '\.git/\|node_modules\|target' <<<"$out")" "1/0"

# ---- --verify-remote: the canonical name, against a fake gh -------------------------------------------------------------
cat > "$work/fakegh" <<'GH'
#!/usr/bin/env bash
# fake gh for `api repos/OWNER/REPO --jq .full_name`: the answer comes from $FAKE_RESPONSES (lines "<owner/repo>=<full_name>|404|500")
repo=${2#repos/}
line=$(grep -i -m1 "^$repo=" "$FAKE_RESPONSES") || { echo "gh: Not Found (HTTP 404)" >&2; exit 1; }
case ${line#*=} in 404) echo "gh: Not Found (HTTP 404)" >&2; exit 1 ;; 500) echo "gh: Server Error (HTTP 500)" >&2; exit 1 ;; *) echo "${line#*=}" ;; esac
GH
chmod +x "$work/fakegh"
mkdir -p "$work/rem"; printf 'jobs:\n  a:\n    uses: actions/checkout@%s\n  b:\n    uses: hyperpolymath/proven-cicd-and-workflows/.github/workflows/x.yml@%s\n' "$S1" "$S1" > "$work/rem/r.yml"
vr() { FAKE_RESPONSES="$work/resp" RENAMES_REMOTE_CMD="$work/fakegh" bash "$tool" check --verify-remote "$work/rem" 2>&1; }
printf 'actions/checkout=actions/checkout\nhyperpolymath/proven-cicd-and-workflows=hyperpolymath/proven-cicd-and-workflows\n' > "$work/resp"
out=$(vr); chk "verify-remote: canonical names pass (exit 0)" "$?" 0
printf 'actions/checkout=actions/checkout\nhyperpolymath/proven-cicd-and-workflows=Hyperpolymath/Proven-CICD-and-Workflows\n' > "$work/resp"
vr > /dev/null; chk "verify-remote: a case-only difference is the same repository (exit 0)" "$?" 0
printf 'actions/checkout=actions/checkout\nhyperpolymath/proven-cicd-and-workflows=hyperpolymath/proven-cicd-new-name\n' > "$work/resp"
out=$(vr); rc=$?; chk "verify-remote: a redirect (full_name differs) fails (exit 1) and names the canonical repo" "$rc/$(grep -c 'canonical name is hyperpolymath/proven-cicd-new-name' <<<"$out")" "1/1"
printf 'actions/checkout=actions/checkout\nhyperpolymath/proven-cicd-and-workflows=404\n' > "$work/resp"
out=$(vr); rc=$?; chk "verify-remote: a repository that does not exist fails (exit 1)" "$rc/$(grep -c 'no such repository' <<<"$out")" "1/1"
printf 'actions/checkout=500\nhyperpolymath/proven-cicd-and-workflows=hyperpolymath/proven-cicd-and-workflows\n' > "$work/resp"
vr > /dev/null; chk "verify-remote: an API error cannot be verified: exit 2, never a pass" "$?" 2

# ---- the suite's own tree is clean (this is the check that runs in CI) ----------------------------------------------------
out=$(cd "$root" && bash "$tool" check --exceptions config/renamed-repo-exceptions.json .github actions templates docs README.adoc ARCHITECTURE.adoc CATALOGUE.adoc catalogue 2>&1); rc=$?
chk "the suite's shipped tree names no renamed repository (apart from the ledger)" "$rc" 0
chk "the ledger holds exactly the one reviewed exception" "$(grep -c '^KNOWN' <<<"$out")" 1

echo "renamed-repo-refs: $pass passed, $bad failed"
((bad == 0))
