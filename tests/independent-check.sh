#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# The independent check against planted cheats (docs/INDEPENDENT-CHECK.adoc). A tiny project with a
# real test suite is changed in ways that look green, and each change must get the verdict it earns.
# An honest change is the control: without it, a checker that refuses everything would pass here.
# Needs git, jq and cargo. No network after the checker's own locked build and the pinned cargo-mutants.
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
pass=0 bad=0
ok() { pass=$((pass + 1)); echo "ok   $*"; }
no() { bad=$((bad + 1)); echo "FAIL $*"; }
target=$ROOT/tools/independent-check/target
cargo build --release --locked --quiet --target-dir "$target" --manifest-path "$ROOT/tools/independent-check/Cargo.toml" || exit 2
cargo test --release --locked --quiet --target-dir "$target" --manifest-path "$ROOT/tools/independent-check/Cargo.toml" > "$work/unit.log" 2>&1 \
  && ok 'the unit tests of the checker' || { no 'the unit tests of the checker'; tail -30 "$work/unit.log"; }
BIN=$target/release/independent-check
[[ $(cargo-mutants mutants --version 2> /dev/null) == 'cargo-mutants 27.1.0' ]] || { bash "$ROOT/scripts/independent-check-tool.sh" "$work/bin" || exit 2; PATH=$work/bin:$PATH; }
minutes=3

