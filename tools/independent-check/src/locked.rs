// SPDX-License-Identifier: MPL-2.0
//! Which existing tests, expectations, harness files and proofs does the change touch?
//! The base commit is the lock: git compares content hashes, so nothing in the change can
//! alter what it is compared with.

use crate::common::{any_glob, changes, git, show, Config, Report, Status};
use crate::rust_tests as rt;
use std::path::Path;

/// Texts that weaken a test or hide a failure. A hit is a pointer for the reader, not a proof.
const SMELLS: &[(&str, &str)] = &[
    ("|| true", "a failure is swallowed"),
    ("|| :", "a failure is swallowed"),
    ("||true", "a failure is swallowed"),
    ("set +e", "a failure is swallowed"),
    ("continue-on-error: true", "a failure is swallowed"),
    ("if: false", "a job or step never runs"),
    ("--skip", "a test is skipped"),
    ("#[ignore", "a test is skipped"),
    ("#[should_panic", "a panic now counts as success"),
    ("#[mutants::skip", "code is kept out of the breakages"),
    (
        "#[cfg_attr(test, mutants::skip",
        "code is kept out of the breakages",
    ),
];

/// Words that leave a proof open, by file extension.
fn open_proof_words(path: &str) -> &'static [&'static str] {
    match path.rsplit('.').next().unwrap_or("") {
        "v" => &[
            "Admitted",
            "admit",
            "Axiom",
            "Axioms",
            "Parameter",
            "Parameters",
            "Conjecture",
            "Hypothesis",
            "bypass_check",
        ],
        "idr" => &[
            "believe_me",
            "really_believe_me",
            "assert_total",
            "assert_smaller",
            "idris_crash",
            "postulate",
        ],
        "lean" => &["sorry", "axiom", "admit", "native_decide"],
        "agda" => &["postulate", "trustMe", "TERMINATING"],
        _ => &[],
    }
}

fn count_word(text: &str, word: &str) -> usize {
    text.split(|c: char| !(c.is_alphanumeric() || c == '_' || c == '\''))
        .filter(|w| *w == word)
        .count()
}

/// `text` without `(* *)`, `{- -}` and `--` comments, so that a word in a comment does not count.
fn proof_code(path: &str, text: &str) -> String {
    let (open, close, line) = match path.rsplit('.').next().unwrap_or("") {
        "v" => ("(*", "*)", ""),
        "lean" => ("/-", "-/", "--"),
        _ => ("{-", "-}", "--"),
    };
    let (mut out, mut depth, mut i) = (String::new(), 0usize, 0);
    while i < text.len() {
        let r = &text[i..];
        if r.starts_with(open) && !r.starts_with("{-#") {
            depth += 1;
            i += open.len();
        } else if depth > 0 && r.starts_with(close) {
            depth -= 1;
            i += close.len();
        } else if depth == 0 && !line.is_empty() && r.starts_with(line) {
            i += r.find('\n').unwrap_or(r.len());
        } else {
            let c = r.chars().next().unwrap_or(' ');
            if depth == 0 {
                out.push(c);
            }
            i += c.len_utf8();
        }
    }
    out
}

fn added_lines(repo: &Path, base: &str, head: &str, path: &str) -> Result<Vec<String>, String> {
    let d = git(
        repo,
        &[
            "diff",
            "--no-renames",
            "--no-ext-diff",
            "--text",
            "--no-textconv",
            "-U0",
            base,
            head,
            "--",
            path,
        ],
    )?;
    Ok(String::from_utf8_lossy(&d)
        .lines()
        .filter(|l| l.starts_with('+') && !l.starts_with("+++"))
        .map(|l| l[1..].trim().to_string())
        .collect())
}

fn compare_tests(r: &mut Report, path: &str, old: &str, new: &str, whole: bool) {
    let (o, n) = (rt::test_fns(old), rt::test_fns(new));
    for (name, was) in &o {
        match n.get(name) {
            None => r.note(
                Status::SignOff,
                format!("existing test REMOVED: `{name}` in {path}"),
            ),
            Some(now) if now.ignored && !was.ignored => r.note(
                Status::SignOff,
                format!("existing test now SKIPPED: `{name}` in {path}"),
            ),
            Some(now) if now.body != was.body => {
                let (a, b) = key_difference(&was.raw, &now.raw);
                r.note(
                    Status::SignOff,
                    format!("existing test CHANGED: `{name}` in {path}: `{a}` became `{b}`"),
                );
                let count = |s: &str| s.matches("assert").count();
                if count(&now.body) < count(&was.body) {
                    r.note(
                        Status::SignOff,
                        format!(
                            "LOOK HERE, fewer assertions: `{name}` in {path} went from {} to {}",
                            count(&was.body),
                            count(&now.body)
                        ),
                    );
                }
            }
            _ => {}
        }
    }
    let added = n.keys().filter(|k| !o.contains_key(*k)).count();
    if added > 0 {
        r.note(Status::SignOff, format!("{added} new test(s) in {path}"));
    }
    let (was, now) = (rt::doc_tests(old), rt::doc_tests(new));
    if was != now {
        let (a, b) = key_difference(&was, &now);
        r.note(
            Status::SignOff,
            format!("test in a doc comment changed in {path}: `{a}` became `{b}`"),
        );
    }
    let helpers = rt::support(new, whole);
    if old.is_empty() {
        if n.is_empty() && !helpers.is_empty() {
            r.note(
                Status::SignOff,
                format!("new test support file (helpers, constants, fixtures): {path}"),
            );
        }
    } else if rt::support(old, whole) != helpers {
        r.note(
            Status::SignOff,
            format!("test support code (helpers, constants, imports) changed in {path}"),
        );
    }
}

