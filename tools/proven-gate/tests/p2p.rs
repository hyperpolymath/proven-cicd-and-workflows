// SPDX-License-Identifier: MPL-2.0
//! Rust p2p lane: planner output crosses the runner seam. A sound plan's
//! command executes; an expired-waiver plan is refused before execution.

mod common;

use common::{manifest, stdout, temp_repo, NA};
use std::process::Command;

#[test]
fn planned_command_crosses_runner_seam() {
    let manifest = manifest(&[
        ("unit.shell", "command = \"printf planned > executed.txt\""),
        ("smoke", NA),
        ("build", NA),
        ("p2p", NA),
    ]);
    let repo = temp_repo("p2p", "planned-command", &manifest);
    let plan = repo.detect("2026-12-15");
    assert!(plan.status.success(), "plan failed: {}", stdout(&plan));
    assert!(stdout(&plan).contains("\"command\": \"printf planned > executed.txt\""));

    let run = Command::new("sh")
        .args(["-c", "printf planned > executed.txt"])
        .current_dir(repo.path())
        .output()
        .expect("execute planned command");
    assert!(run.status.success());
    assert_eq!(repo.read("executed.txt"), "planned");
}

#[test]
fn expired_waiver_refuses_before_execution() {
    let manifest = manifest(&[
        (
            "unit.shell",
            "command = \"printf should-not-run > executed.txt\"",
        ),
        ("unit.rust", NA),
        ("smoke.shell", NA),
        (
            "smoke.rust.waiver",
            "reason = \"expired boundary fixture\"\nuntil = \"2026-12-10\"",
        ),
        ("build", NA),
        ("p2p", NA),
    ]);
    let repo = temp_repo("p2p", "expired-waiver", &manifest);
    // A Rust marker makes the expired smoke/rust waiver part of the plan.
    repo.write(
        "Cargo.toml",
        "[package]\nname = \"fixture\"\nversion = \"0.1.0\"\n",
    );

    let plan = repo.detect("2026-12-11");
    assert_eq!(plan.status.code(), Some(1));
    assert!(stdout(&plan).contains("waiver-expired: smoke/rust"));
    assert!(
        !repo.exists("executed.txt"),
        "refused plan must not execute its command"
    );
}
