// SPDX-License-Identifier: MPL-2.0
//! independent-check: report-only checks of a proof or test change. See docs/INDEPENDENT-CHECK.adoc.
//! Each check prints one JSON report. Exit 0: the check ran, whatever it found. Exit 2: it did not.

mod ci;
mod common;
mod hunt;
mod locked;
mod newtests;
mod rust_tests;

use common::*;
use serde_json::Value;
use std::collections::BTreeMap;
use std::path::PathBuf;

const USAGE: &str = "usage:
  independent-check locked  --config F --repo DIR --base SHA --head SHA
  independent-check ci      --config F --facts F
  independent-check tests   --config F --repo DIR --base SHA --head SHA --work DIR
  independent-check hunt    --config F --repo DIR --base SHA --head SHA --work DIR --hunts DIR --built DIR
  independent-check combine REPORT...        (exit 0 pass, 1 fail, 3 not checked, 4 needs sign-off)
  independent-check config  --config F       (validate)";

/// The checks that a complete result must hold. A missing one is reported, never assumed.
const REQUIRED: [&str; 4] = ["ci_ran", "locked", "new_tests", "counterexamples"];
/// What this version does not do. Printed on every result so that nobody reads it as done.
const NOT_BUILT: [&str; 4] = [
    "deliberate breakages of each part of the fix",
    "a clean rebuild of the proofs with coqchk and Print Assumptions",
    "sealed reasoning, sealed verdicts and hidden cases",
    "a review by an independent model",
];

fn combine(paths: &[String]) -> Result<i32, String> {
    let mut got: BTreeMap<String, Value> = BTreeMap::new();
    for p in paths {
        let v: Value = std::fs::read_to_string(p)
            .map_err(|e| e.to_string())
            .and_then(|t| serde_json::from_str(&t).map_err(|e| e.to_string()))
            .unwrap_or(Value::Null);
        if let Some(c) = v["check"].as_str() {
            if got.insert(c.to_string(), v.clone()).is_some() {
                return Err(format!("two reports for `{c}`"));
            }
        }
    }
    let mut all = Status::Pass;
    let mut body = String::new();
    for c in REQUIRED {
        let v = got.get(c);
        let s = v
            .and_then(|v| Status::parse(v["status"].as_str()?))
            .unwrap_or(Status::NotChecked);
        all = all.max(s);
        body.push_str(&format!("\n### {c}: {}\n\n", s.words()));
        match v.and_then(|v| v["notes"].as_array()) {
            Some(notes) => {
                let mut notes: Vec<&Value> = notes.iter().collect();
                notes.sort_by_key(|n| {
                    std::cmp::Reverse(n["status"].as_str().and_then(Status::parse))
                });
                for n in notes.iter().take(40) {
                    let st = n["status"]
                        .as_str()
                        .and_then(Status::parse)
                        .map_or("?", Status::words);
                    body.push_str(&format!(
                        "- {st}: {}\n",
                        n["text"].as_str().unwrap_or("").replace('\n', " ")
                    ));
                }
                if notes.len() > 40 {
                    body.push_str(&format!("- ... and {} more\n", notes.len() - 40));
                }
            }
            None => body.push_str("- NOT CHECKED: this check gave no report\n"),
        }
    }
    println!("## Independent check: {}\n\nReport only: this blocks nothing.\n{body}\n### Not built yet\n", all.words());
    for n in NOT_BUILT {
        println!("- {n}");
    }
    Ok(match all {
        Status::Pass => 0,
        Status::Fail => 1,
        Status::NotChecked => 3,
        Status::SignOff => 4,
    })
}

fn go(args: &[String]) -> Result<i32, String> {
    let cmd = args.first().ok_or(USAGE)?;
    if cmd == "combine" {
        return if args.len() > 1 {
            combine(&args[1..])
        } else {
            Err(USAGE.into())
        };
    }
    let mut o: BTreeMap<&str, &str> = BTreeMap::new();
    for pair in args[1..].chunks(2) {
        match pair {
            [k, v] if k.starts_with("--") => o.insert(&k[2..], v),
            _ => return Err(USAGE.into()),
        };
    }
    let get = |k: &str| {
        o.get(k)
            .copied()
            .ok_or_else(|| format!("--{k} is missing\n{USAGE}"))
    };
    let path = |k: &str| -> Result<PathBuf, String> {
        // Commands run in other folders, so every path is made absolute first.
        std::path::absolute(get(k)?).map_err(|e| e.to_string())
    };
    let c = Config::read(&path("config")?)?;
    let sha = |k: &str| -> Result<&str, String> {
        let s = get(k)?;
        if s.len() == 40 && s.bytes().all(|b| b.is_ascii_hexdigit()) {
            Ok(s)
        } else {
            Err(format!("--{k} must be a full commit id"))
        }
    };
    let r = match cmd.as_str() {
        "config" => {
            println!("ok: {}", c.repository);
            return Ok(0);
        }
        "ci" => {
            let t = std::fs::read_to_string(path("facts")?).map_err(|e| e.to_string())?;
            ci::run(&serde_json::from_str(&t).map_err(|e| e.to_string())?, &c)?
        }
        "locked" => locked::run(&path("repo")?, sha("base")?, sha("head")?, &c)?,
        "tests" => newtests::run(
            &path("repo")?,
            sha("base")?,
            sha("head")?,
            &c,
            &path("work")?,
        )?,
        "hunt" => hunt::run(
            &path("repo")?,
            sha("base")?,
            sha("head")?,
            &c,
            &path("hunts")?,
            &path("built")?,
            &path("work")?,
        )?,
        _ => return Err(USAGE.into()),
    };
    println!("{}", r.json());
    Ok(0)
}

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    std::process::exit(go(&args).unwrap_or_else(|e| {
        eprintln!("independent-check: {e}");
        2
    }));
}