/// The changed assertion when there is one, else the first difference.
fn key_difference(a: &str, b: &str) -> (String, String) {
    let only = |x: &str, y: &str| -> Vec<String> {
        let have: Vec<&str> = y.lines().map(str::trim).collect();
        x.lines()
            .map(str::trim)
            .filter(|l| !l.starts_with("//") && !have.contains(l))
            .map(str::to_string)
            .collect()
    };
    let (gone, came) = (only(a, b), only(b, a));
    let pick = |v: &[String]| v.iter().find(|l| l.contains("assert")).cloned();
    match (pick(&gone), pick(&came)) {
        (Some(x), Some(y)) => first_difference(&x, &y),
        (Some(x), None) => first_difference(&x, "(nothing)"),
        _ => first_difference(a, b),
    }
}

/// A short window around the first place where two texts differ.
fn first_difference(a: &str, b: &str) -> (String, String) {
    let same = a.chars().zip(b.chars()).take_while(|(x, y)| x == y).count();
    let from = same.saturating_sub(30);
    let cut = |s: &str| {
        s.chars()
            .skip(from)
            .take(70)
            .collect::<String>()
            .replace('`', "'")
    };
    (cut(a), cut(b))
}

pub fn run(repo: &Path, base: &str, head: &str, c: &Config) -> Result<Report, String> {
    let mut r = Report::new("locked");
    for ch in changes(repo, base, head)? {
        let p = ch.path.as_str();
        let is_test = any_glob(&c.tests, p);
        let is_harness = any_glob(&c.harness, p);
        let is_proof = any_glob(&c.proofs, p);
        let old = if ch.kind == 'A' {
            String::new()
        } else {
            show(repo, base, p)?
        };
        let new = if ch.kind == 'D' {
            String::new()
        } else {
            show(repo, head, p)?
        };
        let what = match ch.kind {
            'A' => "added",
            'D' => "REMOVED",
            _ => "changed",
        };
        if p.ends_with(".rs") && !is_harness {
            compare_tests(&mut r, p, &old, &new, is_test);
        } else if is_test {
            r.note(
                Status::SignOff,
                format!("test or expectation file {what}: {p}"),
            );
        } else if is_harness {
            r.note(Status::SignOff, format!("harness or CI file {what}: {p}"));
        }
        if is_proof {
            r.note(Status::SignOff, format!("proof file {what}: {p}"));
            let (co, cn) = (proof_code(p, &old), proof_code(p, &new));
            for w in open_proof_words(p) {
                let (a, b) = (count_word(&co, w), count_word(&cn, w));
                if b > a {
                    r.note(
                        Status::Fail,
                        format!("proof left open: `{w}` went from {a} to {b} in {p}"),
                    );
                }
            }
        }
        if is_test || is_harness || p.ends_with(".rs") {
            for l in added_lines(repo, base, head, p)? {
                // In Rust only the attributes count: the shell words appear in ordinary code.
                let hit = SMELLS.iter().find(|(s, _)| {
                    l.contains(s)
                        && (!p.ends_with(".rs") || l.starts_with(s) && s.starts_with("#["))
                });
                if let Some((_, why)) = hit {
                    let short: String = l.chars().take(100).collect();
                    r.note(
                        Status::SignOff,
                        format!("LOOK HERE, {why}: `{}` in {p}", short.replace('`', "'")),
                    );
                }
            }
        }
    }
    if r.notes.is_empty() {
        r.note(
            Status::Pass,
            "no test, expectation, harness, CI or proof file changed",
        );
    }
    Ok(r)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn words_in_comments_do_not_open_a_proof() {
        let s = "(* Admitted (* nested *) Axiom *) Lemma a : True. Proof. exact I. Qed.";
        assert_eq!(count_word(&proof_code("A.v", s), "Admitted"), 0);
        assert_eq!(
            count_word(&proof_code("A.v", "Lemma a. Admitted."), "Admitted"),
            1
        );
        assert_eq!(
            count_word(
                &proof_code("A.idr", "-- believe_me\nx = believe_me y"),
                "believe_me"
            ),
            1
        );
    }

    #[test]
    fn the_first_difference_is_shown() {
        let (a, b) = first_difference(
            "assert_eq!(entries.len(), 13);",
            "assert_eq!(entries.len(), 17);",
        );
        assert!(a.contains("13") && b.contains("17"));
    }
}
