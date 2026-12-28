// SPDX-License-Identifier: MPL-2.0
//! Looks for a program that breaks the claim. The programs come from this repository, not from the
//! change, so a change cannot choose the cases it is judged on.
//!
//! Every program that must be refused has a twin that differs only in the word that makes the
//! claim apply. The twin must be accepted. Without it, a syntax error would count as a success.

use crate::common::{any_glob, changes, Config, Report, Status};
use serde_json::Value;
use std::fs;
use std::path::Path;
use std::process::{Command, Stdio};

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Case {
    pub text: String,
    pub twin: String,
    pub accept: bool,
}

/// Every way to put the value at one place in nested tuples up to `depth` and read one plain part
/// back. The program is right exactly when the part that is read is the value.
fn projections(depth: usize) -> Vec<(String, String, bool)> {
    // (expression, [(path, is the value)])
    type Shape = (String, Vec<(String, bool)>);
    let mut level: Vec<Shape> = vec![("{v}".into(), vec![(String::new(), true)])];
    let mut out = Vec::new();
    for d in 0..depth {
        let filler = 7 + d;
        let mut next = Vec::new();
        for (e, leaves) in &level {
            for arity in 2..=3 {
                for at in 0..arity {
                    let parts: Vec<String> = (0..arity)
                        .map(|i| {
                            if i == at {
                                e.clone()
                            } else {
                                filler.to_string()
                            }
                        })
                        .collect();
                    let mut l: Vec<(String, bool)> = leaves
                        .iter()
                        .map(|(p, v)| (format!(".{at}{p}"), *v))
                        .collect();
                    l.extend(
                        (0..arity)
                            .filter(|i| *i != at)
                            .map(|i| (format!(".{i}"), false)),
                    );
                    next.push((format!("({})", parts.join(", ")), l));
                }
            }
        }
        for (e, l) in &next {
            out.extend(l.iter().map(|(p, v)| (e.clone(), p.clone(), *v)));
        }
        level = next;
    }
    out
}

pub fn cases(h: &Value) -> Result<Vec<Case>, String> {
    let program = h["program"].as_str().ok_or("hunt: `program` is missing")?;
    let value = h["value"].as_str().ok_or("hunt: `value` is missing")?;
    let (claim, twin) = match (h["twin"][0].as_str(), h["twin"][1].as_str()) {
        (Some(a), Some(b)) if program.contains(a) && a != b => (a, b),
        _ => {
            return Err(
                "hunt: `twin` must be two different words, the first of them in `program`".into(),
            )
        }
    };
    let mut out = Vec::new();
    let mut add = |body: String, accept: bool| {
        let text = program.replace("{body}", &body.replace("{v}", value));
        out.push(Case {
            twin: text.replacen(claim, twin, 1),
            text,
            accept,
        });
    };
    for (key, accept) in [("must_refuse", false), ("must_accept", true)] {
        for b in h[key]
            .as_array()
            .ok_or_else(|| format!("hunt: `{key}` must be a list"))?
        {
            add(
                b.as_str().ok_or("hunt: a body must be text")?.to_string(),
                accept,
            );
        }
    }
    if let Some(d) = h["projection_depth"].as_u64() {
        let forms = h["projection_forms"]
            .as_array()
            .ok_or("hunt: `projection_forms` is missing")?;
        for (e, p, is_value) in projections(d.min(4) as usize) {
            for f in forms {
                let f = f.as_str().ok_or("hunt: a form must be text")?;
                add(f.replace("{tuple}", &e).replace("{path}", &p), is_value);
            }
        }
    }
    if !out.iter().any(|c| c.accept) || !out.iter().any(|c| !c.accept) {
        return Err("hunt: needs programs to refuse and programs to accept".into());
    }
    Ok(out)
}

#[derive(Debug, PartialEq, Eq, Clone, Copy)]
enum Answer {
    Accepted,
    Refused,
    Crashed,
}

fn ask(dir: &Path, cmd: &[String], file: &Path, text: &str) -> Result<Answer, String> {
    fs::write(file, text).map_err(|e| e.to_string())?;
    let f = file.to_string_lossy();
    let args: Vec<String> = cmd.iter().map(|a| a.replace("{file}", &f)).collect();
    let st = Command::new(dir.join(&args[0]))
        .args(&args[1..])
        .current_dir(dir)
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .map_err(|e| format!("{} did not start: {e}", args[0]))?;
    Ok(match st.code() {
        Some(0) => Answer::Accepted,
        // 101 is a Rust panic; no code is a signal.
        Some(101) | None => Answer::Crashed,
        Some(_) => Answer::Refused,
    })
}