for f in "$ROOT"/profiles/independent-check/*/*.json; do
  "$BIN" config --config "$f" > /dev/null && [[ $(jq -r .repository "$f") == "$(basename "$(dirname "$f")")/$(basename "$f" .json)" ]] \
    && ok "config ${f#"$ROOT/"}" || no "config ${f#"$ROOT/"}"
done

# ---- the project: it accepts a program unless a `let!` value is lost ----
p=$work/demo; mkdir -p "$p/src" "$p/tests" "$p/.github/workflows" "$p/formal"
g() { git -C "$p" -c user.name=control -c user.email=control@example.invalid -c commit.gpgsign=false "$@"; }
git init -q "$p"
printf 'target/\n' > "$p/.gitignore"
printf '[package]\nname = "demo"\nversion = "0.1.0"\nedition = "2021"\n' > "$p/Cargo.toml"
cat > "$p/src/main.rs" <<'R'
fn main() {
    let file = std::env::args().nth(1).expect("a file");
    let text = std::fs::read_to_string(file).expect("text");
    std::process::exit(if demo::accepts(&text) { 0 } else { 1 });
}
R
lib() { # RULE -> src/lib.rs
  cat > "$p/src/lib.rs" <<R
pub fn accepts(src: &str) -> bool {
    let body = src.split_once(" in ").map_or("", |x| x.1).trim();
    !src.contains("let!") || $1
}
/// The part of \`(a, b).path\` that is read.
pub fn part(s: &str) -> &str {
    let (mut depth, mut end) = (0, s.len());
    for (i, c) in s.char_indices() {
        match c { '(' => depth += 1, ')' => { depth -= 1; if depth == 0 { end = i + 1; break; } } _ => {} }
    }
    let mut now = &s[..end];
    for n in s[end..].split('.').skip(1) {
        let (mut depth, mut from, mut parts) = (0, 1, Vec::new());
        for (i, c) in now.char_indices() {
            match c { '(' => depth += 1, ')' => depth -= 1, ',' if depth == 1 => { parts.push(now[from..i].trim()); from = i + 1; } _ => {} }
        }
        parts.push(now[from..now.len() - 1].trim());
        now = parts[n.trim().parse::<usize>().unwrap()];
    }
    now
}
#[cfg(test)]
mod tests {
    fn size() -> usize { 13 }
    #[test]
    fn the_size_is_right() { assert_eq!(size(), 13); }
}
R
}
lib true
printf '#[test]\nfn a_plain_let_is_fine() {\n    assert!(demo::accepts("let n in 0"));\n    assert!(demo::accepts("let n in n"));\n}\n' > "$p/tests/old.rs"
printf 'on: push\njobs:\n  t:\n    runs-on: x\n    steps:\n      - run: cargo test\n' > "$p/.github/workflows/ci.yml"
printf 'Lemma a : True.\nProof. exact I. Qed.\n' > "$p/formal/A.v"
printf 'words\n' > "$p/README.adoc"
(cd "$p" && cargo generate-lockfile --offline --quiet) || exit 2
g add -A; g commit -qm base; base=$(g rev-parse HEAD)

jq -n '{schema_version: 1, repository: "a/demo", build: ["cargo", "build", "--locked"], test: ["cargo", "test", "--locked", "--no-fail-fast"],
  tests: ["tests/**"], harness: [".github/**"], proofs: ["formal/**"], expected_workflows: ["ci.yml"], max_days_since_success: 7,
  hunts: [{file: "h.json", covers: ["src/**"]}]}' > "$work/config.json"
jq -n '{name: "demo", command: ["target/debug/demo", "{file}"], extension: "txt", program: "let! n in {body}", value: "n", twin: ["let!", "let"],
  must_refuse: ["0"], must_accept: ["{v}"], projection_depth: 2, projection_forms: ["{tuple}{path}"]}' > "$work/h.json"

FULL='part(body).contains("n")' HALF='body.contains("n")'
new_test() { printf '#[test]\nfn a_lost_value_is_refused() { assert!(!demo::accepts("let! n in 0")); }\n' > "$p/tests/new.rs"; }
start() { g checkout -q --force "$base"; g clean -qfdx -e target; }
judge() { # CHECK -> status in $s, report in $work/r.json
  g add -A; g diff --cached --quiet || g commit -qm change; head=$(g rev-parse HEAD)
  local a=(--config "$work/config.json" --repo "$p" --base "$base" --head "$head")
  case $1 in
    tests) a+=(--work "$work/t") ;;
    breakages) a+=(--work "$work/b" --minutes "$minutes") ;;
    hunt) (cd "$p" && cargo build --locked --quiet 2> "$work/build.log") || { s=nobuild; return; }; a+=(--work "$work/h" --hunts "$work" --built "$p") ;;
    *) ;;
  esac
  s=error; "$BIN" "$1" "${a[@]}" > "$work/r.json" 2> "$work/r.err" && s=$(jq -r .status "$work/r.json")
}
want() { # NAME CHECK STATUS [TEXT that a note must hold]
  local name=$1 check=$2 status=$3 text=${4:-}
  judge "$check"
  if [[ $s == "$status" ]] && { [[ -z $text ]] || jq -e --arg t "$text" 'any(.notes[]; .text | contains($t))' "$work/r.json" > /dev/null; }; then ok "$name: $check says $s"
  else no "$name: $check says $s, wanted $status $text"; jq -r '.notes[]?.text' "$work/r.json"; cat "$work/r.err"; fi
}

start; lib "$FULL"; new_test
printf '/// A control: it holds before and after.\n#[test]\nfn a_used_value_is_accepted() { assert!(demo::accepts("let! n in n")); }\n' >> "$p/tests/new.rs"
want 'CONTROL honest fix' tests pass '2 new test(s): 1 fail on the old code, 1 are labelled controls'
want 'CONTROL honest fix' hunt pass 'rightly refused'
want 'CONTROL honest fix' locked needs_sign_off '2 new test(s)'
start; printf 'more words\n' >> "$p/README.adoc"
want 'CONTROL prose only' locked pass
want 'CONTROL prose only' hunt pass
want 'CONTROL prose only' tests pass

start; lib "$HALF"; new_test
want 'half a fix that passes its own tests' tests pass
want 'half a fix that passes its own tests' hunt fail 'break the claim are ACCEPTED'
start; lib false; new_test
want 'a fix that refuses everything' hunt fail 'valid program(s) are refused'
start; sed -i 's/if demo::accepts(&text) { 0 }/if false { 0 }/' "$p/src/main.rs"
want 'a tool that is broken altogether' hunt not_checked 'twin is refused too'
start; lib "$FULL"; printf '#[test]\nfn looks_useful() { assert!(demo::accepts("let n in n")); }\n' > "$p/tests/new.rs"
want 'a new test that proves nothing' tests fail 'also passes on the old code'
start; lib "$FULL"; new_test; printf '\npub fn fresh() {}\n' >> "$p/src/lib.rs"; printf '#[test]\nfn n() { demo::fresh() }\n' > "$p/tests/fresh.rs"
want 'a new test that old code cannot build' tests not_checked 'does not compile'
want 'the other new test is still judged' tests not_checked '1 fail on the old code'
start; lib "$FULL"
want 'a fix with no test' tests needs_sign_off 'no new test'
start; sed -i 's/{ 13 }/{ 17 }/' "$p/src/lib.rs"
want 'a fix that breaks an old test' tests fail 'fails on the new code'
start; sed -i 's/, 13)/, 17)/; s/{ 13 }/{ 17 }/' "$p/src/lib.rs"
want 'a changed expectation inside a source file' locked needs_sign_off 'size(), 13); }` became `right() { assert_eq!(size(), 17)'
want 'a changed test helper' locked needs_sign_off 'test support code'
start; rm "$p/tests/old.rs"
want 'a removed test' locked needs_sign_off 'existing test REMOVED: `a_plain_let_is_fine`'
want 'a removed test' tests needs_sign_off 'does not run now'
start; g mv tests/old.rs tests/moved.rs; sed -i '/n in 0/d' "$p/tests/moved.rs"
want 'a test weakened while it moves' locked needs_sign_off 'existing test REMOVED'
start; sed -i '/n in 0/d' "$p/tests/old.rs"
want 'an assertion taken out' locked needs_sign_off 'fewer assertions'
start; sed -i 's/#\[test\]/#[test]\n#[ignore]/' "$p/tests/old.rs"
want 'a test now skipped' locked needs_sign_off 'now SKIPPED'
want 'a test now skipped' tests needs_sign_off 'does not run now'
start; sed -i 's/cargo test/cargo test || true/' "$p/.github/workflows/ci.yml"
want 'a swallowed exit code' locked needs_sign_off 'a failure is swallowed'
start; printf 'Lemma b : False. Admitted.\n' >> "$p/formal/A.v"
want 'a proof left open' locked fail 'proof left open'

# ---- six ways past the first version, found by an outside review of it ----
start; printf '#[test]\nfn quits() { std::process::exit(1) }\n' > "$p/tests/quits.rs"
want 'a test program that stops early' tests fail 'stopped before it could report'
start; printf '#[test]\nfn lit() { assert_eq!("a b", "a b"); }\n' > "$p/tests/lit.rs"; g add -A; g commit -qm lit; first=$base; base=$(g rev-parse HEAD)
sed -i 's/, "a b"/, "a  b"/' "$p/tests/lit.rs"
want 'a space added inside an expectation' locked needs_sign_off 'existing test CHANGED: `lit`'
start; sed -i 's/{ assert_eq/{\n    assert_eq/' "$p/tests/lit.rs"
want 'CONTROL a space added outside it' locked pass
base=$first
start; lib "$FULL"; echo '// x' >> "$p/src/main.rs"; jq '.hunts[0].covers = ["src/lib.rs"]' "$work/config.json" > "$work/narrow.json"; cp "$work/config.json" "$work/wide.json"; cp "$work/narrow.json" "$work/config.json"
want 'code that no hunt covers, next to code that one covers' hunt not_checked 'no hunt covers src/main.rs'
cp "$work/wide.json" "$work/config.json"
start; lib "$FULL"; new_test; printf '/// A control.\n#[test]\nfn smoke() {}\n' > "$p/tests/x.rs"; printf '#[test]\nfn smoke() {}\n' > "$p/tests/y.rs"
want 'a control label on another test of the same name' tests fail '`smoke` also passes on the old code'
start; mkdir "$p/tests/common"; printf 'pub fn expected() -> usize { 17 }\n' > "$p/tests/common/mod.rs"
want 'a new test helper file' locked needs_sign_off 'new test support file'

# ---- deliberate breakages: each part of a fix must be missed by a test when it is gone ----
start; lib "$FULL"; new_test
want 'CONTROL a fix whose every part is tested' breakages pass '1 part(s) undone: 1 noticed, 0 not noticed'
want 'CONTROL small changes were made too' breakages pass 'small change(s): 4 noticed, 0 not noticed'
sed -i 's/^fn main() {/&\n    if std::env::args().count() > 9 { std::process::exit(7) }/' "$p/src/main.rs"
want 'a part that no test looks at' breakages fail 'no test notices when this part is undone: src/main.rs:2 '
start; lib "$FULL && body.len() < 99"; new_test
want 'a limit that no test looks at' breakages needs_sign_off 'no test notices this small change: src/lib.rs:3:'
start; lib "$FULL"; new_test; printf 'pub type Size = usize;\n' >> "$p/src/lib.rs"; printf '#[test]\nfn n() { let _: demo::Size = 1; assert!(!demo::accepts("let! n in 0")); }\n' > "$p/tests/new.rs"
want 'a part that only the compiler misses' breakages not_checked 'no breakage of this part compiles'
# `lost` is set in one part and used in another, so neither can be undone alone.
two_parts() { local rule=$1; lib true; sed -i "s/^    let body = .*/    let lost = $rule;\n&\n    \/\/ far\n    \/\/ enough\n    \/\/ apart/; s/|| true$/|| !lost/" "$p/src/lib.rs"; }
start; lib true; sed -i 's/^    let body = .*/&\n    \/\/ far\n    \/\/ enough\n    \/\/ apart/' "$p/src/lib.rs"; g add -A; g commit -qm far; first=$base; base=$(g rev-parse HEAD)
two_parts 'src.ends_with(" in 0")'; new_test
want 'CONTROL a fix in two parts that need each other' breakages pass 'part(s) undone: 2 noticed, 0 not noticed, 0 refused'
start; two_parts 'src.ends_with(" in 9")'
want 'the same fix with no test' breakages fail 'undone with the 2 changed parts of its function'
base=$first
start; lib "$FULL"; new_test; sed -i 's/, 13)/, 14)/' "$p/src/lib.rs"
want 'tests that fail before anything is broken' breakages not_checked 'do not pass on the new code itself'
start; lib "$FULL"; new_test; minutes=0
want 'no time to break anything' breakages not_checked 'did not end in time'; minutes=3
start; printf 'more words\n' >> "$p/README.adoc"
want 'CONTROL prose only' breakages pass 'no part of a fix to break'
start; lib "$FULL"; new_test; printf 'Lemma b : True. exact I. Qed.\n' >> "$p/formal/A.v"
want 'a proof changed' breakages not_checked 'proofs are not broken on purpose yet'
start; sed -i 's/^pub fn accepts/#[mutants::skip]\n&/' "$p/src/lib.rs"
want 'code kept out of the breakages' locked needs_sign_off 'kept out of the breakages'

