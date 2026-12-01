// SPDX-License-Identifier: MPL-2.0
//! `proven-gate census`: the taxonomy census (W49 S10). Reads `[taxonomy]` in `.proven.toml` and says, for
//! each of the 18 test categories of the standards list, whether a repository declares it
//! `enforced`, `na` (with a reason) or `planned` (until a date). ADVISORY: a gap is a warning, never a
//! failure, until wave 2 (`--strict`). It reports what a repository DECLARES; it does not run or verify the
//! category (that is the gate's and layer 2's job), and says so in its output.
//!
//!   proven-gate census REPO_DIR... [--today YYYY-MM-DD] [--json] [--strict]
//!
//! Exit: 0 report written (warnings included); 1 only with --strict and at least one warning;
//! 2 could not read a manifest (fail closed: an unreadable manifest is not an empty census).

use crate::date;
use std::{fs, path::Path};
use toml::{Table, Value as T};

/// The 18 categories of metadatastician/standards 3-practice/testing-and-benchmarking/TESTING-TAXONOMY.adoc
/// (categories 17 and 18 ratified 2026-09-14), as stable ids.
pub const CATEGORIES: [&str; 18] = [
    "unit", "p2p", "e2e", "build", "execution-runtime", "reflexive", "lifecycle", "smoke", "property",
    "mutation", "fuzz", "contract", "regression", "chaos", "compatibility", "proof-regression",
    "type-safe", "drift",
];

#[derive(Debug, Clone, PartialEq)]
pub enum Decl {
    Enforced,
    Na(String),
    Planned(String),
    Undeclared,
    Invalid(String),
}

pub struct RepoCensus {
    pub repo: String,
    pub rows: Vec<(String, Decl)>,
    pub warnings: Vec<String>,
}

pub fn classify(v: Option<&T>, today: date::Date) -> (Decl, Option<String>) {
    match v {
        None => (Decl::Undeclared, Some("undeclared (the standards scope rule: declare every category, or mark it N/A with a reason)".into())),
        Some(T::String(s)) if s == "enforced" => (Decl::Enforced, None),
        Some(T::Table(t)) if t.len() == 1 && t.contains_key("na") => match t.get("na").and_then(T::as_str).map(str::trim) {
            Some(r) if r.chars().count() >= 8 => (Decl::Na(r.to_string()), None),
            _ => (Decl::Invalid("na needs a reason of at least 8 characters".into()), Some("na without a real reason".into())),
        },
        Some(T::Table(t)) if t.len() == 1 && t.contains_key("planned") => match t.get("planned").and_then(T::as_str).and_then(date::parse) {
            Some(d) if d >= today => (Decl::Planned(format!("{:04}-{:02}-{:02}", d.0, d.1, d.2)), None),
            Some(d) => (Decl::Planned(format!("{:04}-{:02}-{:02}", d.0, d.1, d.2)), Some("planned date has passed".into())),
            None => (Decl::Invalid("planned needs a YYYY-MM-DD date".into()), Some("planned without a valid date".into())),
        },
        Some(other) => (Decl::Invalid(format!("expected \"enforced\", {{ na = \"reason\" }} or {{ planned = \"YYYY-MM-DD\" }}, got {other}")), Some("malformed declaration".into())),
    }
}

