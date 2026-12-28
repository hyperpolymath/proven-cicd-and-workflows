// SPDX-License-Identifier: MPL-2.0
//! Do the new tests tell the old code from the new code? Runs the project's own test command on
//! the old code, on the old code with the new tests, and on the new code, and compares the
//! results test by test. This RUNS the code of the change: use it only where there is no secret.

use crate::common::*;
use crate::rust_tests as rt;
use std::collections::{BTreeMap, BTreeSet};
use std::fs::{self, File};
use std::path::{Path, PathBuf};
use std::process::Command;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Outcome {
    Ok,
    Failed,
    Ignored,
}

/// (test binary, test path) to outcome.
pub type Results = BTreeMap<(String, String), Outcome>;

/// Reads the output of `cargo test`. The code under test writes to the same stream, so hostile
/// code could forge a line: this check answers honest mistakes, not an attack.
pub fn parse(log: &str) -> Results {
    let mut out = Results::new();
    let mut bin = String::from("?");
    for line in log.lines() {
        let l = line.trim();
        if let Some(rest) = l.strip_prefix("Running ") {
            if let Some((what, exe)) = rest.rsplit_once(" (") {
                let exe = exe.trim_end_matches(')').rsplit('/').next().unwrap_or("");
                bin = format!(
                    "{} {}",
                    exe.rsplit_once('-').map_or(exe, |x| x.0),
                    what.trim_start_matches("unittests ")
                );
            }
        } else if let Some(rest) = l.strip_prefix("Doc-tests ") {
            bin = format!("doc:{rest}");
        } else if let Some((name, res)) =
            l.strip_prefix("test ").and_then(|r| r.split_once(" ... "))
        {
            let o = match res.split([',', ' ']).next().unwrap_or("") {
                "ok" => Outcome::Ok,
                "FAILED" => Outcome::Failed,
                "ignored" => Outcome::Ignored,
                _ => continue,
            };
            let name = name.trim_end_matches(" - should panic").to_string();
            out.insert((bin.clone(), name), o);
        }
    }
    out
}

/// `Err` when the test program could not be built: that says nothing about the code.
fn run_tests(dir: &Path, cmd: &[String], log: &Path) -> Result<Results, String> {
    let f = File::create(log).map_err(|e| e.to_string())?;
    let g = f.try_clone().map_err(|e| e.to_string())?;
    Command::new(&cmd[0])
        .args(&cmd[1..])
        .current_dir(dir)
        .env("CARGO_TERM_COLOR", "never")
        .stdout(f)
        .stderr(g)
        .status()
        .map_err(|e| format!("{} did not start: {e}", cmd[0]))?;
    let text = String::from_utf8_lossy(&fs::read(log).map_err(|e| e.to_string())?).into_owned();
    if text.contains("error: could not compile") {
        let why = text
            .lines()
            .find(|l| l.starts_with("error"))
            .unwrap_or("")
            .to_string();
        return Err(format!("does not compile ({why})"));
    }
    let res = parse(&text);
    if res.is_empty() {
        return Err(format!(
            "no test ran: {}",
            text.lines().last().unwrap_or("no output")
        ));
    }
    Ok(res)
}

struct Worktree<'a> {
    repo: &'a Path,
    dir: PathBuf,
}

impl<'a> Worktree<'a> {
    fn new(repo: &'a Path, rev: &str, dir: PathBuf) -> Result<Self, String> {
        let d = dir.to_str().ok_or("work path is not UTF-8")?;
        git(repo, &["worktree", "add", "--detach", "--force", d, rev])?;
        Ok(Worktree { repo, dir })
    }
}

