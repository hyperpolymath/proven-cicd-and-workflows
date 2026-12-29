// SPDX-License-Identifier: MPL-2.0
//! Shared parts: the verdict states, the report of one check, path patterns, git reads and the
//! per-project config.

use serde_json::{json, Value};
use std::path::Path;
use std::process::Command;

/// The order is the order of precedence when checks are combined.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum Status {
    Pass,
    SignOff,
    NotChecked,
    Fail,
}

impl Status {
    pub fn key(self) -> &'static str {
        match self {
            Status::Pass => "pass",
            Status::SignOff => "needs_sign_off",
            Status::NotChecked => "not_checked",
            Status::Fail => "fail",
        }
    }
    pub fn words(self) -> &'static str {
        match self {
            Status::Pass => "PASS",
            Status::SignOff => "NEEDS YOUR SIGN-OFF",
            Status::NotChecked => "NOT CHECKED",
            Status::Fail => "FAIL",
        }
    }
    pub fn parse(s: &str) -> Option<Status> {
        [
            Status::Pass,
            Status::SignOff,
            Status::NotChecked,
            Status::Fail,
        ]
        .into_iter()
        .find(|x| x.key() == s)
    }
}

/// The result of one check. Notes only ever raise the status.
#[derive(Debug, Clone)]
pub struct Report {
    pub check: &'static str,
    pub status: Status,
    pub notes: Vec<(Status, String)>,
    /// Which share of the check this is, when it is shared out: `k` of `n`.
    pub shard: Option<(usize, usize)>,
}

impl Report {
    pub fn new(check: &'static str) -> Self {
        Report {
            check,
            status: Status::Pass,
            notes: Vec::new(),
            shard: None,
        }
    }
    pub fn note(&mut self, status: Status, text: impl Into<String>) {
        self.status = self.status.max(status);
        self.notes.push((status, text.into()));
    }
    pub fn json(&self) -> Value {
        json!({"check": self.check, "status": self.status.key(), "shard": self.shard.map(|(k, n)| [k, n]),
               "notes": self.notes.iter().map(|(s, t)| json!({"status": s.key(), "text": t})).collect::<Vec<_>>()})
    }
}

/// `*` and `?` stay inside a path segment, `**` crosses segments; `**/x` also matches `x`.
pub fn glob(pattern: &str, path: &str) -> bool {
    fn go(p: &[u8], s: &[u8]) -> bool {
        if p.starts_with(b"**/") {
            return go(&p[3..], s)
                || (0..s.len()).any(|i| s[i] == b'/' && go(&p[3..], &s[i + 1..]));
        }
        if p.starts_with(b"**") {
            return (0..=s.len()).any(|i| go(&p[2..], &s[i..]));
        }
        match (p.first(), s.first()) {
            (None, None) => true,
            (Some(b'*'), _) => {
                go(&p[1..], s) || s.first().is_some_and(|c| *c != b'/') && go(p, &s[1..])
            }
            (Some(b'?'), Some(c)) if *c != b'/' => go(&p[1..], &s[1..]),
            (Some(a), Some(b)) if a == b => go(&p[1..], &s[1..]),
            _ => false,
        }
    }
    go(pattern.as_bytes(), path.as_bytes())
}

pub fn any_glob(patterns: &[String], path: &str) -> bool {
    patterns.iter().any(|p| glob(p, path))
}

pub fn git(repo: &Path, args: &[&str]) -> Result<Vec<u8>, String> {
    let out = Command::new("git")
        .arg("-C")
        .arg(repo)
        .args(args)
        .output()
        .map_err(|e| format!("git did not start: {e}"))?;
    if !out.status.success() {
        return Err(format!(
            "git {}: {}",
            args.join(" "),
            String::from_utf8_lossy(&out.stderr).trim()
        ));
    }
    Ok(out.stdout)
}

/// The text of `path` at `rev`, or `None` when it is not UTF-8.
pub fn text(repo: &Path, rev: &str, path: &str) -> Result<Option<String>, String> {
    let raw = git(repo, &["show", "--no-textconv", &format!("{rev}:{path}")])?;
    Ok(String::from_utf8(raw).ok())
}

