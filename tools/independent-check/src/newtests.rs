// SPDX-License-Identifier: MPL-2.0
//! Do the new tests tell the old code from the new code? Runs the project's own test command on
//! the old code, on the old code with the new tests, and on the new code, and compares the
//! results test by test. This RUNS the code of the change: use it only where there is no secret.

use crate::common::{any_glob, changes, git, show, Config, Report, Status};
use crate::runner::{run_tests, Key, Outcome, Results, Worktree};
use crate::rust_tests as rt;
use std::collections::BTreeSet;
use std::fs;
use std::path::Path;

/// The new test text for each changed file, as it would look on old code. `None`: remove it.
type Overlay = Vec<(String, Option<String>)>;

fn overlay(
    repo: &Path,
    base: &str,
    head: &str,
    c: &Config,
    r: &mut Report,
) -> Result<(Overlay, bool), String> {
    let (mut out, mut code_changed) = (Vec::new(), false);
    for ch in changes(repo, base, head)? {
        let p = ch.path.as_str();
        let test = any_glob(&c.tests, p);
        if !ch.plain && (test || p.ends_with(".rs")) {
            code_changed |= !test;
            r.note(
                Status::NotChecked,
                format!("{p} is not a plain file (a link or a submodule), so it was not put on the old code"),
            );
            continue;
        }
        if test {
            out.push((
                ch.path.clone(),
                if ch.kind == 'D' {
                    None
                } else {
                    Some(show(repo, head, p)?)
                },
            ));
            continue;
        }
        if !p.ends_with(".rs") {
            continue;
        }
        let new = ch.new_text(repo, head)?;
        let old = ch.old_text(repo, base)?;
        if old.is_empty() {
            code_changed = true;
            if !rt::test_fns(&new).is_empty() {
                r.note(
                    Status::NotChecked,
                    format!("the tests inside the new file {p} have no old code to run on"),
                );
            }
            continue;
        }
        match rt::transplant(&old, &new) {
            Some(t) => {
                code_changed |= t.trim_end() != new.trim_end();
                if t.trim_end() != old.trim_end() {
                    out.push((ch.path.clone(), Some(t)));
                }
            }
            None => {
                code_changed = true;
                if rt::test_fns(&new) != rt::test_fns(&old) {
                    r.note(
                        Status::NotChecked,
                        format!("the test blocks in {p} do not line up with the old file"),
                    );
                }
            }
        }
    }
    Ok((out, code_changed))
}

fn put(dir: &Path, o: &[(String, Option<String>)]) -> Result<(), String> {
    for (p, t) in o {
        let f = dir.join(p);
        match t {
            Some(t) => {
                if let Some(d) = f.parent() {
                    fs::create_dir_all(d).map_err(|e| e.to_string())?;
                }
                fs::write(&f, t).map_err(|e| format!("{p}: {e}"))?;
            }
            None => fs::remove_file(&f).map_err(|e| format!("{p}: {e}"))?,
        }
    }
    Ok(())
}

fn says_control(name: &str, t: &rt::TestFn) -> bool {
    format!("{name} {} {}", t.above, t.raw)
        .to_lowercase()
        .split(|c: char| !c.is_alphabetic())
        .any(|w| w == "control" || w == "controls")
}

/// Could the test at `inner` (its path inside `file`) be the result `key`? The target of the test
/// binary gives the root file; other files are modules below its folder.
fn may_be(key: &Key, file: &str, inner: &str) -> bool {
    let target = key.0.split_once(' ').map_or("", |x| x.1);
    let at_end = |f: &str, t: &str| f == t || f.ends_with(&format!("/{t}"));
    if at_end(file, target) {
        return key.1 == inner;
    }
    let folder = target.rsplit_once('/').map_or("", |x| x.0);
    let below = file
        .strip_prefix(&format!("{folder}/"))
        .or_else(|| file.rsplit_once(&format!("/{folder}/")).map(|x| x.1));
    let Some(module) = below.and_then(|m| m.strip_suffix(".rs")) else {
        return false;
    };
    let module = module.trim_end_matches("/mod").replace('/', "::");
    key.1 == format!("{module}::{inner}")
}