impl Drop for Worktree<'_> {
    fn drop(&mut self) {
        let _ = git(
            self.repo,
            &["worktree", "remove", "--force", &self.dir.to_string_lossy()],
        );
    }
}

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
        if any_glob(&c.tests, p) {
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
        let new = if ch.kind == 'D' {
            String::new()
        } else {
            show(repo, head, p)?
        };
        let old = if ch.kind == 'A' {
            String::new()
        } else {
            show(repo, base, p)?
        };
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

fn last(name: &str) -> &str {
    name.rsplit("::").next().unwrap_or(name)
}

/// Names of tests that say they are a control, in their name, or in a comment on or in the test.
fn labelled_controls(repo: &Path, head: &str, files: &[String]) -> BTreeSet<String> {
    let mut out = BTreeSet::new();
    for f in files {
        let Ok(text) = show(repo, head, f) else {
            continue;
        };
        for (name, t) in rt::test_fns(&text) {
            let above = text
                .find(&format!("fn {name}("))
                .map(|i| {
                    let mut c: Vec<&str> = text[..i]
                        .lines()
                        .rev()
                        .skip(1)
                        .take_while(|l| {
                            let l = l.trim_start();
                            l.starts_with("#[") || l.starts_with("//")
                        })
                        .collect();
                    c.reverse();
                    c.join(" ")
                })
                .unwrap_or_default();
            let words = format!("{name} {above} {}", t.body).to_lowercase();
            if words
                .split(|c: char| !c.is_alphabetic())
                .any(|w| w == "control" || w == "controls")
            {
                out.insert(name);
            }
        }
    }
    out
}

/// Compares the three runs. `on_old` holds what the new tests did on the old code.
pub fn judge(
    r: &mut Report,
    base: &Results,
    on_old: &Results,
    head: &Results,
    code_changed: bool,
    labelled: &BTreeSet<String>,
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
            (Some(_), _) if labelled.contains(last(n)) => control += 1,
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

pub fn run(repo: &Path, base: &str, head: &str, c: &Config, work: &Path) -> Result<Report, String> {
    let mut r = Report::new("new_tests");
    let (over, code_changed) = overlay(repo, base, head, c, &mut r)?;
    fs::create_dir_all(work).map_err(|e| e.to_string())?;
    let new = {
        let w = Worktree::new(repo, head, work.join("head"))?;
        match run_tests(&w.dir, &c.test, &work.join("head.log")) {
            Ok(x) => x,
            Err(e) => {
                r.note(Status::Fail, format!("the new code: {e}"));
                return Ok(r);
            }
        }
    };
    let w = Worktree::new(repo, base, work.join("base"))?;
    let old = match run_tests(&w.dir, &c.test, &work.join("base.log")) {
        Ok(x) => x,
        Err(e) => {
            r.note(Status::NotChecked, format!("the old code: {e}"));
            return Ok(r);
        }
    };
    let mut on_old = Results::new();
    if !over.is_empty() {
        put(&w.dir, &over)?;
        match run_tests(&w.dir, &c.test, &work.join("old-with-new-tests.log")) {
            Ok(x) => on_old = x,
            // One file that needs the new code must not hide what the others show.
            Err(_) => {
                for (n, one) in over.iter().enumerate() {
                    git(
                        &w.dir,
                        &["checkout", "--quiet", "--force", "HEAD", "--", "."],
                    )?;
                    git(&w.dir, &["clean", "--quiet", "-fd"])?;
                    put(&w.dir, std::slice::from_ref(one))?;
                    match run_tests(
                        &w.dir,
                        &c.test,
                        &work.join(format!("old-with-new-tests.{n}.log")),
                    ) {
                        Ok(x) => {
                            on_old.extend(x.into_iter().filter(|(k, o)| old.get(k) != Some(o)))
                        }
                        Err(e) => r.note(
                            Status::NotChecked,
                            format!("the new {} on the old code: {e}", one.0),
                        ),
                    }
                }
            }
        }
    }
    let files: Vec<String> = over.iter().map(|(p, _)| p.clone()).collect();
    judge(
        &mut r,
        &old,
        &on_old,
        &new,
        code_changed,
        &labelled_controls(repo, head, &files),
    );
    Ok(r)
}

#[cfg(test)]
mod tests {
    use super::*;
    use Outcome::*;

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
            &labels.iter().map(|s| s.to_string()).collect(),
        );
        r.status
    }

    #[test]
    fn reads_cargo_output() {
        let log = "     Running unittests src/lib.rs (target/debug/deps/a_b-0123)\ntest t::x ... ok\ntest y ... FAILED\ntest z ... ignored, slow\n   Doc-tests a\ntest src/lib.rs - f (line 3) ... ok\n";
        let r = parse(log);
        assert_eq!(r[&("a_b src/lib.rs".into(), "t::x".into())], Ok);
        assert_eq!(r[&("a_b src/lib.rs".into(), "y".into())], Failed);
        assert_eq!(r[&("a_b src/lib.rs".into(), "z".into())], Ignored);
        assert!(r.keys().any(|k| k.0 == "doc:a"));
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