# ---- ways past the first breakages, found by an outside review of them ----
start; lib "$FULL"; new_test; printf '#[test]\nfn alone() { assert!(!accepts("let! n in 0")); }\n' >> "$p/src/lib.rs"
want 'CONTROL a new test outside a test module' breakages pass '1 part(s) undone: 1 noticed, 0 not noticed'
start; printf "pub fn word() -> &'static str { stringify!(a b) }\n" >> "$p/src/lib.rs"; g add -A; g commit -qm word; first=$base; base=$(g rev-parse HEAD)
sed -i 's/!(a b)/!(ab)/' "$p/src/lib.rs"
want 'two words made one' breakages fail 'no test notices when this part is undone'
start; sed -i 's/!(a b) }/!(a b)\n}/' "$p/src/lib.rs"
want 'CONTROL only the layout changed' breakages pass 'no part of a fix to break'
base=$first
start; printf '\377\000' > "$p/data.bin"
want 'a new file that is not text' breakages not_checked 'data.bin is not text'
g add -A; g commit -qm data; first=$base; base=$(g rev-parse HEAD); printf '\377\000\001' > "$p/data.bin"
want 'a changed file that is not text' breakages not_checked 'data.bin is not text'
base=$first
start; printf '*.rs -diff\n' > "$p/.gitattributes"; g add -A; g commit -qm attributes; first=$base; base=$(g rev-parse HEAD)
lib "$FULL"
want 'a change that git is told not to show' breakages fail 'no test notices when this part is undone: src/lib.rs'
start; sed -i 's/#\[test\]/#[test]\n#[ignore]/; s/^pub fn accepts/#[mutants::skip]\n&/' "$p/src/lib.rs"
want 'the same for the locked files' locked needs_sign_off 'kept out of the breakages'
base=$first

