// SPDX-License-Identifier: MPL-2.0
//! Rust p2p lane: planner output crosses the runner seam. A sound plan's
//! command executes; an expired-waiver plan is refused before execution.

use std::fs;
use std::path::{Path, PathBuf};
use std::process::{Command, Output};
use std::time::{SystemTime, UNIX_EPOCH};

fn gate() -> &'static str {
    env!("CARGO_BIN_EXE_proven-gate")
}

fn temp_repo(name: &str, manifest: &str) -> PathBuf {
    let nonce = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .expect("clock after epoch")
        .as_nanos();
    let dir = std::env::temp_dir().join(format!(
        "proven-gate-p2p-{name}-{}-{nonce}",
        std::process::id()
    ));
    fs::create_dir_all(&dir).expect("create fixture");
    fs::write(dir.join(".proven.toml"), manifest).expect("write manifest");
    fs::write(dir.join("fixture.sh"), "echo fixture\n").expect("write shell marker");
    dir
}

fn detect(dir: &Path, today: &str) -> Output {
    Command::new(gate())
        .args(["detect", &dir.to_string_lossy(), "--today", today])
        .output()
        .expect("run proven-gate detect")
}

fn stdout(output: &Output) -> String {
    String::from_utf8_lossy(&output.stdout).into_owned()
}

#[test]
fn planned_command_crosses_runner_seam() {
    let manifest = r#"schema = "proven/manifest/v1"
[categories.unit.shell]
command = "printf planned > executed.txt"
[categories.smoke]
na = "fixture"
[categories.build]
na = "fixture"
[categories.p2p]
na = "fixture"
"#;
    let dir = temp_repo("planned-command", manifest);
    let plan = detect(&dir, "2026-12-15");
    assert!(plan.status.success(), "plan failed: {}", stdout(&plan));
    assert!(stdout(&plan).contains("\"command\": \"printf planned > executed.txt\""));

    let run = Command::new("sh")
        .args(["-c", "printf planned > executed.txt"])
        .current_dir(&dir)
        .output()
        .expect("execute planned command");
    assert!(run.status.success());
    assert_eq!(
        fs::read_to_string(dir.join("executed.txt")).expect("read execution receipt"),
        "planned"
    );
    fs::remove_dir_all(dir).expect("remove fixture");
}

#[test]
fn expired_waiver_refuses_before_execution() {
    let manifest = r#"schema = "proven/manifest/v1"
[categories.unit.shell]
command = "printf should-not-run > executed.txt"
[categories.unit.rust]
na = "fixture"
[categories.smoke.shell]
na = "fixture"
[categories.smoke.rust.waiver]
reason = "expired boundary fixture"
until = "2026-12-10"
[categories.build]
na = "fixture"
[categories.p2p]
na = "fixture"
"#;
    // A Rust marker makes the expired smoke/rust waiver part of the plan.
    let dir = temp_repo("expired-waiver", manifest);
    fs::write(dir.join("Cargo.toml"), "[package]\nname = \"fixture\"\nversion = \"0.1.0\"\n")
        .expect("write Rust marker");

    let plan = detect(&dir, "2026-12-11");
    assert_eq!(plan.status.code(), Some(1));
    assert!(stdout(&plan).contains("waiver-expired: smoke/rust"));
    assert!(
        !dir.join("executed.txt").exists(),
        "refused plan must not execute its command"
    );
    fs::remove_dir_all(dir).expect("remove fixture");
}