pub fn census_repo(dir: &Path, today: date::Date) -> Result<RepoCensus, String> {
    let text = fs::read_to_string(dir.join(".proven.toml")).map_err(|e| format!("{}: cannot read .proven.toml: {e}", dir.display()))?;
    let m: Table = toml::from_str(&text).map_err(|e| format!("{}: .proven.toml is not valid TOML: {e}", dir.display()))?;
    // A wrong or missing schema is an invalid manifest (ER-A8): exit 2, never a census (the gate's `detect` rejects it too).
    if m.get("schema").and_then(T::as_str) != Some("proven/manifest/v1") {
        return Err(format!("{}: .proven.toml schema must be \"proven/manifest/v1\"", dir.display()));
    }
    let empty = Table::new();
    let tax = match m.get("taxonomy") {
        None => &empty,
        Some(T::Table(t)) => t,
        Some(_) => return Err(format!("{}: [taxonomy] must be a table", dir.display())),
    };
    let mut rows = Vec::new();
    let mut warnings = Vec::new();
    for c in CATEGORIES {
        let (d, w) = classify(tax.get(c), today);
        if let Some(w) = w {
            warnings.push(format!("{c}: {w}"));
        }
        rows.push((c.to_string(), d));
    }
    for k in tax.keys() {
        if !CATEGORIES.contains(&k.as_str()) {
            warnings.push(format!("{k}: not one of the 18 standards categories"));
        }
    }
    let repo = fs::canonicalize(dir).ok().and_then(|p| p.file_name().map(|s| s.to_string_lossy().into_owned())).unwrap_or_else(|| dir.display().to_string());
    Ok(RepoCensus { repo, rows, warnings })
}

fn cell(d: &Decl) -> String {
    match d {
        Decl::Enforced => "enforced".into(),
        Decl::Na(r) => format!("n/a: {r}"),
        Decl::Planned(u) => format!("planned until {u}"),
        Decl::Undeclared => "UNDECLARED".into(),
        Decl::Invalid(e) => format!("INVALID: {e}"),
    }
}

/// A table cell: the declaration text with pipes escaped and line breaks folded to spaces, so a reason can neither
/// add a column nor split a row. JSON output keeps the original text (json_str).
fn table_cell(d: &Decl) -> String {
    cell(d).replace('\r', " ").replace('\n', " ").replace('|', "\\|")
}

fn json_str(s: &str) -> String {
    let mut o = String::from("\"");
    for ch in s.chars() {
        match ch {
            '"' => o.push_str("\\\""),
            '\\' => o.push_str("\\\\"),
            '\n' => o.push_str("\\n"),
            c if (c as u32) < 0x20 => o.push_str(&format!("\\u{:04x}", c as u32)),
            c => o.push(c),
        }
    }
    o.push('"');
    o
}