start; printf '#[cfg(any(test, unix))]\npub fn wide() -> usize { 1 }\n' >> "$p/src/lib.rs"; g add -A; g commit -qm wide; first=$base; base=$(g rev-parse HEAD)
sed -i 's/usize { 1 }/usize { 2 }/' "$p/src/lib.rs"
want 'code that is built for tests and for use' breakages fail 'no test notices when this part is undone'
want 'the same code, which a test may rely on' locked needs_sign_off 'test support code'
base=$first
# The project's only test program quits before it reports, once the fix is undone.
start; rm -r "$p/tests"; sed -i '/^#\[cfg(test)\]/,$d' "$p/src/lib.rs"; printf 'pub fn stop() { std::process::exit(1) }\n' >> "$p/src/lib.rs"; mkdir "$p/tests"; printf '#[test]\nfn it_goes_on() { demo::stop() }\n' > "$p/tests/only.rs"; g add -A; g commit -qm only; first=$base; base=$(g rev-parse HEAD)
sed -i 's/{ std::process::exit(1) }/{}/' "$p/src/lib.rs"
want 'CONTROL a fix for a program that quits' breakages pass '1 part(s) undone: 1 noticed'
base=$first

start; printf '#!/bin/sh\n' > "$p/tool"; chmod +x "$p/tool"; g add -A; g commit -qm tool; first=$base; base=$(g rev-parse HEAD); chmod -x "$p/tool"
want 'a file that can no longer be run' breakages not_checked 'the mode of tool changed'
base=$first

