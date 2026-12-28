// SPDX-License-Identifier: MPL-2.0
//! Runs a project's test command in a checkout and reads what each test did.
//! This RUNS the code of the change: use it only where there is no secret.

use crate::common::git;
use std::collections::BTreeMap;
use std::fs::{self, File};
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, ExitStatus};
use std::time::{Duration, Instant};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Outcome {
    Ok,
    Failed,
    Ignored,
}

/// (test binary, test path).
pub type Key = (String, String);
pub type Results = BTreeMap<Key, Outcome>;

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

/// What one run of the test command did.
pub struct Run {
    pub results: Results,
    pub success: bool,
    pub timed_out: bool,
    /// A test program ran, so the build was over.
    pub started: bool,
}

impl Run {
    /// The command failed and no test says why: a test program stopped before it could report.
    pub fn stopped_early(&self) -> bool {
        !self.success && !self.results.values().any(|o| *o == Outcome::Failed)
    }
}

/// Kills the whole process group at the limit, because a test program is a child of `cargo`.
fn wait(mut child: Child, limit: Option<Duration>) -> Result<Option<ExitStatus>, String> {
    let Some(limit) = limit else {
        return child.wait().map(Some).map_err(|e| e.to_string());
    };
    let end = Instant::now() + limit;
    loop {
        if let Some(s) = child.try_wait().map_err(|e| e.to_string())? {
            return Ok(Some(s));
        }
        if Instant::now() >= end {
            let group = format!("-{}", child.id());
            let _ = Command::new("kill").args(["-KILL", "--", &group]).status();
            let _ = child.wait();
            return Ok(None);
        }
        std::thread::sleep(Duration::from_millis(50));
    }
}

/// Runs `cmd` in `dir` with its output in `log`. `None`: it was stopped at `limit`.
pub fn run_logged(
    dir: &Path,
    cmd: &[String],
    log: &Path,
    limit: Option<Duration>,
) -> Result<Option<ExitStatus>, String> {
    let f = File::create(log).map_err(|e| e.to_string())?;
    let g = f.try_clone().map_err(|e| e.to_string())?;
    run_into(dir, cmd, f, g, limit)
}

/// The same, with the output in `out` and the messages in `err`.
pub fn run_into(
    dir: &Path,
    cmd: &[String],
    out: File,
    err: File,
    limit: Option<Duration>,
) -> Result<Option<ExitStatus>, String> {
    let child = Command::new(&cmd[0])
        .args(&cmd[1..])
        .current_dir(dir)
        .env("CARGO_TERM_COLOR", "never")
        .stdout(out)
        .stderr(err)
        .process_group(0)
        .spawn()
        .map_err(|e| format!("{} did not start: {e}", cmd[0]))?;
    wait(child, limit)
}

/// Did `cargo` start a test program? It does so only when every one of them is built. The tests in
/// doc comments have no program of their own: they started when `rustdoc` says how many it runs.
fn started(log: &str) -> bool {
    let program = |l: &str| {
        l.strip_prefix("Running ")
            .is_some_and(|l| l.contains(" (") && !l.starts_with('`'))
    };
    let mut lines = log.lines().map(str::trim);
    let docs = lines
        .clone()
        .skip_while(|l| !l.starts_with("Doc-tests "))
        .any(|l| l.starts_with("running ") && l.contains(" test") && l != "running 0 tests");
    docs || lines.any(program)
}

/// `Err` when no test program was built or none has a test: that says nothing about the code. A
/// program that quits before its first result is a run without results that failed.
pub fn run_tests(
    dir: &Path,
    cmd: &[String],
    log: &Path,
    limit: Option<Duration>,
) -> Result<Run, String> {
    let status = run_logged(dir, cmd, log, limit)?;
    let text = String::from_utf8_lossy(&fs::read(log).map_err(|e| e.to_string())?).into_owned();
    if text.contains("error: could not compile") {
        let why = text.lines().find(|l| l.starts_with("error"));
        return Err(format!("does not compile ({})", why.unwrap_or("")));
    }
    let run = Run {
        results: parse(&text),
        success: status.is_some_and(|s| s.success()),
        timed_out: status.is_none(),
        started: started(&text),
    };
    let quit = !run.success && run.started;
    if run.results.is_empty() && !run.timed_out && !quit {
        return Err(format!(
            "no test ran: {}",
            text.lines().last().unwrap_or("no output")
        ));
    }
    Ok(run)
}

/// A checkout of one commit that is removed again at the end.
pub struct Worktree<'a> {
    repo: &'a Path,
    pub dir: PathBuf,
}

impl<'a> Worktree<'a> {
    pub fn new(repo: &'a Path, rev: &str, dir: PathBuf) -> Result<Self, String> {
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tests_in_doc_comments_start_too() {
        let building = "   Compiling demo v0.1.0\n   Doc-tests demo\n";
        assert!(!started(building));
        assert!(!started(&format!("{building}\nrunning 0 tests\n")));
        assert!(started(&format!("{building}\nrunning 1 test\n")));
        assert!(started(
            "     Running tests/a.rs (target/debug/deps/a-01)\n"
        ));
        assert!(!started("     Running `rustc a.rs (x)`\n"));
    }
    use Outcome::{Failed, Ignored, Ok as Passed};

    #[test]
    fn reads_cargo_output() {
        let log = "     Running unittests src/lib.rs (target/debug/deps/a_b-0123)\ntest t::x ... ok\ntest y ... FAILED\ntest z ... ignored, slow\n   Doc-tests a\ntest src/lib.rs - f (line 3) ... ok\n";
        let r = parse(log);
        assert_eq!(r[&("a_b src/lib.rs".into(), "t::x".into())], Passed);
        assert_eq!(r[&("a_b src/lib.rs".into(), "y".into())], Failed);
        assert_eq!(r[&("a_b src/lib.rs".into(), "z".into())], Ignored);
        assert!(r.keys().any(|k| k.0 == "doc:a"));
    }

    #[test]
    fn a_program_that_quits_is_not_one_that_was_not_built() {
        let run = |script: &str, n: u8| {
            let log = std::env::temp_dir().join(format!("ic-quit-{n}-{}", std::process::id()));
            let cmd = ["sh", "-c", script].map(String::from);
            let r = run_tests(Path::new("."), &cmd, &log, None);
            let _ = fs::remove_file(&log);
            r
        };
        let quits = "echo '     Running tests/a.rs (target/debug/deps/a-01)'; exit 1";
        assert!(run(quits, 1).unwrap().stopped_early());
        assert!(run("echo 'error: no such command'; exit 1", 2).is_err());
        assert!(run("echo '     Running tests/a.rs (target/debug/deps/a-01)'", 3).is_err());
    }

    #[test]
    fn a_run_that_hangs_is_stopped() {
        let log = std::env::temp_dir().join(format!("ic-hang-{}", std::process::id()));
        let cmd = ["sh", "-c", "sleep 60 & wait"].map(String::from);
        let from = Instant::now();
        let r = run_logged(Path::new("."), &cmd, &log, Some(Duration::from_millis(200)));
        let _ = fs::remove_file(&log);
        assert!(r.unwrap().is_none() && from.elapsed() < Duration::from_secs(10));
    }
}
