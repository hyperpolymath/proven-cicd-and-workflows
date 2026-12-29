// SPDX-License-Identifier: MPL-2.0
//! Does a test notice when a part of the fix is broken on purpose?
//!
//! Two kinds of breakage, both made on the new code with its new tests in place:
//! * each part of the change is undone, one at a time. No test notices: the check fails, because
//!   nothing would show it if that part were lost;
//! * `cargo-mutants` makes small changes inside each part. No test notices: a person must look,
//!   because some small changes alter nothing that matters.
//!
//! A breakage that does not compile is not evidence: the compiler refused it, not a test. This
//! RUNS the code of the change: use it only where there is no secret.

use crate::common::{changes, git, text, Config, Report, Status};
use crate::runner::{run_into, run_logged, run_tests, Run, Worktree};
use crate::rust_tests as rt;
use serde_json::Value;
use std::collections::BTreeMap;
use std::fs;
use std::path::Path;
use std::time::{Duration, Instant};

/// Changed lines closer together than this are undone together.
const NEAR: usize = 3;

/// One part of the change: lines `at..at + len` of the new file (from 0) came in place of `old`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Part {
    pub path: String,
    pub at: usize,
    pub len: usize,
    pub old: String,
    /// The change adds the whole file.
    pub added: bool,
}

impl Part {
    fn undo(&self, new: &str) -> String {
        let l: Vec<&str> = new.split_inclusive('\n').collect();
        format!(
            "{}{}{}",
            l[..self.at].concat(),
            self.old,
            l[self.at + self.len..].concat()
        )
    }
    fn name(&self, new: &str) -> String {
        let mut lines = new.lines().skip(self.at).take(self.len).map(str::trim);
        let first = lines
            .find(|l| l.len() > 1 && !l.starts_with("//"))
            .unwrap_or("(lines taken out)");
        let short: String = first.chars().take(70).collect();
        let to = self.at + self.len.max(1);
        let at = match self.at + 1 == to {
            true => format!("{to}"),
            false => format!("{}-{to}", self.at + 1),
        };
        format!("{}:{at} `{}`", self.path, short.replace('`', "'"))
    }
    fn holds(&self, m: &Mutant) -> bool {
        self.path == m.file && m.from <= self.at + self.len && m.to > self.at
    }
}

/// `-a,b +c,d` of a hunk header without context lines, as (start from 0, length) twice.
fn hunk(line: &str) -> Option<[(usize, usize); 2]> {
    let mut w = line.strip_prefix("@@ ")?.split(' ');
    let mut side = |sign: char| -> Option<(usize, usize)> {
        let s = w.next()?.strip_prefix(sign)?;
        let (a, n) = s.split_once(',').unwrap_or((s, "1"));
        let (a, n) = (a.parse::<usize>().ok()?, n.parse::<usize>().ok()?);
        // With no lines, git names the line before the place.
        Some((if n == 0 { a } else { a - 1 }, n))
    };
    Some([side('-')?, side('+')?])
}

/// For each line of `text`: is it inside test code?
fn test_lines(text: &str) -> Vec<bool> {
    let regions = rt::test_code(text);
    let mut at = 0;
    text.split_inclusive('\n')
        .map(|l| {
            let mid = at + (l.len() - l.trim_start().len());
            at += l.len();
            regions.iter().any(|(a, b)| *a <= mid && mid < *b)
        })
        .collect()
}

/// The unbroken runs of lines in `from..to` that are not test code, as (start, end).
fn runs(from: usize, to: usize, test: &[bool]) -> Vec<(usize, usize)> {
    let mut out: Vec<(usize, usize)> = Vec::new();
    for i in (from..to).filter(|i| test.get(*i) != Some(&true)) {
        match out.last_mut() {
            Some(r) if r.1 == i => r.1 = i + 1,
            _ => out.push((i, i + 1)),
        }
    }
    out
}

