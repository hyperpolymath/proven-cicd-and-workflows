// SPDX-License-Identifier: MPL-2.0
//! independent-check: report-only checks of a proof or test change. See docs/INDEPENDENT-CHECK.adoc.
//! Each check prints one JSON report. Exit 0: the check ran, whatever it found. Exit 2: it did not.

mod breakages;
mod ci;
mod common;
mod hunt;
mod locked;
mod newtests;
mod runner;
mod rust_tests;

use common::{Config, Status};
use serde_json::Value;
use std::collections::{BTreeMap, BTreeSet};
use std::path::PathBuf;

const USAGE: &str = "usage:
  independent-check locked  --config F --repo DIR --base SHA --head SHA
  independent-check ci      --config F --facts F
  independent-check tests   --config F --repo DIR --base SHA --head SHA --work DIR
  independent-check hunt    --config F --repo DIR --base SHA --head SHA --work DIR --hunts DIR --built DIR
  independent-check breakages --config F --repo DIR --base SHA --head SHA --work DIR [--shard K/N] [--minutes M]
  independent-check combine [REPORT...]      (exit 0 pass, 1 fail, 3 not checked, 4 needs sign-off)
  independent-check config  --config F       (validate)";

/// The checks that a complete result must hold. A missing one is reported, never assumed.
const REQUIRED: [&str; 5] = [
    "ci_ran",
    "locked",
    "new_tests",
    "breakages",
    "counterexamples",
];
/// What this version does not do. Printed on every result so that nobody reads it as done.
const NOT_BUILT: [&str; 4] = [
    "deliberate breakages of proofs, and of code in other languages than Rust beyond undoing it",
    "a clean rebuild of the proofs with coqchk and Print Assumptions",
    "sealed reasoning, sealed verdicts and hidden cases",
    "a review by an independent model",
];

/// The status and the notes of one check, from all the reports that gave a part of it.
fn merge(parts: &[Value]) -> (Status, Vec<(Status, String)>) {
    if parts.is_empty() {
        let none = "this check gave no report".to_string();
        return (Status::NotChecked, vec![(Status::NotChecked, none)]);
    }
    let mut all = Status::Pass;
    let mut notes = Vec::new();
    // Shards: each says which one it is of how many, and all of them must be there.
    let shard = |v: &Value| Some((v["shard"][0].as_u64()?, v["shard"][1].as_u64()?));
    let of = shard(&parts[0]).map_or(1, |x| x.1);
    let got: BTreeSet<u64> = parts
        .iter()
        .map(|v| shard(v).unwrap_or((1, 1)))
        .filter(|x| x.1 == of)
        .map(|x| x.0)
        .collect();
    if parts.len() as u64 != of || !(1..=of).all(|k| got.contains(&k)) {
        all = Status::NotChecked;
        let text = format!("{} of {of} parts of this check gave a report", got.len());
        notes.push((all, text));
    }
    for v in parts {
        let s = v["status"].as_str().and_then(Status::parse);
        all = all.max(s.unwrap_or(Status::NotChecked));
        for n in v["notes"].as_array().into_iter().flatten() {
            // A note without a known status must not look like a pass.
            let st = n["status"].as_str().and_then(Status::parse);
            let text = n["text"].as_str().unwrap_or("").replace('\n', " ");
            notes.push((st.unwrap_or(Status::NotChecked), text));
        }
    }
    notes.sort_by_key(|n| std::cmp::Reverse(n.0));
    (all, notes)
}

fn combine(paths: &[String]) -> Result<i32, String> {
    const SHOWN: usize = 40;
    let mut got: BTreeMap<String, Vec<Value>> = BTreeMap::new();
    for p in paths {
        let v: Value = std::fs::read_to_string(p)
            .map_err(|e| e.to_string())
            .and_then(|t| serde_json::from_str(&t).map_err(|e| e.to_string()))
            .unwrap_or(Value::Null);
        if let Some(c) = v["check"].as_str() {
            let have = got.entry(c.to_string()).or_default();
            if have.iter().any(|x| x["shard"] == v["shard"]) {
                return Err(format!("two reports for `{c}`"));
            }
            have.push(v);
        }
    }
    let mut all = Status::Pass;
    let mut body = String::new();
    for c in REQUIRED {
        let (s, notes) = merge(got.get(c).map_or(&[], Vec::as_slice));
        all = all.max(s);
        body.push_str(&format!("\n### {c}: {}\n\n", s.words()));
        for (st, text) in notes.iter().take(SHOWN) {
            body.push_str(&format!("- {}: {text}\n", st.words()));
        }
        if notes.len() > SHOWN {
            body.push_str(&format!("- ... and {} more\n", notes.len() - SHOWN));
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

/// `K/N` with `K` from 1 to `N`.
fn shard(s: &str) -> Result<(usize, usize), String> {
    s.split_once('/')
        .and_then(|(k, n)| Some((k.parse().ok()?, n.parse().ok()?)))
        .filter(|(k, n)| (1..=*n).contains(k) && *n <= 32)
        .ok_or_else(|| "--shard must be K/N, with K from 1 to N".to_string())
}

fn go(args: &[String]) -> Result<i32, String> {
    let cmd = args.first().ok_or(USAGE)?;
    if cmd == "combine" {
        return combine(&args[1..]);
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
        "breakages" => {
            let l = breakages::Limits {
                shard: shard(o.get("shard").unwrap_or(&"1/1"))?,
                minutes: o
                    .get("minutes")
                    .unwrap_or(&"60")
                    .parse()
                    .map_err(|_| "--minutes must be a number")?,
            };
            let (repo, work) = (path("repo")?, path("work")?);
            let mut r = breakages::run(&repo, sha("base")?, sha("head")?, &c, &work, &l)?;
            r.shard = Some(l.shard);
            r
        }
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