/// A file that a module takes by `#[path]`: the file, the file that says so, and the module there.
type Named = (String, String, String);

fn named_files(repo: &Path, head: &str) -> Vec<Named> {
    // `git grep` fails when it finds nothing.
    let found = git(repo, &["grep", "-lz", "-F", "#[path", head, "--", "*.rs"]).unwrap_or_default();
    let mut out = Vec::new();
    for f in String::from_utf8_lossy(&found).split('\0') {
        let Some(from) = f.strip_prefix(&format!("{head}:")) else {
            continue;
        };
        for (path, module) in rt::path_modules(&show(repo, head, from).unwrap_or_default()) {
            // Inside an inline module the path starts below a folder of its name.
            let mut folder: Vec<&str> = from.split('/').collect();
            folder.pop();
            let inside: Vec<&str> = module.split("::").collect();
            folder.extend(&inside[..inside.len() - 1]);
            for step in path.split('/') {
                match step {
                    "." => {}
                    ".." => drop(folder.pop()),
                    _ => folder.push(step),
                }
            }
            out.push((folder.join("/"), from.to_string(), module));
        }
    }
    out
}

/// `may_be`, or the same for a file that says `#[path]` for this one, at most `deep` files up.
fn may_be_named(key: &Key, file: &str, inner: &str, named: &[Named], deep: usize) -> bool {
    may_be(key, file, inner)
        || deep > 0
            && named
                .iter()
                .filter(|n| n.0 == file)
                .any(|(_, from, module)| {
                    may_be_named(key, from, &format!("{module}::{inner}"), named, deep - 1)
                })
}

/// The results whose test says that it is a control, in its name, or in a comment on or in it.
/// When more than one test could be the result, each of them must say so.
fn labelled_controls(repo: &Path, head: &str, files: &[String], res: &Results) -> BTreeSet<Key> {
    let named = named_files(repo, head);
    let mut defs = Vec::new();
    for f in files {
        let Ok(text) = show(repo, head, f) else {
            continue;
        };
        for (name, t) in rt::test_fns(&text) {
            defs.push((f, says_control(&name, &t), t.path));
        }
    }
    res.keys()
        .filter(|k| {
            let mut found = defs
                .iter()
                .filter(|(f, _, p)| may_be_named(k, f, p, &named, 8))
                .peekable();
            found.peek().is_some() && found.all(|d| d.1)
        })
        .cloned()
        .collect()
}

/// Compares the three runs. `on_old` holds what the new tests did on the old code.
pub fn judge(
    r: &mut Report,
    base: &Results,
    on_old: &Results,
    head: &Results,
    code_changed: bool,
    labelled: &BTreeSet<Key>,
) {
    let bad = |m: &Results, k| m.get(k) == Some(&Outcome::Failed);
    for k in head.keys().filter(|k| bad(head, k)) {
        if bad(base, k) {
            r.note(
                Status::Fail,
                format!(
                    "`{}` fails on the new code, and failed before the change too",
                    k.1
                ),
            );
        } else {
            r.note(Status::Fail, format!("`{}` fails on the new code", k.1));
        }
    }
    for (k, o) in base {
        if *o != Outcome::Ignored
            && !k.0.starts_with("doc:")
            && matches!(head.get(k), None | Some(Outcome::Ignored))
        {
            r.note(
                Status::SignOff,
                format!("`{}` ran before the change and does not run now", k.1),
            );
        }
    }
    let new: Vec<_> = head
        .keys()
        .filter(|k| !base.contains_key(*k) && !k.0.starts_with("doc:"))
        .collect();
    let (mut told, mut control, mut unlabelled) = (0, 0, 0);
    let mut unrun: Vec<&str> = Vec::new();
    for k in &new {
        let n = &k.1;
        match (on_old.get(*k), head[*k]) {
            (_, Outcome::Failed) => {}
            (_, Outcome::Ignored) => r.note(Status::SignOff, format!("new test `{n}` is skipped")),
            (None, _) => unrun.push(n),
            (Some(Outcome::Failed), _) => told += 1,
            (Some(_), _) if labelled.contains(*k) => control += 1,
            (Some(_), _) if !code_changed => {}
            (Some(_), _) => {
                unlabelled += 1;
                r.note(
                    Status::Fail,
                    format!(
                    "new test `{n}` also passes on the old code and is not labelled as a control"
                ),
                );
            }
        }
    }
    let ran = |m: &Results| m.values().filter(|o| **o != Outcome::Ignored).count();
    if !unrun.is_empty() {
        r.note(
            Status::NotChecked,
            format!("{} new test(s) could not run on the old code, so nothing shows that they detect the fix: {}", unrun.len(), unrun.join(", ")),
        );
    } else if code_changed && !new.is_empty() && told == 0 && unlabelled == 0 {
        r.note(
            Status::SignOff,
            "no new test fails on the old code: every one is a control or is skipped",
        );
    }
    r.note(
        Status::Pass,
        format!("tests run: {} before, {} after", ran(base), ran(head)),
    );
    if new.is_empty() {
        r.note(
            if code_changed {
                Status::SignOff
            } else {
                Status::Pass
            },
            "no new test",
        );
    } else {
        r.note(
            Status::Pass,
            format!(
                "{} new test(s): {told} fail on the old code, {control} are labelled controls, {} could not run there",
                new.len(), unrun.len()
            ),
        );
    }
    if !new.is_empty() && !code_changed {
        r.note(
            Status::SignOff,
            "only tests changed, so there is no fix for them to detect",
        );
    }
    // A changed test must also tell the two apart, or the change to it had no effect.
    for k in on_old.keys().filter(|k| {
        bad(on_old, k) && base.get(*k) == Some(&Outcome::Ok) && head.get(*k) == Some(&Outcome::Ok)
    }) {
        r.note(
            Status::SignOff,
            format!(
                "the changed test `{}` fails on the old code and passes on the new code",
                k.1
            ),
        );
    }
}