/// The parts of one changed file. Test code is left out, because undoing it would take away the
/// tests that should notice; so are comments and layout.
fn parts_of(path: &str, old: &str, new: &str, diff: &str) -> Vec<Part> {
    let rust = path.ends_with(".rs");
    let test = |t: &str| if rust { test_lines(t) } else { Vec::new() };
    let (old_test, new_test) = (test(old), test(new));
    let old_lines: Vec<&str> = old.split_inclusive('\n').collect();
    let new_lines: Vec<&str> = new.split_inclusive('\n').collect();
    let mut out: Vec<Part> = Vec::new();
    for [(oa, on), (na, nn)] in diff.lines().filter_map(hunk) {
        let mut before: String = runs(oa, oa + on, &old_test)
            .into_iter()
            .map(|(a, b)| old_lines[a..b].concat())
            .collect();
        let mut now = runs(na, na + nn, &new_test);
        if now.is_empty() {
            if before.is_empty() {
                continue;
            }
            now.push((na, na));
        }
        for (from, to) in now {
            // The old lines go with the first run.
            let old = std::mem::take(&mut before);
            if let Some(p) = out.last_mut() {
                let end = p.at + p.len;
                let whole = runs(end, from, &new_test)
                    .iter()
                    .map(|r| r.1 - r.0)
                    .sum::<usize>();
                if from - end < NEAR && whole == from - end {
                    p.old = format!("{}{}{old}", p.old, new_lines[end..from].concat());
                    p.len = to - p.at;
                    continue;
                }
            }
            out.push(Part {
                path: path.to_string(),
                at: from,
                len: to - from,
                old,
                added: false,
            });
        }
    }
    out.retain(|p| !rust || rt::essence(&p.undo(new)) != rt::essence(new));
    out
}

/// All the changed parts of the function that holds `p`, when there is more than one, and where the
/// function starts.
fn same_function<'a>(p: &Part, all: &'a [Part], new: &str) -> Option<(usize, Vec<&'a Part>)> {
    if !p.path.ends_with(".rs") {
        return None;
    }
    // The byte where line `n` starts.
    let byte = |n: usize| {
        new.split_inclusive('\n')
            .take(n)
            .map(str::len)
            .sum::<usize>()
    };
    let first = byte(p.at);
    let indent = new[first..].len() - new[first..].trim_start().len();
    let (from, to) = rt::function_at(new, first + indent)?;
    let group: Vec<&Part> = all
        .iter()
        .filter(|q| q.path == p.path && byte(q.at) >= from && byte(q.at + q.len) <= to)
        .collect();
    (group.len() > 1 && group.contains(&p)).then_some((from, group))
}

/// Every part of the change, and what cannot be broken by this check.
fn parts(
    repo: &Path,
    base: &str,
    head: &str,
    c: &Config,
    r: &mut Report,
) -> Result<Vec<Part>, String> {
    let mut out = Vec::new();
    for ch in changes(repo, base, head)? {
        let p = ch.path.as_str();
        // A lock file is generated, and a build with `--locked` refuses an old one anyway.
        if !c.is_code(p) || p.ends_with(".lock") {
            continue;
        }
        if crate::common::any_glob(&c.proofs, p) {
            r.note(
                Status::NotChecked,
                format!("proofs are not broken on purpose yet: {p}"),
            );
            continue;
        }
        if !ch.plain {
            r.note(
                Status::NotChecked,
                format!("{p} is not a plain file (a link or a submodule), so it was not broken"),
            );
            continue;
        }
        if ch.kind == 'D' {
            r.note(
                Status::NotChecked,
                format!("the removal of {p} was not undone"),
            );
            continue;
        }
        let new = text(repo, head, p)?;
        let old = if ch.kind == 'A' {
            Some(String::new())
        } else {
            text(repo, base, p)?
        };
        let plain = |t: Option<String>| t.filter(|t| !t.contains('\0'));
        // Before anything is read from them: a file that is not text looks empty.
        let (Some(old), Some(new)) = (plain(old), plain(new)) else {
            r.note(
                Status::NotChecked,
                format!("{p} is not text, so it was not broken"),
            );
            continue;
        };
        let diff = git(
            repo,
            &[
                "diff",
                "--no-renames",
                "--no-ext-diff",
                "--no-color",
                "--text",
                "--no-textconv",
                "-U0",
                base,
                head,
                "--",
                p,
            ],
        )?;
        let diff = String::from_utf8_lossy(&diff);
        let head_lines = || diff.lines().take_while(|l| !l.starts_with("@@ "));
        if head_lines().any(|l| l.starts_with("old mode ")) {
            r.note(
                Status::NotChecked,
                format!("the mode of {p} changed, and that was not undone"),
            );
        } else if head_lines().count() == diff.lines().count() {
            r.note(
                Status::NotChecked,
                format!("{p} changed, but no line of it did, so it was not broken"),
            );
        }
        let mut found = parts_of(p, &old, &new, &diff);
        for part in &mut found {
            part.added = ch.kind == 'A';
        }
        out.extend(found);
    }
    Ok(out)
}

