// SPDX-License-Identifier: MPL-2.0
//! Six Sigma bench gate (TESTING-TAXONOMY Part IV).
//!
//! Baseline = mean of the last 10 history values (main runs). The rounded
//! worse-than-baseline percentage drives the class, against a TOLERANCE T:
//!   Unacceptable   > 2.5 x T worse   exit 1 (blocks)
//!   Acceptable     T .. 2.5 x T      exit 3 (needs the bench-approved label)
//!   Ordinary       within T          exit 0
//!   Extraordinary  > T better        exit 0 (flag)
//! T = max(20, K x spread). The spread is the coefficient of variation (sample standard deviation over the
//! mean, in percent) of the baseline samples (the same last 10), and K = 3. A shared runner swings by more than
//! a fixed 20% (rsr-template main read +0.12% and +21.41% on unrelated commits a minute apart), so the band must
//! widen with the measured noise; three sigma keeps a Gaussian-noise false alarm near 0.3% per run. With fewer
//! than 3 baseline samples there is no spread and T = 20: the old fixed band (20 / 50).
//! A baseline too noisy to gate (T above MAX_TOLERANCE = 35) is exit 2 `TooNoisy`, fail closed, never a wider
//! band: T is capped so that 2.5 x T < 100, which makes a 2x slowdown Unacceptable whenever a verdict is given.
//! No history, a non-positive baseline or a non-finite value is exit 2
//! unless --baselining, which records and passes.

use serde_json::json;

struct Opts {
    current: f64,
    history: Vec<f64>,
    higher_is_better: bool,
    baselining: bool,
}

fn parse_args(args: &[String]) -> Result<Opts, String> {
    let mut current = None;
    let (mut history_raw, mut higher, mut baselining) = (String::new(), false, false);
    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--history" if i + 1 < args.len() => {
                history_raw = args[i + 1].clone();
                i += 1;
            }
            s if s.starts_with("--history=") => history_raw = s["--history=".len()..].to_string(),
            "--higher-is-better" => higher = true,
            "--baselining" => baselining = true,
            s if current.is_none() && !s.starts_with("--") => {
                current = Some(s.parse::<f64>().map_err(|_| format!("CURRENT is not a number: {s}"))?)
            }
            other => return Err(format!("unknown argument {other}")),
        }
        i += 1;
    }
    let history = history_raw
        .split(',')
        .filter(|x| !x.trim().is_empty())
        .map(|x| x.trim().parse::<f64>().map_err(|_| format!("history value is not a number: {x}")))
        .collect::<Result<Vec<_>, _>>()?;
    let current = current.ok_or("usage: proven-gate bench-gate CURRENT [--history v1,v2]")?;
    Ok(Opts { current, history, higher_is_better: higher, baselining })
}

/// The floor of the tolerance, in percent: the old fixed band.
pub const FLOOR_TOLERANCE: f64 = 20.0;
/// How many sigmas of baseline noise the tolerance covers (about 0.3% Gaussian false alarms per run).
pub const K: f64 = 3.0;
/// Above this the baseline is too noisy to gate; 2.5 x 35 = 87.5 < 100 keeps a 2x slowdown Unacceptable.
pub const MAX_TOLERANCE: f64 = 35.0;

/// Spread of the baseline samples: the coefficient of variation in percent (sample standard deviation over the
/// mean), or None with fewer than 3 samples or a non-positive mean (no spread can be stated).
pub fn spread_pct(samples: &[f64]) -> Option<f64> {
    let n = samples.len();
    if n < 3 {
        return None;
    }
    let mean = samples.iter().sum::<f64>() / n as f64;
    if !mean.is_finite() || mean <= 0.0 {
        return None;
    }
    let var = samples.iter().map(|x| (x - mean).powi(2)).sum::<f64>() / (n - 1) as f64;
    Some(var.sqrt() / mean * 100.0)
}

/// T = max(FLOOR_TOLERANCE, K x spread); the floor when there is no spread.
pub fn tolerance_pct(samples: &[f64]) -> f64 {
    match spread_pct(samples) {
        Some(s) => FLOOR_TOLERANCE.max(K * s),
        None => FLOOR_TOLERANCE,
    }
}

/// (class, exit code, worse percentage) against the fixed 20% band (tolerance 20, the old behaviour).
#[cfg(test)]
pub fn classify(current: f64, base: f64, higher_is_better: bool) -> (&'static str, i32, f64) {
    classify_tol(current, base, higher_is_better, FLOOR_TOLERANCE)
}

