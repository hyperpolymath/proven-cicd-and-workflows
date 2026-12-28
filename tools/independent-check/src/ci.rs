// SPDX-License-Identifier: MPL-2.0
//! Did CI really run on this commit? Reads a file of recorded facts (scripts/independent-check.sh
//! collects them) and decides without a network. A workflow that fails at startup creates no jobs
//! and is absent from the checks a pull request shows, so silence is treated as a finding.

use crate::common::{Config, Report, Status};
use serde_json::Value;
use std::collections::BTreeMap;

/// Days since 1970-01-01 of an ISO 8601 date.
fn days(iso: &str) -> Option<i64> {
    let mut it = iso.get(..10)?.split('-').map(|p| p.parse::<i64>().ok());
    let (y, m, d) = (it.next()??, it.next()??, it.next()??);
    let y = if m <= 2 { y - 1 } else { y };
    let era = y.div_euclid(400);
    let yoe = y - era * 400;
    let doy = (153 * (m + if m > 2 { -3 } else { 9 }) + 2) / 5 + d - 1;
    Some(era * 146097 + yoe * 365 + yoe / 4 - yoe / 100 + doy - 719468)
}

fn base_name(p: &str) -> &str {
    p.rsplit('/').next().unwrap_or(p)
}

pub fn run(facts: &Value, c: &Config) -> Result<Report, String> {
    let mut r = Report::new("ci_ran");
    let runs = facts["runs"]
        .as_array()
        .ok_or("ci facts: `runs` is missing")?;
    let now = facts["now"]
        .as_str()
        .and_then(days)
        .ok_or("ci facts: `now` is missing")?;
    let present: Vec<&str> = facts["workflows_at_head"]
        .as_array()
        .ok_or("ci facts: `workflows_at_head` is missing")?
        .iter()
        .filter_map(|v| v.as_str().map(base_name))
        .collect();
    // The newest run of each workflow and event is the one that counts.
    let mut latest: BTreeMap<(String, String), &Value> = BTreeMap::new();
    for run in runs {
        let key = (
            base_name(
                run["path"]
                    .as_str()
                    .ok_or("ci facts: a run has no `path`")?,
            )
            .to_string(),
            run["event"].as_str().unwrap_or("").to_string(),
        );
        let id = |v: &Value| v["id"].as_i64().unwrap_or(0);
        if latest.get(&key).is_none_or(|old| id(old) < id(run)) {
            latest.insert(key, run);
        }
    }
    let mut seen = Vec::new();
    for ((file, event), run) in &latest {
        seen.push(file.as_str());
        let expected = c.expected_workflows.iter().any(|w| w == file);
        let status = run["status"].as_str().unwrap_or("");
        let conclusion = run["conclusion"].as_str().unwrap_or("");
        let jobs = run["jobs_ran"].as_i64();
        if status != "completed" {
            r.note(
                Status::NotChecked,
                format!("{file} ({event}) has not finished: {status}"),
            );
        } else if conclusion == "startup_failure" || jobs == Some(0) && conclusion != "skipped" {
            r.note(Status::NotChecked, format!("{file} ({event}) NEVER STARTED: conclusion {conclusion}, 0 jobs ran. The pull request page does not show this"));
        } else if jobs.is_none() {
            r.note(
                Status::NotChecked,
                format!("{file} ({event}): the number of jobs is unknown"),
            );
        } else if conclusion == "success" {
            if expected {
                r.note(
                    Status::Pass,
                    format!(
                        "{file} ({event}) ran {} job(s) and succeeded",
                        jobs.unwrap_or(0)
                    ),
                );
            }
        } else if matches!(conclusion, "failure" | "timed_out") {
            r.note(
                Status::Fail,
                format!("{file} ({event}) ran and ended as {conclusion}"),
            );
        } else if expected {
            r.note(
                Status::NotChecked,
                format!("{file} ({event}) ended as {conclusion}, so it checked nothing"),
            );
        }
    }
    for w in &c.expected_workflows {
        if !present.contains(&w.as_str()) {
            r.note(
                Status::NotChecked,
                format!("{w} is expected but is not in the repository at this commit"),
            );
        } else if !seen.contains(&w.as_str()) {
            r.note(
                Status::NotChecked,
                format!("{w} is expected but has no run at all on this commit"),
            );
        }
        match facts["last_success_on_default"][w]
            .as_str()
            .and_then(|s| days(s).map(|d| (s, d)))
        {
            Some((s, d)) if now - d > c.max_days_since_success => r.note(
                Status::NotChecked,
                format!(
                    "{w} last succeeded on the default branch on {}, {} days ago (limit {})",
                    &s[..10],
                    now - d,
                    c.max_days_since_success
                ),
            ),
            Some(_) => {}
            None => r.note(
                Status::NotChecked,
                format!("{w} has no recorded success on the default branch"),
            ),
        }
    }
    Ok(r)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn cfg() -> Config {
        Config::parse(r#"{"schema_version":1,"repository":"a/b","build":["x"],"test":["x"],"tests":["t"],"harness":["h"],"proofs":[],"expected_workflows":["rust-ci.yml"],"max_days_since_success":7,"hunts":[]}"#).unwrap()
    }
    fn facts(conclusion: &str, jobs: i64, last: &str) -> Value {
        json!({"now": "2026-12-28T00:00:00Z", "workflows_at_head": [".github/workflows/rust-ci.yml"],
               "runs": [{"id": 1, "path": ".github/workflows/rust-ci.yml", "event": "pull_request", "status": "completed", "conclusion": conclusion, "jobs_ran": jobs}],
               "last_success_on_default": {"rust-ci.yml": last}})
    }

    #[test]
    fn a_healthy_run_passes() {
        assert_eq!(
            run(&facts("success", 3, "2026-12-27T00:00:00Z"), &cfg())
                .unwrap()
                .status,
            Status::Pass
        );
    }

    #[test]
    fn silence_is_never_a_pass() {
        for f in [
            facts("startup_failure", 0, "2026-12-27T00:00:00Z"),
            facts("failure", 0, "2026-12-27T00:00:00Z"),
            facts("cancelled", 1, "2026-12-27T00:00:00Z"),
            facts("success", 3, "2026-11-24T00:00:00Z"),
        ] {
            assert_eq!(run(&f, &cfg()).unwrap().status, Status::NotChecked, "{f}");
        }
        let mut none = facts("success", 3, "2026-12-27T00:00:00Z");
        none["runs"] = json!([]);
        assert_eq!(run(&none, &cfg()).unwrap().status, Status::NotChecked);
        assert_eq!(
            run(&facts("failure", 2, "2026-12-27T00:00:00Z"), &cfg())
                .unwrap()
                .status,
            Status::Fail
        );
    }

    #[test]
    fn dates() {
        assert_eq!(days("1970-01-01"), Some(0));
        assert_eq!(
            days("2026-12-28").unwrap() - days("2026-11-24").unwrap(),
            34
        );
        assert_eq!(days("2024-03-01").unwrap() - days("2024-02-28").unwrap(), 2);
    }
}