/// A small change that `cargo-mutants` can make. Lines count from 1.
#[derive(Debug, Clone, PartialEq, Eq)]
struct Mutant {
    file: String,
    name: String,
    from: usize,
    to: usize,
}

fn mutant(v: &Value) -> Option<Mutant> {
    let line = |k: &str| v["span"][k]["line"].as_u64().map(|n| n as usize);
    Some(Mutant {
        file: v["file"].as_str()?.to_string(),
        name: v["name"].as_str()?.to_string(),
        from: line("start")?,
        to: line("end")?,
    })
}

/// The `cargo mutants` command for the project's own test command, or `None` for another tool.
fn mutants_command(test: &[String], diff: &Path) -> Option<Vec<String>> {
    if test.first()? != "cargo" || test.get(1)? != "test" {
        return None;
    }
    // `--no-config`: a config file in the project could keep code out of this check.
    let mut a: Vec<String> = [
        "cargo",
        "mutants",
        "--no-config",
        "--workspace",
        "--in-diff",
    ]
    .map(String::from)
    .to_vec();
    a.push(diff.to_string_lossy().into_owned());
    // From `--` on, the words are for the test programs, not for `cargo`.
    let to_cargo = test.iter().position(|x| x == "--").unwrap_or(test.len());
    a.extend(
        test[2..to_cargo]
            .iter()
            .filter(|x| *x != "--workspace" && *x != "--no-fail-fast")
            .map(|x| format!("--cargo-arg={x}")),
    );
    a.extend(
        test[to_cargo..]
            .iter()
            .map(|x| format!("--cargo-test-arg={x}")),
    );
    Some(a)
}

fn with(mut cmd: Vec<String>, more: &[&str]) -> Vec<String> {
    cmd.extend(more.iter().map(ToString::to_string));
    cmd
}