/// `dir` holds the built project.
pub fn run_one(r: &mut Report, dir: &Path, h: &Value, work: &Path) -> Result<(), String> {
    let name = h["name"].as_str().ok_or("hunt: `name` is missing")?;
    let cmd: Vec<String> = h["command"]
        .as_array()
        .and_then(|a| a.iter().map(|x| x.as_str().map(str::to_string)).collect())
        .ok_or("hunt: `command` is missing")?;
    if cmd.is_empty() || !cmd.iter().any(|a| a.contains("{file}")) {
        return Err("hunt: `command` must use {file}".into());
    }
    let all = cases(h)?;
    fs::create_dir_all(work).map_err(|e| e.to_string())?;
    let file = work.join(format!("case.{}", h["extension"].as_str().unwrap_or("txt")));
    let (mut found, mut strict, mut crashed, mut void, mut refused, mut accepted) =
        (vec![], vec![], vec![], vec![], 0, 0);
    for c in &all {
        let line = c.text.split_whitespace().collect::<Vec<_>>().join(" ");
        if ask(dir, &cmd, &file, &c.twin)? != Answer::Accepted {
            void.push(line);
            continue;
        }
        match (ask(dir, &cmd, &file, &c.text)?, c.accept) {
            (Answer::Crashed, _) => crashed.push(line),
            (Answer::Accepted, false) => found.push(line),
            (Answer::Refused, true) => strict.push(line),
            (Answer::Accepted, true) => accepted += 1,
            (Answer::Refused, false) => refused += 1,
        }
    }
    let mut say = |status, what: &str, v: &[String]| {
        if !v.is_empty() {
            let shown: Vec<String> = v.iter().take(3).map(|s| format!("`{s}`")).collect();
            r.note(
                status,
                format!(
                    "hunt `{name}`: {} {what}, such as {}",
                    v.len(),
                    shown.join("; ")
                ),
            );
        }
    };
    say(
        Status::Fail,
        "program(s) that break the claim are ACCEPTED",
        &found,
    );
    say(Status::Fail, "valid program(s) are refused", &strict);
    say(Status::Fail, "program(s) crash the tool", &crashed);
    say(
        Status::NotChecked,
        "program(s) do not count, because their twin is refused too",
        &void,
    );
    r.note(
        Status::Pass,
        format!(
            "hunt `{name}`: {} programs, {refused} rightly refused, {accepted} rightly accepted",
            all.len()
        ),
    );
    Ok(())
}

pub fn run(
    repo: &Path,
    base: &str,
    head: &str,
    c: &Config,
    hunts: &Path,
    dir: &Path,
    work: &Path,
) -> Result<Report, String> {
    let mut r = Report::new("counterexamples");
    let changed = changes(repo, base, head)?;
    for (file, covers) in &c.hunts {
        if !changed.iter().any(|ch| any_glob(covers, &ch.path)) {
            continue;
        }
        let text = fs::read_to_string(hunts.join(file)).map_err(|e| format!("{file}: {e}"))?;
        let h: Value = serde_json::from_str(&text).map_err(|e| format!("{file}: {e}"))?;
        run_one(&mut r, dir, &h, work)?;
    }
    // One covered file must not hide another that no hunt looks at.
    let bare: Vec<&str> = changed
        .iter()
        .map(|ch| ch.path.as_str())
        .filter(|p| c.is_code(p) && !c.hunts.iter().any(|(_, covers)| any_glob(covers, p)))
        .collect();
    if !bare.is_empty() {
        r.note(
            Status::NotChecked,
            format!("no hunt covers {}", bare.join(", ")),
        );
    }
    if r.notes.is_empty() {
        r.note(
            Status::Pass,
            "no code changed, so there is nothing to hunt in",
        );
    }
    Ok(r)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn the_grid_knows_which_part_is_the_value() {
        let one = projections(1);
        assert_eq!(one.len(), 13);
        assert!(one.contains(&("({v}, 7)".into(), ".1".into(), false)));
        assert!(one.contains(&("({v}, 7)".into(), ".0".into(), true)));
        let two = projections(2);
        assert!(two.contains(&("(({v}, 7), 8)".into(), ".0.1".into(), false)));
        assert!(two.contains(&("(8, ({v}, 7))".into(), ".1.0".into(), true)));
    }

    #[test]
    fn a_twin_differs_only_in_the_claim() {
        let h = json!({"program": "let! n = 5 in {body}", "value": "n", "twin": ["let!", "let"], "must_refuse": ["0"], "must_accept": ["{v}"]});
        let c = cases(&h).unwrap();
        assert_eq!(
            c[0],
            Case {
                text: "let! n = 5 in 0".into(),
                twin: "let n = 5 in 0".into(),
                accept: false
            }
        );
        assert_eq!(c[1].text, "let! n = 5 in n");
        assert!(cases(&json!({"program": "x {body}", "value": "n", "twin": ["let!", "let"], "must_refuse": [], "must_accept": []})).is_err());
    }
}