/// The text of `path` at `rev`; empty when it is not UTF-8.
pub fn show(repo: &Path, rev: &str, path: &str) -> Result<String, String> {
    Ok(text(repo, rev, path)?.unwrap_or_default())
}

/// One changed file: `A`dded, `M`odified, `D`eleted or `T`ype-changed. Renames are read as a
/// deletion and an addition, so that moving a test cannot hide a change to it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Change {
    pub kind: char,
    pub path: String,
    /// A file with content of its own on each side where it exists: not a link or a submodule.
    /// Reading or writing a link in a checkout would reach the file that it names.
    pub plain: bool,
}

impl Change {
    /// The text before the change; empty when there was no such file.
    pub fn old_text(&self, repo: &Path, base: &str) -> Result<String, String> {
        if self.kind == 'A' {
            return Ok(String::new());
        }
        show(repo, base, &self.path)
    }

    /// The text after the change; empty when the file is gone.
    pub fn new_text(&self, repo: &Path, head: &str) -> Result<String, String> {
        if self.kind == 'D' {
            return Ok(String::new());
        }
        show(repo, head, &self.path)
    }
}

pub fn changes(repo: &Path, base: &str, head: &str) -> Result<Vec<Change>, String> {
    let raw = git(repo, &["diff", "--no-renames", "--raw", "-z", base, head])?;
    let text = String::from_utf8(raw).map_err(|_| "a changed path is not UTF-8".to_string())?;
    let mut parts = text.split('\0').filter(|s| !s.is_empty());
    let mut out = Vec::new();
    // `:OLD-MODE NEW-MODE OLD-ID NEW-ID KIND`, then the path. A mode of zeros: no such file.
    while let (Some(about), Some(p)) = (parts.next(), parts.next()) {
        let about: Vec<&str> = about.trim_start_matches(':').split(' ').collect();
        let [old, new, _, _, kind] = about[..] else {
            return Err(format!("git describes {p} in an unknown form"));
        };
        let plain = |mode: &str| mode.starts_with("100") || mode == "000000";
        out.push(Change {
            kind: kind.chars().next().unwrap_or('?'),
            path: p.to_string(),
            plain: plain(old) && plain(new),
        });
    }
    Ok(out)
}

#[derive(Debug, Clone)]
pub struct Config {
    pub repository: String,
    pub test: Vec<String>,
    pub build: Vec<String>,
    pub tests: Vec<String>,
    pub harness: Vec<String>,
    pub proofs: Vec<String>,
    pub expected_workflows: Vec<String>,
    pub max_days_since_success: i64,
    pub hunts: Vec<(String, Vec<String>)>,
}

impl Config {
    /// Code that a claim can be about: not a test, not harness, not prose.
    pub fn is_code(&self, path: &str) -> bool {
        !any_glob(&self.tests, path)
            && !any_glob(&self.harness, path)
            && !path.ends_with(".adoc")
            && !path.ends_with(".md")
    }
}

fn strings(v: &Value, key: &str) -> Result<Vec<String>, String> {
    v[key]
        .as_array()
        .and_then(|a| a.iter().map(|x| x.as_str().map(str::to_string)).collect())
        .ok_or_else(|| format!("config: `{key}` must be a list of strings"))
}