fn list_mutants(
    dir: &Path,
    cmd: &[String],
    work: &Path,
    limit: Duration,
) -> Result<Vec<Mutant>, String> {
    if limit.is_zero() {
        return Err("there was no time left to ask for it".to_string());
    }
    let (list, log) = (
        work.join("mutants-list.json"),
        work.join("mutants-list.log"),
    );
    let file = |p: &Path| fs::File::create(p).map_err(|e| e.to_string());
    let cmd = with(cmd.to_vec(), &["--list", "--json"]);
    let status = run_into(dir, &cmd, file(&list)?, file(&log)?, Some(limit))?
        .ok_or_else(|| "it did not end in time".to_string())?;
    if !status.success() {
        let said = fs::read(&log).map_err(|e| e.to_string())?;
        return Err(String::from_utf8_lossy(&said)
            .lines()
            .last()
            .unwrap_or("")
            .to_string());
    }
    let list = fs::read(&list).map_err(|e| e.to_string())?;
    // It prints words instead of an empty list when the diff holds nothing that it can change.
    if list.iter().all(u8::is_ascii_whitespace) {
        return Ok(Vec::new());
    }
    let v: Value = serde_json::from_slice(&list).map_err(|e| e.to_string())?;
    v.as_array()
        .and_then(|a| a.iter().map(mutant).collect())
        .ok_or_else(|| "its list has an unknown form".to_string())
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Broken {
    Noticed,
    Survived,
    /// The compiler refused it.
    Unbuilt,
    NotRun,
}

fn last_phase(outcome: &Value) -> Option<&str> {
    outcome["phase_results"].as_array()?.last()?["phase"].as_str()
}

/// What a run on broken code shows. `ended`: the time for the whole check is over.
fn shown(run: Result<Run, String>, ended: bool) -> Broken {
    match run {
        Err(_) => Broken::Unbuilt,
        Ok(x) if x.success => Broken::Survived,
        // Stopped by the end of the whole check, or before any test program ran.
        Ok(x) if x.timed_out && (ended || !x.started) => Broken::NotRun,
        Ok(_) => Broken::Noticed,
    }
}

/// What `cargo-mutants` recorded. It writes the file as it goes, so a stopped run still counts.
fn outcomes(text: &str) -> Vec<(Mutant, Broken)> {
    let v: Value = serde_json::from_str(text).unwrap_or(Value::Null);
    let one = |o: &Value| {
        let b = match o["summary"].as_str()? {
            "CaughtMutant" => Broken::Noticed,
            // Only a test that hangs notices something; a build that hangs does not.
            "Timeout" if last_phase(o) == Some("Test") => Broken::Noticed,
            "Timeout" => Broken::NotRun,
            "MissedMutant" => Broken::Survived,
            "Unviable" => Broken::Unbuilt,
            _ => return None,
        };
        Some((mutant(&o["scenario"]["Mutant"])?, b))
    };
    v["outcomes"]
        .as_array()
        .map_or(Vec::new(), |a| a.iter().filter_map(one).collect())
}

/// Shares the parts out so that each shard has about the same number of breakages to run.
fn shard(weights: &[usize], k: usize, n: usize) -> Vec<usize> {
    let mut order: Vec<usize> = (0..weights.len()).collect();
    order.sort_by_key(|i| (std::cmp::Reverse(weights[*i]), *i));
    let mut load = vec![0; n];
    let mut mine = Vec::new();
    for i in order {
        let to = (0..n).min_by_key(|s| (load[*s], *s)).unwrap_or(0);
        load[to] += weights[i];
        if to == k {
            mine.push(i);
        }
    }
    mine.sort_unstable();
    mine
}

/// The verdict from what happened to each part and to the small changes in it.
fn judge(r: &mut Report, undone: &[(String, Broken)], small: &[Vec<(String, Broken)>]) {
    let count = |b: Broken| undone.iter().filter(|x| x.1 == b).count();
    for ((name, undo), inside) in undone.iter().zip(small) {
        let of = |b: Broken| inside.iter().filter(move |x| x.1 == b);
        if *undo == Broken::Survived {
            r.note(
                Status::Fail,
                format!("no test notices when this part is undone: {name}"),
            );
        }
        for (m, _) in of(Broken::Survived) {
            r.note(
                Status::SignOff,
                format!("no test notices this small change: {m}"),
            );
        }
        let waiting = of(Broken::NotRun).count() + usize::from(*undo == Broken::NotRun);
        if waiting > 0 {
            r.note(
                Status::NotChecked,
                format!("{waiting} breakage(s) did not run in time: {name}"),
            );
        } else if *undo == Broken::Unbuilt
            && of(Broken::Noticed).count() + of(Broken::Survived).count() == 0
        {
            r.note(
                Status::NotChecked,
                format!("no breakage of this part compiles, so nothing shows that a test looks at it: {name}"),
            );
        }
    }
    // One small change can touch two parts, so it is counted by name.
    let all: BTreeMap<&str, Broken> = small
        .iter()
        .flatten()
        .map(|(n, b)| (n.as_str(), *b))
        .collect();
    let small_count = |b: Broken| all.values().filter(|x| **x == b).count();
    r.note(
        Status::Pass,
        format!(
            "{} part(s) undone: {} noticed, {} not noticed, {} refused by the compiler; {} small change(s): {} noticed, {} not noticed, {} refused by the compiler",
            undone.len() - count(Broken::NotRun),
            count(Broken::Noticed),
            count(Broken::Survived),
            count(Broken::Unbuilt),
            all.len() - small_count(Broken::NotRun),
            small_count(Broken::Noticed),
            small_count(Broken::Survived),
            small_count(Broken::Unbuilt),
        ),
    );
}

/// The checkout to break, with what is needed to put it back.
struct Bench<'a> {
    dir: &'a Path,
    work: &'a Path,
    end: Instant,
}