/// (class, exit code, worse percentage) for a finite current value and a positive baseline, against tolerance T
/// (percent): Unacceptable beyond 2.5 x T worse, Acceptable from T, Extraordinary beyond T better.
pub fn classify_tol(current: f64, base: f64, higher_is_better: bool, tol: f64) -> (&'static str, i32, f64) {
    let worse = if higher_is_better { (base - current) / base } else { (current - base) / base };
    let pct = (worse * 10_000.0).round() / 100.0; // rounded, so float noise cannot slip under a boundary
    let (class, rc) = if pct > 2.5 * tol {
        ("Unacceptable", 1)
    } else if pct >= tol {
        ("Acceptable", 3)
    } else if pct < -tol {
        ("Extraordinary", 0)
    } else {
        ("Ordinary", 0)
    };
    (class, rc, pct)
}

pub fn run(args: &[String]) -> i32 {
    let o = match parse_args(args) {
        Ok(o) => o,
        Err(e) => {
            eprintln!("proven-gate bench-gate: {e}");
            return 2;
        }
    };
    if !o.current.is_finite() || o.history.iter().any(|x| !x.is_finite()) {
        println!("{}", json!({"class": "NoBaseline", "current": o.current.to_string()}));
        eprintln!("non-finite benchmark value: no pass on garbage");
        return 2;
    }
    let last10: Vec<f64> = o.history.iter().rev().take(10).rev().copied().collect();
    if last10.is_empty() {
        if o.baselining {
            println!("{}", json!({"class": "Baselining", "baseline": null, "current": o.current}));
            return 0;
        }
        println!("{}", json!({"class": "NoBaseline", "current": o.current}));
        eprintln!("no history on main and [bench.*] baselining is not set: no pass on absence");
        return 2;
    }
    let base = last10.iter().sum::<f64>() / last10.len() as f64;
    if !base.is_finite() || base <= 0.0 {
        // a zero or negative baseline cannot express a percentage regression
        println!("{}", json!({"class": "NoBaseline", "baseline": base}));
        return 2;
    }
    let spread = spread_pct(&last10);
    let tol = tolerance_pct(&last10);
    if tol > MAX_TOLERANCE {
        println!("{}", json!({"class": "TooNoisy", "baseline": base, "current": o.current, "spread_pct": spread, "tolerance_pct": tol, "max_tolerance_pct": MAX_TOLERANCE, "n": last10.len()}));
        eprintln!("the baseline samples vary too much to gate (3 x spread = {tol:.1}% > {MAX_TOLERANCE}%): no verdict, fail closed; stabilise the benchmark");
        return 2;
    }
    let (class, rc, pct) = classify_tol(o.current, base, o.higher_is_better, tol);
    println!("{}", json!({"class": class, "baseline": base, "current": o.current, "worse_pct": pct, "n": last10.len(), "spread_pct": spread, "tolerance_pct": tol}));
    rc
}


// ---------------------------------------------------------------------------------------------------------
// Relative (paired) mode: `proven-gate bench-compare`. Base and head were measured alternately in ONE job, so
// the per-round ratio head/base cancels runner drift. Verdict from the median ratio and a 95% bootstrap CI of
// that median (fixed seed: same inputs, same verdict). OK: upper <= ok_upper. Unacceptable: lower > bad_lower.
// Otherwise Inconclusive (exit 4): the caller reruns with more rounds and, if still inconclusive, warns.
// ---------------------------------------------------------------------------------------------------------

/// Default thresholds (documented in docs/PROVEN-ADOPTION.adoc): OK at CI upper <= 1.10, Unacceptable at CI lower > 1.25.
pub const DEFAULT_OK_UPPER: f64 = 1.10;
pub const DEFAULT_BAD_LOWER: f64 = 1.25;
pub const DEFAULT_SEED: u64 = 0x5EED_B3C4;
pub const DEFAULT_BOOT: usize = 2000;