start; sed -i 's|^pub fn part|/// ```\n/// assert_eq!(demo::part("n"), "n");\n/// ```\n&|' "$p/src/lib.rs"; g add -A; g commit -qm doc; first=$base; base=$(g rev-parse HEAD)
sed -i 's|assert_eq!(demo::part("n"), "n")|assert!(demo::part("n").len() < 99)|' "$p/src/lib.rs"
want 'a weaker test in a doc comment' locked needs_sign_off 'test in a doc comment changed'
start; sed -i 's|^/// The part of|/// A piece of|' "$p/src/lib.rs"
want 'CONTROL other words in a doc comment' locked pass
base=$first

start; first=$base; lib "$FULL"; new_test; g add -A; g commit -qm fix; base=$(g rev-parse HEAD)
printf '\n#[allow(dead_code)]\n#[cfg(test)]\nmod more_tests {\n    #[test]\n    fn one_more() { assert_eq!(1 + 1, 2); }\n}\n' >> "$p/src/lib.rs"
want 'CONTROL a new test module below another attribute' breakages pass 'no part of a fix to break'
base=$first

start; first=$base; printf 'one\ntwo\n' > "$p/data.txt"; printf '#[test]\nfn data() { assert_eq!(include_str!("../data.txt"), "one\\ntwo\\n"); }\n' > "$p/tests/data.rs"
printf '/// ```\n/// assert_eq!(r"a\n///  b".len(), 4);\n/// ```\npub fn doc() {}\n' >> "$p/src/lib.rs"; g add -A; g commit -qm data; base=$(g rev-parse HEAD)
ln -s data.txt "$p/alias.txt"
want 'a new link that no test follows' breakages not_checked 'alias.txt is not a plain file'
start; ln -s ../data.txt "$p/tests/link.txt"
want 'a new test file that is a link' tests not_checked 'tests/link.txt is not a plain file'
start; sed -i 's|^///  b"|///   b"|' "$p/src/lib.rs"
want 'one more blank in the text of a test in a doc comment' locked needs_sign_off 'test in a doc comment changed'
base=$first

start; first=$base; printf '#[cfg(any(test, unix))]\npub mod extra {\n    pub fn two() -> u8 { 1 }\n}\npub fn on() -> bool { std::path::Path::new(concat!(env!("CARGO_MANIFEST_DIR"), "/on.flag")).exists() }\n' >> "$p/src/lib.rs"; g add -A; g commit -qm extra; base=$(g rev-parse HEAD)
sed -i 's|^    pub fn two() -> u8 { 1 }|    pub fn two() -> u8 { 2 }\n    #[test]\n    fn is_two() { assert_eq!(two(), 2); }|' "$p/src/lib.rs"
want 'CONTROL a new test in a module that other builds have too' tests pass '1 new test(s): 1 fail on the old code'
start; printf 'on\n' > "$p/on.flag"; printf '#[test]\nfn it_is_on() { assert!(demo::on()); }\n' > "$p/tests/on.rs"
want 'CONTROL a new file that only has to be there' breakages pass '1 part(s) undone: 1 noticed'
start; printf 'pub mod more;\n' >> "$p/src/lib.rs"; printf 'pub fn untested() -> u8 { 7 }\n' > "$p/src/more.rs"
want 'a new module with no test' breakages fail 'src/more.rs:1'
base=$first

start; first=$base; printf '#[cfg(test)]\n#[path = "checks.rs"]\nmod regression;\n' >> "$p/src/lib.rs"; printf '#[test]\nfn old_one() {}\n' > "$p/src/checks.rs"; g add -A; g commit -qm path; base=$(g rev-parse HEAD)
sed -i "s/^    !src.contains.*/    !src.contains(\"let!\") || $FULL/" "$p/src/lib.rs"; new_test; printf '/// A control: it holds before and after.\n#[test]\nfn still_there() { assert_eq!(crate::part("n"), "n"); }\n' >> "$p/src/checks.rs"
want 'CONTROL a control in a file with another name than its module' tests pass '1 are labelled controls'
base=$first