impl Bench<'_> {
    fn left(&self) -> Duration {
        self.end.saturating_duration_since(Instant::now())
    }

    /// Undoes `parts` together, from the end of each file so that line numbers stay right.
    /// A new file of which nothing is left is removed, or stays without content if `keep`.
    fn undo(&self, parts: &[&Part], keep: bool) -> Result<(), String> {
        let mut order = parts.to_vec();
        order.sort_by_key(|p| std::cmp::Reverse(p.at));
        for p in order {
            let f = self.dir.join(&p.path);
            let text = fs::read_to_string(&f).map_err(|e| format!("{}: {e}", p.path))?;
            let left = p.undo(&text);
            if p.added && left.is_empty() && !keep {
                fs::remove_file(&f)
            } else {
                fs::write(&f, left)
            }
            .map_err(|e| format!("{}: {e}", p.path))?;
        }
        Ok(())
    }

    fn restore(&self) -> Result<(), String> {
        git(
            self.dir,
            &["checkout", "--quiet", "--force", "HEAD", "--", "."],
        )
        .map(|_| ())
    }

    /// The diff that adds just `parts` to the new code, for `cargo-mutants`.
    fn diff(&self, parts: &[&Part], name: &str) -> Result<std::path::PathBuf, String> {
        self.undo(parts, true)?;
        let d = git(
            self.dir,
            &[
                "diff",
                "-R",
                "--no-ext-diff",
                "--no-color",
                "--text",
                "--no-textconv",
                "--src-prefix=a/",
                "--dst-prefix=b/",
            ],
        );
        self.restore()?;
        let f = self.work.join(name);
        fs::write(&f, d?).map_err(|e| e.to_string())?;
        Ok(f)
    }

    fn try_undone(
        &self,
        parts: &[&Part],
        log: &str,
        cmd: &[String],
        limit: Duration,
    ) -> Result<Broken, String> {
        let did = self.try_once(parts, log, cmd, limit, false)?;
        // A module that is gone does not compile, and that says nothing about its tests.
        if did == Broken::Unbuilt && parts.iter().any(|p| p.added) {
            return self.try_once(parts, &format!("{log}.empty"), cmd, limit, true);
        }
        Ok(did)
    }

    fn try_once(
        &self,
        parts: &[&Part],
        log: &str,
        cmd: &[String],
        limit: Duration,
        keep: bool,
    ) -> Result<Broken, String> {
        if self.left().is_zero() {
            return Ok(Broken::NotRun);
        }
        self.undo(parts, keep)?;
        let run = run_tests(
            self.dir,
            cmd,
            &self.work.join(format!("undone.{log}.log")),
            Some(limit.min(self.left())),
        );
        self.restore()?;
        Ok(shown(run, self.left().is_zero()))
    }

    fn small(&self, cmd: Vec<String>, limit: Duration) -> Result<Vec<(Mutant, Broken)>, String> {
        let out = self.work.join("mutants");
        let secs = limit.as_secs().to_string();
        let cmd = with(
            cmd,
            &[
                "--in-place",
                "--baseline=skip",
                "--test-workspace=true",
                "--no-shuffle",
                "--timeout",
                &secs,
                "--output",
                &out.to_string_lossy(),
            ],
        );
        run_logged(
            self.dir,
            &cmd,
            &self.work.join("mutants.log"),
            Some(self.left()),
        )?;
        self.restore()?;
        Ok(outcomes(
            &fs::read_to_string(out.join("mutants.out/outcomes.json")).unwrap_or_default(),
        ))
    }
}