/// Runs the new tests on the old code in `dir`. One file that needs the new code must not hide
/// what the others show, so after a failed build each file is tried alone.
fn run_on_old(
    r: &mut Report,
    dir: &Path,
    over: &Overlay,
    old: &Results,
    c: &Config,
    work: &Path,
) -> Result<Results, String> {
    const EARLY: &str = "a test program stopped on the old code before it reported a result";
    put(dir, over)?;
    if let Ok(x) = run_tests(dir, &c.test, &work.join("old-with-new-tests.log"), None) {
        if x.stopped_early() {
            r.note(Status::NotChecked, EARLY);
        }
        return Ok(x.results);
    }
    let mut out = Results::new();
    for (n, one) in over.iter().enumerate() {
        git(dir, &["checkout", "--quiet", "--force", "HEAD", "--", "."])?;
        git(dir, &["clean", "--quiet", "-fd"])?;
        put(dir, std::slice::from_ref(one))?;
        let log = work.join(format!("old-with-new-tests.{n}.log"));
        match run_tests(dir, &c.test, &log, None) {
            Ok(x) => {
                if x.stopped_early() {
                    r.note(Status::NotChecked, format!("{EARLY} ({})", one.0));
                }
                out.extend(x.results.into_iter().filter(|(k, o)| old.get(k) != Some(o)));
            }
            Err(e) => r.note(
                Status::NotChecked,
                format!("the new {} on the old code: {e}", one.0),
            ),
        }
    }
    Ok(out)
}

pub fn run(repo: &Path, base: &str, head: &str, c: &Config, work: &Path) -> Result<Report, String> {
    let mut r = Report::new("new_tests");
    let (over, code_changed) = overlay(repo, base, head, c, &mut r)?;
    fs::create_dir_all(work).map_err(|e| e.to_string())?;
    let new = {
        let w = Worktree::new(repo, head, work.join("head"))?;
        match run_tests(&w.dir, &c.test, &work.join("head.log"), None) {
            Ok(x) => x,
            Err(e) => {
                r.note(Status::Fail, format!("the new code: {e}"));
                return Ok(r);
            }
        }
    };
    if new.stopped_early() {
        r.note(
            Status::Fail,
            "the test command fails on the new code although no test reports a failure: a test program stopped before it could report",
        );
    }
    let w = Worktree::new(repo, base, work.join("base"))?;
    let old = match run_tests(&w.dir, &c.test, &work.join("base.log"), None) {
        Ok(x) => x,
        Err(e) => {
            r.note(Status::NotChecked, format!("the old code: {e}"));
            return Ok(r);
        }
    };
    if old.stopped_early() {
        r.note(
            Status::NotChecked,
            "a test program stopped on the old code before it could report, so the comparison has gaps",
        );
    }
    let on_old = if over.is_empty() {
        Results::new()
    } else {
        run_on_old(&mut r, &w.dir, &over, &old.results, c, work)?
    };
    let files: Vec<String> = over.iter().map(|(p, _)| p.clone()).collect();
    let labelled = labelled_controls(repo, head, &files, &new.results);
    judge(
        &mut r,
        &old.results,
        &on_old,
        &new.results,
        code_changed,
        &labelled,
    );
    Ok(r)
}