pub fn run(args: &[String]) -> i32 {
    let mut dirs = Vec::new();
    let (mut json, mut strict, mut today) = (false, false, date::today());
    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--json" => json = true,
            "--strict" => strict = true,
            "--today" => {
                i += 1;
                match args.get(i).and_then(|v| date::parse(v)) {
                    Some(d) => today = d,
                    None => {
                        eprintln!("proven-gate census: --today needs YYYY-MM-DD");
                        return 2;
                    }
                }
            }
            a if a.starts_with("--") => {
                eprintln!("proven-gate census: unknown option {a}");
                return 2;
            }
            a => dirs.push(a.to_string()),
        }
        i += 1;
    }
    if dirs.is_empty() {
        eprintln!("proven-gate census: usage: census REPO_DIR... [--today YYYY-MM-DD] [--json] [--strict]");
        return 2;
    }
    let mut all = Vec::new();
    for d in &dirs {
        match census_repo(Path::new(d), today) {
            Ok(c) => all.push(c),
            Err(e) => {
                eprintln!("proven-gate census: {e}");
                return 2;
            }
        }
    }
    let warned: usize = all.iter().map(|c| c.warnings.len()).sum();
    if json {
        let repos: Vec<String> = all.iter().map(|c| {
            let rows: Vec<String> = c.rows.iter().map(|(k, d)| format!("{}:{}", json_str(k), json_str(&cell(d)))).collect();
            let ws: Vec<String> = c.warnings.iter().map(|w| json_str(w)).collect();
            format!("{{\"repo\":{},\"categories\":{{{}}},\"warnings\":[{}]}}", json_str(&c.repo), rows.join(","), ws.join(","))
        }).collect();
        println!("{{\"schema\":\"proven/census/v1\",\"advisory\":true,\"declared_not_verified\":true,\"repos\":[{}]}}", repos.join(","));
    } else {
        println!("Taxonomy census (advisory; reports what each repository DECLARES, not what runs)\n");
        print!("| category |");
        for c in &all { print!(" {} |", c.repo); }
        println!();
        print!("|---|");
        for _ in &all { print!("---|"); }
        println!();
        for (n, cat) in CATEGORIES.iter().enumerate() {
            print!("| {cat} |");
            for c in &all { print!(" {} |", table_cell(&c.rows[n].1)); }
            println!();
        }
        for c in &all {
            for w in &c.warnings { println!("warning: {}: {w}", c.repo); }
        }
        let enforced: Vec<String> = all.iter().map(|c| format!("{}: {} of 18 enforced", c.repo, c.rows.iter().filter(|(_, d)| *d == Decl::Enforced).count())).collect();
        println!("\n{}", enforced.join("; "));
    }
    if strict && warned > 0 { 1 } else { 0 }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicUsize, Ordering};
    static N: AtomicUsize = AtomicUsize::new(0);
    fn repo(toml: &str) -> std::path::PathBuf {
        let d = std::env::temp_dir().join(format!("census-{}-{}", std::process::id(), N.fetch_add(1, Ordering::SeqCst)));
        fs::create_dir_all(&d).unwrap();
        fs::write(d.join(".proven.toml"), toml).unwrap();
        d
    }
    const TODAY: date::Date = (2026, 11, 30);
    fn all_enforced() -> String {
        let mut s = String::from("schema = \"proven/manifest/v1\"\n[taxonomy]\n");
        for c in CATEGORIES { s.push_str(&format!("{c} = \"enforced\"\n")); }
        s
    }
    #[test] fn eighteen_categories() { assert_eq!(CATEGORIES.len(), 18); let mut v = CATEGORIES.to_vec(); v.sort(); v.dedup(); assert_eq!(v.len(), 18); }
    #[test] fn all_declared_is_clean() { let c = census_repo(&repo(&all_enforced()), TODAY).unwrap(); assert!(c.warnings.is_empty()); assert!(c.rows.iter().all(|(_, d)| *d == Decl::Enforced)); }
    #[test] fn missing_table_means_every_category_undeclared() { let c = census_repo(&repo("schema = \"proven/manifest/v1\"\n"), TODAY).unwrap(); assert_eq!(c.warnings.len(), 18); assert!(c.rows.iter().all(|(_, d)| *d == Decl::Undeclared)); }
    #[test] fn one_undeclared_is_one_warning() { let t = all_enforced().replace("fuzz = \"enforced\"\n", ""); let c = census_repo(&repo(&t), TODAY).unwrap(); assert_eq!(c.warnings.len(), 1); assert!(c.warnings[0].starts_with("fuzz:")); }
    #[test] fn na_needs_a_reason() {
        assert!(matches!(classify(Some(&toml::from_str::<Table>("x = { na = \"no\" }").unwrap()["x"]), TODAY).0, Decl::Invalid(_)));
        assert!(matches!(classify(Some(&toml::from_str::<Table>("x = { na = \"no network surface to fuzz\" }").unwrap()["x"]), TODAY).0, Decl::Na(_)));
    }
    #[test] fn planned_expires() {
        let t = |d: &str| toml::from_str::<Table>(&format!("x = {{ planned = \"{d}\" }}")).unwrap()["x"].clone();
        assert!(classify(Some(&t("2026-12-31")), TODAY).1.is_none());
        assert!(classify(Some(&t("2026-11-30")), TODAY).1.is_none(), "planned until today is still planned");
        assert!(classify(Some(&t("2026-11-29")), TODAY).1.is_some());
        assert!(matches!(classify(Some(&t("soon")), TODAY).0, Decl::Invalid(_)));
        assert!(matches!(classify(Some(&t("2026-02-30")), TODAY).0, Decl::Invalid(_)));
    }
    #[test] fn malformed_declarations_are_invalid_not_enforced() {
        for v in ["\"Enforced\"", "true", "{ na = \"a long enough reason\", planned = \"2027-01-01\" }", "{ skip = \"x\" }", "[1]"] {
            let t = toml::from_str::<Table>(&format!("x = {v}")).unwrap();
            assert!(matches!(classify(Some(&t["x"]), TODAY).0, Decl::Invalid(_)), "{v}");
        }
    }
    #[test] fn unknown_category_is_a_warning() { let t = format!("{}e2e-ish = \"enforced\"\n", all_enforced()); let c = census_repo(&repo(&t), TODAY).unwrap(); assert_eq!(c.warnings.len(), 1); }
    #[test] fn unreadable_or_invalid_manifest_is_an_error_not_an_empty_census() {
        assert!(census_repo(Path::new("/nonexistent-dir-for-census"), TODAY).is_err());
        assert!(census_repo(&repo("schema = [unclosed"), TODAY).is_err());
        assert!(census_repo(&repo("schema = \"proven/manifest/v1\"\ntaxonomy = \"x\"\n"), TODAY).is_err());
    }
    #[test] fn na_reason_is_counted_in_characters_not_bytes() {
        // three characters, nine UTF-8 bytes: too short
        assert!(matches!(classify(Some(&toml::from_str::<Table>("x = { na = \"理由短\" }").unwrap()["x"]), TODAY).0, Decl::Invalid(_)));
        // eight characters (24 bytes): long enough, though a byte count could not tell
        assert!(matches!(classify(Some(&toml::from_str::<Table>("x = { na = \"理由は十分に長い\" }").unwrap()["x"]), TODAY).0, Decl::Na(_)));
        // exactly eight ASCII characters is the boundary; seven is not enough
        assert!(matches!(classify(Some(&toml::from_str::<Table>("x = { na = \"12345678\" }").unwrap()["x"]), TODAY).0, Decl::Na(_)));
        assert!(matches!(classify(Some(&toml::from_str::<Table>("x = { na = \"1234567\" }").unwrap()["x"]), TODAY).0, Decl::Invalid(_)));
    }
    #[test] fn table_cells_cannot_add_columns_or_split_rows() {
        let c = table_cell(&Decl::Na("no parser | no network surface\nsecond line\r".into()));
        assert!(!c.contains('\n') && !c.contains('\r'), "{c:?}");
        // every pipe in the cell is escaped
        let bare = c.replace("\\|", "");
        assert!(!bare.contains('|'), "{c:?}");
        assert!(c.contains("no parser \\| no network surface"), "{c:?}");
        // JSON keeps the original text
        assert!(json_str("a | b\nc").contains("a | b"));
    }
    #[test] fn wrong_or_missing_schema_is_an_error_not_a_census() {
        let body = |schema: &str| format!("{schema}[taxonomy]\n{}", CATEGORIES.iter().map(|c| format!("{c} = \"enforced\"\n")).collect::<String>());
        assert!(census_repo(&repo(&body("schema = \"wrong\"\n")), TODAY).is_err(), "wrong schema");
        assert!(census_repo(&repo(&body("")), TODAY).is_err(), "missing schema");
        assert!(census_repo(&repo(&body("schema = 1\n")), TODAY).is_err(), "non-string schema");
        assert!(census_repo(&repo(&body("schema = \"proven/manifest/v1\"\n")), TODAY).is_ok());
        let wrong = repo(&body("schema = \"wrong\"\n")).to_string_lossy().into_owned();
        assert_eq!(run(&[wrong, "--strict".into()]), 2, "a wrong schema is exit 2, never a report");
    }
    #[test] fn exit_codes() {
        let d = repo("schema = \"proven/manifest/v1\"\n").to_string_lossy().into_owned();
        assert_eq!(run(&[d.clone()]), 0, "advisory: warnings do not fail");
        assert_eq!(run(&[d.clone(), "--strict".into()]), 1, "strict: warnings fail");
        assert_eq!(run(&["--nope".into()]), 2);
        assert_eq!(run(&[]), 2);
        assert_eq!(run(&["/nonexistent-dir-for-census".into()]), 2);
        let ok = repo(&all_enforced()).to_string_lossy().into_owned();
        assert_eq!(run(&[ok, "--strict".into()]), 0);
    }
}