impl Config {
    pub fn read(path: &Path) -> Result<Config, String> {
        let text = std::fs::read_to_string(path).map_err(|e| format!("{}: {e}", path.display()))?;
        Config::parse(&text)
    }
    pub fn parse(text: &str) -> Result<Config, String> {
        const KEYS: [&str; 11] = [
            "schema_version",
            "repository",
            "build",
            "rust_targets",
            "test",
            "tests",
            "harness",
            "proofs",
            "expected_workflows",
            "max_days_since_success",
            "hunts",
        ];
        let v: Value = serde_json::from_str(text).map_err(|e| format!("config: {e}"))?;
        let o = v.as_object().ok_or("config: not an object")?;
        if let Some(k) = o.keys().find(|k| !KEYS.contains(&k.as_str())) {
            return Err(format!("config: unknown key `{k}`"));
        }
        if v["schema_version"] != 1 {
            return Err("config: schema_version must be 1".into());
        }
        // `scripts/independent-check.sh` installs them. It is optional, but not empty.
        if o.contains_key("rust_targets") {
            let named = |t: &String| {
                t.starts_with(|c: char| c.is_ascii_alphanumeric())
                    && t.chars()
                        .all(|c| c.is_ascii_alphanumeric() || "-_.".contains(c))
            };
            let targets = strings(&v, "rust_targets")?;
            if targets.is_empty() || !targets.iter().all(named) {
                return Err("config: `rust_targets` must be a list of target names".into());
            }
        }
        let mut hunts = Vec::new();
        for h in v["hunts"]
            .as_array()
            .ok_or("config: `hunts` must be a list")?
        {
            let file = h["file"].as_str().ok_or("config: a hunt needs `file`")?;
            hunts.push((file.to_string(), strings(h, "covers")?));
        }
        let c = Config {
            repository: v["repository"]
                .as_str()
                .ok_or("config: `repository` is missing")?
                .to_string(),
            build: strings(&v, "build")?,
            test: strings(&v, "test")?,
            tests: strings(&v, "tests")?,
            harness: strings(&v, "harness")?,
            proofs: strings(&v, "proofs")?,
            expected_workflows: strings(&v, "expected_workflows")?,
            max_days_since_success: v["max_days_since_success"]
                .as_i64()
                .filter(|d| *d > 0)
                .ok_or("config: `max_days_since_success` must be a positive number")?,
            hunts,
        };
        // An empty list would switch a check off without saying so.
        for (name, list) in [
            ("tests", &c.tests),
            ("harness", &c.harness),
            ("test", &c.test),
            ("build", &c.build),
            ("expected_workflows", &c.expected_workflows),
        ] {
            if list.is_empty() {
                return Err(format!("config: `{name}` must not be empty"));
            }
        }
        Ok(c)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn globs() {
        assert!(glob("**/tests/**", "src/a/tests/b.rs") && glob("**/tests/**", "tests/b.rs"));
        assert!(!glob("**/tests/**", "src/mytests/b.rs"));
        assert!(glob(".github/**", ".github/workflows/x.yml") && !glob("*.rs", "a/b.rs"));
        assert!(glob("**/*.v", "formal/A.v") && glob("**/*.v", "A.v"));
    }

    #[test]
    fn a_failure_outranks_not_checked_and_neither_is_a_pass() {
        let mut r = Report::new("x");
        r.note(Status::Fail, "a");
        r.note(Status::NotChecked, "b");
        r.note(Status::Pass, "c");
        assert_eq!(r.status, Status::Fail);
        assert!(Status::NotChecked > Status::SignOff && Status::SignOff > Status::Pass);
    }

    #[test]
    fn a_config_cannot_switch_a_check_off_quietly() {
        let good = r#"{"schema_version":1,"repository":"a/b","build":["x"],"test":["x"],"tests":["t"],"harness":["h"],"proofs":[],"expected_workflows":["w.yml"],"max_days_since_success":7,"hunts":[]}"#;
        assert!(Config::parse(good).is_ok());
        assert!(Config::parse(&good.replace(r#""tests":["t"]"#, r#""tests":[]"#)).is_err());
        assert!(Config::parse(&good.replace(r#""proofs""#, r#""prooves""#)).is_err());
        let targets = |t: &str| {
            Config::parse(&good.replace(r#""tests""#, &format!(r#""rust_targets":{t},"tests""#)))
        };
        assert!(targets(r#"["wasm32-unknown-unknown"]"#).is_ok());
        for wrong in [
            "[]",
            r#""wasm32""#,
            r#"["--help"]"#,
            r#"["a b"]"#,
            r#"["a\nb"]"#,
            r#"[""]"#,
        ] {
            assert!(targets(wrong).is_err(), "{wrong}");
        }
    }
}