pub struct Limits {
    /// This run's share: shard `shard.0` of `shard.1`, from 1.
    pub shard: (usize, usize),
    pub minutes: u64,
}

pub fn run(
    repo: &Path,
    base: &str,
    head: &str,
    c: &Config,
    work: &Path,
    l: &Limits,
) -> Result<Report, String> {
    let mut r = Report::new("breakages");
    let end = Instant::now() + Duration::from_secs(l.minutes * 60);
    fs::create_dir_all(work).map_err(|e| e.to_string())?;
    let all = parts(repo, base, head, c, &mut r)?;
    if all.is_empty() {
        r.note(Status::Pass, "no part of a fix to break");
        return Ok(r);
    }
    let w = Worktree::new(repo, head, work.join("broken"))?;
    let b = Bench {
        dir: &w.dir,
        work,
        end,
    };
    let cmd: Vec<String> = c
        .test
        .iter()
        .filter(|a| *a != "--no-fail-fast")
        .cloned()
        .collect();

    // The small changes are listed first, because the shards are balanced by them.
    let every: Vec<&Part> = all.iter().collect();
    let listed = match mutants_command(&c.test, &b.diff(&every, "all.diff")?) {
        Some(m) => list_mutants(&w.dir, &m, work, b.left()),
        None => Err("the test command is not `cargo test`".to_string()),
    };
    let listed = listed.unwrap_or_else(|e| {
        r.note(
            Status::NotChecked,
            format!("no small changes were made, because cargo-mutants gave no list: {e}"),
        );
        Vec::new()
    });
    let weights: Vec<usize> = all
        .iter()
        .map(|p| 1 + listed.iter().filter(|m| p.holds(m)).count())
        .collect();
    let mine: Vec<&Part> = shard(&weights, l.shard.0 - 1, l.shard.1)
        .iter()
        .map(|i| &all[*i])
        .collect();
    if mine.is_empty() {
        r.note(Status::Pass, "no part falls to this shard");
        return Ok(r);
    }

    // Broken code is judged by tests that pass without the breakage.
    let from = Instant::now();
    match run_tests(&w.dir, &cmd, &work.join("unbroken.log"), Some(b.left())) {
        Ok(x) if x.success => {}
        Ok(x) if x.timed_out => {
            r.note(
                Status::NotChecked,
                "the tests of the new code did not end in time, so nothing was broken",
            );
            return Ok(r);
        }
        Ok(_) => {
            r.note(
                Status::NotChecked,
                "the tests do not pass on the new code itself, so a breakage would show nothing",
            );
            return Ok(r);
        }
        Err(e) => {
            r.note(Status::NotChecked, format!("the new code: {e}"));
            return Ok(r);
        }
    }
    let limit = (from.elapsed() * 5).max(Duration::from_secs(60));

    let mut undone = Vec::new();
    // Per function: what happened when all its changed parts were undone together.
    let mut whole: BTreeMap<(&str, usize), Broken> = BTreeMap::new();
    for (n, p) in mine.iter().enumerate() {
        let new =
            fs::read_to_string(w.dir.join(&p.path)).map_err(|e| format!("{}: {e}", p.path))?;
        let mut name = p.name(&new);
        let mut did = b.try_undone(&[p], &n.to_string(), &cmd, limit)?;
        // A variable set in one part and used in another cannot be undone alone.
        if did == Broken::Unbuilt {
            if let Some((from, group)) = same_function(p, &all, &new) {
                did = match whole.get(&(p.path.as_str(), from)) {
                    Some(d) => *d,
                    None => b.try_undone(&group, &format!("{n}.function"), &cmd, limit)?,
                };
                whole.insert((p.path.as_str(), from), did);
                name = format!(
                    "{name}, undone with the {} changed parts of its function",
                    group.len()
                );
            }
        }
        undone.push((name, did));
    }
    let expected: Vec<Mutant> = listed
        .into_iter()
        .filter(|m| mine.iter().any(|p| p.holds(m)))
        .collect();
    let mut got = Vec::new();
    if !expected.is_empty() {
        if let Some(m) = mutants_command(&c.test, &b.diff(&mine, "mine.diff")?) {
            got = b.small(m, limit)?;
        }
    }
    let small: Vec<Vec<(String, Broken)>> = mine
        .iter()
        .map(|p| {
            expected
                .iter()
                .filter(|m| p.holds(m))
                .map(|m| {
                    let b = got
                        .iter()
                        .find(|g| g.0 == *m)
                        .map_or(Broken::NotRun, |g| g.1);
                    (m.name.clone(), b)
                })
                .collect()
        })
        .collect();
    judge(&mut r, &undone, &small);
    Ok(r)
}

