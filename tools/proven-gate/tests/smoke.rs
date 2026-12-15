// SPDX-License-Identifier: MPL-2.0
//! Rust smoke lane: the shipped binary starts, plans this repository, and
//! treats a waiver expiry date as inclusive before failing closed after it.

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
        "proven-gate-smoke-{name}-{}-{nonce}",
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
fn binary_plans_this_repository_without_waivers() {
    let root = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../..")
        .canonicalize()
        .expect("repository root");
    let output = Command::new(gate())
        .args(["detect", &root.to_string_lossy()])
        .output()
        .expect("run proven-gate detect on repository");
    let plan = stdout(&output);
    assert!(output.status.success(), "plan failed: {plan}");
    assert!(plan.contains("\"ok\": true"), "plan not ok: {plan}");
    assert!(plan.contains("\"id\": \"smoke-rust\""), "missing smoke-rust: {plan}");
    assert!(plan.contains("\"id\": \"p2p-rust\""), "missing p2p-rust: {plan}");
    assert!(plan.contains("\"waivers\": []"), "waiver still active: {plan}");
}

#[test]
fn waiver_boundary_is_inclusive_then_fail_closed() {
    let manifest = r#"schema = "proven/manifest/v1"
[categories.unit.waiver]
reason = "boundary fixture"
until = "2026-12-10"
[categories.smoke]
na = "fixture"
[categories.build]
na = "fixture"
[categories.p2p]
na = "fixture"
"#;
    let dir = temp_repo("waiver-boundary", manifest);

    for today in ["2026-12-09", "2026-12-10"] {
        let output = detect(&dir, today);
        assert!(output.status.success(), "{today} should pass: {}", stdout(&output));
        assert!(stdout(&output).contains("\"until\": \"2026-12-10\""));
    }

    let expired = detect(&dir, "2026-12-11");
    assert_eq!(expired.status.code(), Some(1));
    assert!(stdout(&expired).contains("waiver-expired: unit/shell waiver expired 2026-12-10"));

    fs::remove_dir_all(dir).expect("remove fixture");
}

#[test]
fn invalid_waiver_is_named_not_silently_ignored() {
    let manifest = r#"schema = "proven/manifest/v1"
[categories.unit.waiver]
reason = ""
until = "10/12/2026"
[categories.smoke]
na = "fixture"
[categories.build]
na = "fixture"
[categories.p2p]
na = "fixture"
"#;
    let dir = temp_repo("waiver-invalid", manifest);
    let output = detect(&dir, "2026-12-10");
    assert_eq!(output.status.code(), Some(1));
    assert!(stdout(&output).contains("waiver-invalid: unit/shell"));
    fs::remove_dir_all(dir).expect("remove fixture");
}