#[cfg(test)]
mod tests {
    use super::*;
    use Outcome::{Failed, Ok};

    fn res(v: &[(&str, Outcome)]) -> Results {
        v.iter()
            .map(|(n, o)| (("b".to_string(), n.to_string()), *o))
            .collect()
    }
    fn status(
        base: &[(&str, Outcome)],
        on_old: &[(&str, Outcome)],
        head: &[(&str, Outcome)],
        labels: &[&str],
    ) -> Status {
        let mut r = Report::new("t");
        judge(
            &mut r,
            &res(base),
            &res(on_old),
            &res(head),
            true,
            &labels
                .iter()
                .map(|s| ("b".to_string(), s.to_string()))
                .collect(),
        );
        r.status
    }

    #[test]
    fn a_test_that_tells_old_from_new_passes() {
        assert_eq!(
            status(
                &[("a", Ok)],
                &[("a", Ok), ("n", Failed)],
                &[("a", Ok), ("n", Ok)],
                &[]
            ),
            Status::Pass
        );
    }

    #[test]
    fn a_test_that_passes_on_both_must_be_a_labelled_control() {
        // `d` detects the fix, so only the label of `n` decides.
        let (b, o, h) = (
            [("a", Ok)],
            [("a", Ok), ("d", Failed), ("n", Ok)],
            [("a", Ok), ("d", Ok), ("n", Ok)],
        );
        assert_eq!(status(&b, &o, &h, &[]), Status::Fail);
        assert_eq!(status(&b, &o, &h, &["n"]), Status::Pass);
    }

    #[test]
    fn a_result_belongs_to_one_place() {
        let k = |b: &str, n: &str| (b.to_string(), n.to_string());
        let unit = k("a src/lib.rs", "deep::tests::t");
        assert!(may_be(&unit, "crates/a/src/deep.rs", "tests::t"));
        assert!(may_be(&unit, "src/deep/mod.rs", "tests::t"));
        assert!(!may_be(&unit, "src/other.rs", "tests::t"));
        let x = k("x tests/x.rs", "smoke");
        assert!(may_be(&x, "a/tests/x.rs", "smoke"));
        assert!(!may_be(&x, "a/tests/y.rs", "smoke"));
        let named = [(
            "src/checks.rs".to_string(),
            "src/lib.rs".to_string(),
            "deep".to_string(),
        )];
        let lib = &unit;
        assert!(may_be_named(lib, "src/checks.rs", "tests::t", &named, 8));
        assert!(!may_be_named(lib, "src/checks.rs", "tests::t", &[], 8));
    }

    #[test]
    fn controls_alone_do_not_show_a_fix() {
        let (b, o, h) = ([("a", Ok)], [("a", Ok), ("n", Ok)], [("a", Ok), ("n", Ok)]);
        assert_eq!(status(&b, &o, &h, &["n"]), Status::SignOff);
    }

    #[test]
    fn a_missing_result_is_not_a_pass() {
        assert_eq!(
            status(&[("a", Ok)], &[], &[("a", Ok), ("n", Ok)], &[]),
            Status::NotChecked
        );
        assert_eq!(
            status(
                &[("a", Ok), ("gone", Ok)],
                &[("n", Failed)],
                &[("a", Ok), ("n", Ok)],
                &[]
            ),
            Status::SignOff
        );
        assert_eq!(
            status(&[("a", Ok)], &[], &[("a", Failed)], &[]),
            Status::Fail
        );
    }
}