#[cfg(test)]
mod tests {
    use super::*;
    use Broken::{NotRun, Noticed, Survived, Unbuilt};

    fn status(undo: Broken, inside: &[Broken]) -> Status {
        let mut r = Report::new("t");
        let small = inside
            .iter()
            .enumerate()
            .map(|(n, b)| (n.to_string(), *b))
            .collect();
        judge(&mut r, &[("p".to_string(), undo)], &[small]);
        r.status
    }

    #[test]
    fn a_breakage_that_no_test_notices_is_never_a_pass() {
        assert_eq!(status(Noticed, &[]), Status::Pass);
        assert_eq!(status(Survived, &[Noticed]), Status::Fail);
        assert_eq!(status(Noticed, &[Noticed, Survived]), Status::SignOff);
    }

    #[test]
    fn the_words_for_the_test_programs_stay_apart() {
        let test = "cargo test --locked --workspace -- --include-ignored --workspace";
        let test: Vec<String> = test.split(' ').map(String::from).collect();
        let cmd = mutants_command(&test, Path::new("d")).unwrap();
        let at = cmd.iter().position(|x| x == "d").unwrap();
        assert_eq!(
            cmd[at + 1..],
            [
                "--cargo-arg=--locked",
                "--cargo-test-arg=--",
                "--cargo-test-arg=--include-ignored",
                "--cargo-test-arg=--workspace",
            ]
        );
    }

    #[test]
    fn a_list_that_does_not_come_ends_with_the_time() {
        let work = std::env::temp_dir().join(format!("ic-list-{}", std::process::id()));
        fs::create_dir_all(&work).unwrap();
        let ask = |script: &str, limit: u64| {
            let cmd = ["sh", "-c", script].map(String::from);
            list_mutants(Path::new("."), &cmd, &work, Duration::from_millis(limit))
        };
        let from = Instant::now();
        assert_eq!(ask("sleep 60", 300).unwrap_err(), "it did not end in time");
        assert!(from.elapsed() < Duration::from_secs(30));
        assert!(ask("echo '[]'", 0).unwrap_err().contains("no time left"));
        assert_eq!(ask("echo words >&2; exit 1", 9000).unwrap_err(), "words");
        assert!(ask("echo '[]'; echo words >&2", 9000).unwrap().is_empty());
        let _ = fs::remove_dir_all(&work);
    }

    #[test]
    fn a_build_that_hangs_is_not_noticed_by_a_test() {
        let run = |script: &str, n: u8| {
            let log = std::env::temp_dir().join(format!("ic-slow-{n}-{}", std::process::id()));
            let cmd = ["sh", "-c", script].map(String::from);
            let r = run_tests(Path::new("."), &cmd, &log, Some(Duration::from_millis(300)));
            let _ = fs::remove_file(&log);
            r
        };
        let hangs = "echo '     Running tests/a.rs (target/debug/deps/a-01)'; sleep 60";
        assert_eq!(shown(run("sleep 60", 1), false), NotRun);
        assert_eq!(shown(run(hangs, 2), false), Noticed);
        assert_eq!(shown(run(hangs, 3), true), NotRun);
    }