/// splitmix64: tiny, dependency-free, fully deterministic.
struct Rng(u64);
impl Rng {
    fn next(&mut self) -> u64 {
        self.0 = self.0.wrapping_add(0x9E37_79B9_7F4A_7C15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        z ^ (z >> 31)
    }
    fn below(&mut self, n: usize) -> usize {
        (self.next() % n as u64) as usize
    }
}

pub fn median(v: &[f64]) -> f64 {
    let mut s = v.to_vec();
    s.sort_by(|a, b| a.partial_cmp(b).unwrap());
    let n = s.len();
    if n % 2 == 1 { s[n / 2] } else { (s[n / 2 - 1] + s[n / 2]) / 2.0 }
}

/// 95% percentile-bootstrap CI of the median of `ratios`.
pub fn bootstrap_median_ci(ratios: &[f64], boots: usize, seed: u64) -> (f64, f64) {
    let n = ratios.len();
    let mut rng = Rng(seed);
    let mut meds: Vec<f64> = (0..boots)
        .map(|_| {
            let d: Vec<f64> = (0..n).map(|_| ratios[rng.below(n)]).collect();
            median(&d)
        })
        .collect();
    meds.sort_by(|a, b| a.partial_cmp(b).unwrap());
    let lo = meds[((boots as f64) * 0.025).floor() as usize];
    let hi = meds[(((boots as f64) * 0.975).ceil() as usize).min(boots - 1)];
    (lo, hi)
}

/// (class, exit) from the CI of the head/base median ratio.
pub fn classify_ratio(lo: f64, hi: f64, ok_upper: f64, bad_lower: f64) -> (&'static str, i32) {
    if lo > bad_lower { ("Unacceptable", 1) } else if hi <= ok_upper { ("OK", 0) } else { ("Inconclusive", 4) }
}

fn parse_list(s: &str, what: &str) -> Result<Vec<f64>, String> {
    s.split(',').filter(|x| !x.trim().is_empty())
        .map(|x| x.trim().parse::<f64>().ok().filter(|v| v.is_finite() && *v > 0.0)
            .ok_or_else(|| format!("{what} value is not a positive number: {x}")))
        .collect()
}

/// The declared workload of a `[bench.NAME]` table: what job the command does, as a version string the
/// repository changes when the job changes (never when only its speed does). Absent is "". A paired comparison
/// is graded only between two checkouts that declare the same workload; a value that is not a non-empty,
/// single-line string is a configuration error, never a silent default.
pub fn workload_of(t: &toml::Table) -> Result<String, String> {
    match t.get("workload") {
        None => Ok(String::new()),
        Some(toml::Value::String(s)) if !s.trim().is_empty() && !s.contains(['\n', '\r']) => Ok(s.clone()),
        Some(v) => Err(format!("workload must be a non-empty, single-line string, got {v}")),
    }
}

/// `bench-workload REPO_DIR NAME`: print the workload `[bench.NAME]` declares in REPO_DIR/.proven.toml.
/// No manifest, no such bench or no `workload` key prints an empty line (the "undeclared" workload, which an
/// older checkout has). Exit 2, printing nothing on stdout, when the manifest is not valid TOML or the value is
/// malformed: the caller then fails closed instead of comparing against a guessed workload.
pub fn run_workload(args: &[String]) -> i32 {
    let fail = |m: String| { eprintln!("proven-gate bench-workload: {m}"); 2 };
    let [dir, name] = args else { return fail("usage: proven-gate bench-workload REPO_DIR NAME".into()) };
    let p = std::path::Path::new(dir).join(".proven.toml");
    let text = match std::fs::read_to_string(&p) {
        Ok(t) => t,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => { println!(); return 0 }
        Err(e) => return fail(format!("{}: {e}", p.display())),
    };
    let m: toml::Table = match toml::from_str(&text) { Ok(m) => m, Err(e) => return fail(format!("{}: not valid TOML: {e}", p.display())) };
    let bench = m.get("bench").and_then(toml::Value::as_table).and_then(|b| b.get(name.as_str())).and_then(toml::Value::as_table);
    match bench.map(workload_of).unwrap_or(Ok(String::new())) {
        Ok(w) => { println!("{w}"); 0 }
        Err(e) => fail(format!("{}: [bench.{name}] {e}", p.display())),
    }
}

pub fn run_compare(args: &[String]) -> i32 {
    let (mut base, mut head) = (String::new(), String::new());
    let (mut ok_upper, mut bad_lower, mut seed, mut boots) = (DEFAULT_OK_UPPER, DEFAULT_BAD_LOWER, DEFAULT_SEED, DEFAULT_BOOT);
    let mut higher = false;
    let mut i = 0;
    let fail = |m: String| { eprintln!("proven-gate bench-compare: {m}"); 2 };
    while i < args.len() {
        let val = |i: usize| args.get(i + 1).cloned().ok_or(format!("{} needs a value", args[i]));
        let r: Result<(), String> = (|| {
            match args[i].as_str() {
                "--base" => { base = val(i)?; i += 1 }
                "--head" => { head = val(i)?; i += 1 }
                "--ok-upper" => { ok_upper = val(i)?.parse().map_err(|_| "bad --ok-upper")?; i += 1 }
                "--bad-lower" => { bad_lower = val(i)?.parse().map_err(|_| "bad --bad-lower")?; i += 1 }
                "--seed" => { seed = val(i)?.parse().map_err(|_| "bad --seed")?; i += 1 }
                "--boots" => { boots = val(i)?.parse().map_err(|_| "bad --boots")?; i += 1 }
                "--higher-is-better" => higher = true,
                o => return Err(format!("unknown argument {o}")),
            }
            Ok(())
        })();
        if let Err(e) = r { return fail(e); }
        i += 1;
    }
    let (b, h) = match (parse_list(&base, "base"), parse_list(&head, "head")) {
        (Ok(b), Ok(h)) => (b, h),
        (Err(e), _) | (_, Err(e)) => return fail(e),
    };
    if b.len() != h.len() || b.len() < 3 { return fail("need equal-length base/head lists of at least 3 rounds".into()); }
    if !(ok_upper.is_finite() && bad_lower.is_finite() && ok_upper > 0.0 && bad_lower >= ok_upper) { return fail("thresholds need 0 < ok-upper <= bad-lower".into()); }
    if boots < 200 { return fail("--boots must be at least 200".into()); }
    // ratio is "how much worse": head/base for lower-is-better, base/head for higher-is-better
    let ratios: Vec<f64> = b.iter().zip(&h).map(|(b, h)| if higher { b / h } else { h / b }).collect();
    let (lo, hi) = bootstrap_median_ci(&ratios, boots, seed);
    let (class, rc) = classify_ratio(lo, hi, ok_upper, bad_lower);
    println!("{}", json!({
        "mode": "relative", "class": class, "rounds": b.len(), "base": b, "head": h, "ratios": ratios,
        "base_median": median(&b), "head_median": median(&h), "median_ratio": median(&ratios),
        "ci95": [lo, hi], "ok_upper": ok_upper, "bad_lower": bad_lower, "seed": seed, "boots": boots,
    }));
    rc
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn boundaries() {
        assert_eq!(classify(151.0, 100.0, false).0, "Unacceptable");
        assert_eq!(classify(150.0, 100.0, false).0, "Acceptable");
        assert_eq!(classify(120.0, 100.0, false).0, "Acceptable");
        assert_eq!(classify(119.0, 100.0, false).0, "Ordinary");
        assert_eq!(classify(70.0, 100.0, false).0, "Extraordinary");
    }

    #[test]
    fn workload_is_a_nonempty_single_line_string_or_absent() {
        let t = |s: &str| toml::from_str::<toml::Table>(s).unwrap();
        assert_eq!(workload_of(&t("command = \"x\"")), Ok(String::new()));
        assert_eq!(workload_of(&t("workload = \"deed-profile\"")), Ok("deed-profile".into()));
        for bad in ["workload = \"\"", "workload = \"  \"", "workload = \"a\\nb\"", "workload = 2", "workload = true"] {
            assert!(workload_of(&t(bad)).is_err(), "{bad} should be refused");
        }
    }

    #[test]
    fn float_noise_at_twenty_percent_is_acceptable() {
        assert_eq!(classify(1.2, 1.0, false).0, "Acceptable");
    }

    #[test]
    fn higher_is_better_flips_direction() {
        assert_eq!(classify(60.0, 100.0, true), ("Acceptable", 3, 40.0));
    }

    #[test]
    fn only_last_ten_count() {
        let args: Vec<String> = ["130", "--history", "1000,1000,1000,1000,1000,1000,1000,1000,1000,1000,100,100,100,100,100,100,100,100,100,100"]
            .iter().map(|s| s.to_string()).collect();
        assert_eq!(run(&args), 3);
    }


    fn args(v: &[&str]) -> Vec<String> {
        v.iter().map(|s| s.to_string()).collect()
    }

    // a baseline that swings like a shared runner (CV about 11%, so T = 3 x CV is about 33%)
    const NOISY: &str = "100,121,100,102,99,100,119,101,100,98";

    #[test]
    fn spread_needs_three_positive_samples() {
        assert_eq!(spread_pct(&[]), None);
        assert_eq!(spread_pct(&[100.0, 120.0]), None);
        assert_eq!(spread_pct(&[0.0, 0.0, 0.0]), None);
        assert_eq!(spread_pct(&[100.0, 100.0, 100.0]), Some(0.0));
        // mean 100, sample sd 10 -> 10%
        let s = spread_pct(&[90.0, 100.0, 110.0]).unwrap();
        assert!((s - 10.0).abs() < 1e-9, "{s}");
    }

    #[test]
    fn tolerance_is_never_below_the_old_band_and_widens_with_noise() {
        assert_eq!(tolerance_pct(&[100.0, 100.0, 100.0]), 20.0);
        assert_eq!(tolerance_pct(&[100.0, 101.0]), 20.0); // no spread: the old fixed band
        assert_eq!(tolerance_pct(&[100.0, 101.0, 99.0]), 20.0); // quiet: 3 x 1% < 20
        let noisy: Vec<f64> = NOISY.split(',').map(|x| x.parse().unwrap()).collect();
        let t = tolerance_pct(&noisy);
        assert!(t > 20.0 && t < MAX_TOLERANCE, "{t}");
    }

    #[test]
    fn the_cap_keeps_a_two_times_slowdown_unacceptable() {
        assert!(2.5 * MAX_TOLERANCE < 100.0);
        // at the cap itself, +100% is beyond 2.5 x T
        assert_eq!(classify_tol(200.0, 100.0, false, MAX_TOLERANCE).0, "Unacceptable");
    }

    #[test]
    fn a_noisy_baseline_no_longer_flags_runner_swing_but_still_blocks_a_real_slowdown() {
        // +25% would be Acceptable (needs a label) in the fixed band; against this baseline it is runner swing
        assert_eq!(run(&args(&["125", "--history", NOISY])), 0);
        // a planted 2x slowdown is still Unacceptable (exit 1)
        assert_eq!(run(&args(&["200", "--history", NOISY])), 1);
        // an unchanged value is Ordinary
        assert_eq!(run(&args(&["100", "--history", NOISY])), 0);
    }

    #[test]
    fn a_quiet_baseline_keeps_the_old_band() {
        let h = "100,100,101,99,100,100,100,101,99,100";
        assert_eq!(run(&args(&["119", "--history", h])), 0);
        assert_eq!(run(&args(&["120", "--history", h])), 3);
        assert_eq!(run(&args(&["151", "--history", h])), 1);
    }

    #[test]
    fn a_baseline_too_noisy_to_gate_fails_closed() {
        // CV about 45%: T = 135 > 35: no verdict at all, never a wide band that passes
        assert_eq!(run(&args(&["100", "--history", "50,200,60,190,55,210,70,180,40,220"])), 2);
    }
    #[test]
    fn absence_and_garbage_fail() {
        let a = |v: &[&str]| run(&v.iter().map(|s| s.to_string()).collect::<Vec<_>>());
        assert_eq!(a(&["100"]), 2);
        assert_eq!(a(&["100", "--baselining"]), 0);
        assert_eq!(a(&["nan", "--history", "100"]), 2);
        assert_eq!(a(&["100", "--history", "nan,100"]), 2);
        assert_eq!(a(&["5", "--history=-10"]), 2);
        assert_eq!(a(&["1.7e308", "--history=1e308,1e308"]), 2);
    }

    #[test]
    fn compare_verdicts_and_determinism() {
        let a = |v: &[&str]| run_compare(&v.iter().map(|s| s.to_string()).collect::<Vec<_>>());
        let b = "1,1,1,1,1,1,1,1,1";
        assert_eq!(a(&["--base", b, "--head", b]), 0);
        assert_eq!(a(&["--base", b, "--head", "2,2,2,2,2,2,2,2,2"]), 1);
        assert_eq!(a(&["--base", b, "--head", "1.15,1.15,1.15,1.15,1.15,1.15,1.15,1.15,1.15"]), 4);
        assert_eq!(a(&["--base", b, "--head", "1,1"]), 2);
        assert_eq!(a(&["--base", b, "--head", "1,1,1,1,1,1,1,1,x"]), 2);
        let r = [1.0, 1.3, 0.9, 1.05, 1.0, 1.2, 0.95, 1.1, 1.0];
        assert_eq!(bootstrap_median_ci(&r, 2000, 7), bootstrap_median_ci(&r, 2000, 7));
    }
}