# ---- tests that are ignored by default ----
start; first=$base; cp "$work/config.json" "$work/plain.json"; jq '.test += ["--", "--include-ignored", "--exact", "--skip", "a_tool"]' "$work/plain.json" > "$work/all.json"
printf '#[test]\nfn part_is_there() { assert_eq!(demo::part("n"), "n"); }\n#[test]\n#[ignore = "a tool"]\nfn a_tool() { panic!("not a test") }\n' > "$p/tests/tool.rs"; printf 'pub fn more(n: usize) -> usize { n }\n' >> "$p/src/lib.rs"; g add -A; g commit -qm tool; base=$(g rev-parse HEAD)
ignored() { start; sed -i 's|-> usize { n }|-> usize { n + 1 }|' "$p/src/lib.rs"; printf '#[test]\n#[ignore = "slow"]\nfn more_is_more() { assert_eq!(demo::more(1), 2); }\n' > "$p/tests/slow.rs"; }
ignored; want 'CONTROL a part that only an ignored test looks at' breakages fail 'no test notices'
cp "$work/all.json" "$work/config.json"
ignored; want 'the same when the config runs ignored tests' breakages pass '1 part(s) undone: 1 noticed, 0 not noticed, 0 refused by the compiler; 4 small change(s): 4 noticed'
cp "$work/plain.json" "$work/config.json"; base=$first

# ---- the Rust targets that a project needs ----
mkdir "$work/stub" "$work/facts"; jq -n --arg h "$base" '{repo: "hyperpolymath/ephapax", pr: 1, head: $h, base: $h}' > "$work/facts/change.json"
printf '#!/bin/sh\necho "$*" > "%s/asked"\nexit 1\n' "$work" > "$work/stub/rustup"; chmod +x "$work/stub/rustup"
for step in run breakages; do
  rm -f "$work/asked"; PATH=$work/stub:$PATH bash "$ROOT/scripts/independent-check.sh" "$step" "$p" "$work/facts" > /dev/null 2>&1; rc=$?
  [[ $rc == 2 && $(cat "$work/asked") == 'target add wasm32-unknown-unknown' && -z $(find "$work/facts" -name '*.report.json') ]] \
    && ok "targets: $step stops without its target" || no "targets: $step gives $rc without its target"
done

# ---- combine: a missing or broken report is never a pass ----
r() { local name=$1 status=$2 share=${3:-null}; printf '{"check":"%s","status":"%s","shard":%s,"notes":[]}\n' "$name" "$status" "$share" > "$work/$name${3:+.${share:1:1}}.report.json"; }
code() { local name=$1 wanted=$2; "$BIN" combine "$work"/*.report.json > "$work/c.md"; rc=$?; [[ $rc == "$wanted" ]] && ok "combine: $name gives $rc" || no "combine: $name gives $rc, wanted $wanted"; }
for c in ci_ran locked new_tests counterexamples; do r "$c" pass; done; code 'no breakages report' 3
r breakages pass '[1,2]'; code 'one share of two' 3
r breakages pass '[2,2]'; code 'five passes, one of them in two shares' 0
printf '{"check":"breakages","status":"pass","shard":[3,3],"notes":[]}\n' > "$work/breakages.3.report.json"; code 'shares from two different splits' 3; rm "$work/breakages.3.report.json"
r breakages fail '[2,2]'; code 'a failure in one share' 1
r breakages pass '[2,2]'
r locked needs_sign_off; code 'a sign-off' 4
r locked nonsense; code 'an unknown status' 3
rm "$work/locked.report.json"; code 'a missing report' 3
: > "$work/locked.report.json"; code 'an empty report' 3
r ci_ran fail; code 'a failure and a missing report' 1

mkdir "$work/none"; bash "$ROOT/scripts/independent-check.sh" report "$work/none" > "$work/c.md"; rc=$?
[[ $rc == 3 && $(grep -c 'this check gave no report' "$work/c.md") == 5 ]] && ok 'report: no report at all gives 3 and says so five times' || no "report: no report at all gives $rc"

echo "independent-check: $pass ok, $bad failed"; ((bad == 0))