    #[test]
    fn a_breakage_that_did_not_run_or_build_is_not_evidence() {
        assert_eq!(status(Unbuilt, &[Unbuilt]), Status::NotChecked);
        assert_eq!(status(Unbuilt, &[Noticed]), Status::Pass);
        assert_eq!(status(Noticed, &[NotRun]), Status::NotChecked);
        assert_eq!(status(NotRun, &[Noticed]), Status::NotChecked);
    }

    #[test]
    fn hunk_headers_are_read_as_places() {
        assert_eq!(hunk("@@ -3 +3,2 @@ fn x"), Some([(2, 1), (2, 2)]));
        assert_eq!(hunk("@@ -4,0 +6,2 @@"), Some([(4, 0), (5, 2)]));
        assert_eq!(hunk("@@ -4,2 +3,0 @@"), Some([(3, 2), (3, 0)]));
        assert_eq!(hunk("+@@ no"), None);
    }

    #[test]
    fn undoing_a_part_gives_back_the_old_lines() {
        let (old, new) = ("a\nb\nc\nd\ne\nf\ng\n", "a\nB\nB2\nc\nd\ne\nf\nx\ng\n");
        let p = parts_of("f.txt", old, new, "@@ -2 +2,2 @@\n@@ -6,0 +8 @@\n");
        assert_eq!(p.len(), 2);
        assert_eq!(p[0].undo(new), "a\nb\nc\nd\ne\nf\nx\ng\n");
        assert_eq!(p[1].undo(new), "a\nB\nB2\nc\nd\ne\nf\ng\n");
    }

    #[test]
    fn tests_comments_and_layout_are_not_parts() {
        let old = "fn f() {}\nfn a() {}\nfn b() {}\nfn c() {}\n";
        let new =
            "// why\nfn f() {}\nfn a() {}\nfn b() {}\nfn c() {}\nfn g() {}\n#[cfg(test)]\nmod t {\n    fn h() {}\n}\nfn k() {}\n";
        let p = parts_of("f.rs", old, new, "@@ -0,0 +1 @@\n@@ -4,0 +6,6 @@\n");
        assert_eq!(
            p.iter().map(|p| (p.at, p.len)).collect::<Vec<_>>(),
            [(5, 1), (10, 1)]
        );
    }

    #[test]
    fn the_parts_of_one_function_belong_together() {
        let new = "fn f() {\n    let k = 1;\n    a();\n    b(k);\n}\nfn g() {\n    c();\n}\n";
        let part = |at| Part {
            path: "f.rs".into(),
            at,
            len: 1,
            old: String::new(),
            added: false,
        };
        let all = [part(1), part(3), part(6)];
        let (_, group) = same_function(&all[0], &all, new).unwrap();
        assert_eq!(group, [&all[0], &all[1]]);
        assert!(same_function(&all[2], &all, new).is_none());
    }

    #[test]
    fn every_part_goes_to_exactly_one_shard() {
        let w = [5, 1, 1, 9, 2, 2];
        let mut got: Vec<usize> = (0..4).flat_map(|k| shard(&w, k, 4)).collect();
        got.sort_unstable();
        assert_eq!(got, [0, 1, 2, 3, 4, 5]);
    }

    #[test]
    fn a_stopped_run_keeps_what_it_recorded() {
        let o = r#"{"outcomes":[{"scenario":"Baseline","summary":"Success"},{"scenario":{"Mutant":{"file":"a.rs","name":"n","span":{"start":{"line":2},"end":{"line":3}}}},"summary":"MissedMutant"}]}"#;
        assert_eq!(outcomes(o).len(), 1);
        assert_eq!(outcomes(o)[0].1, Survived);
        for (phase, wanted) in [("Build", NotRun), ("Test", Noticed)] {
            let slow = o.replace(
                r#""summary":"MissedMutant""#,
                &format!(r#""summary":"Timeout","phase_results":[{{"phase":"{phase}"}}]"#),
            );
            assert_eq!(outcomes(&slow)[0].1, wanted, "{phase}");
        }
        assert!(outcomes("").is_empty());
    }
}
