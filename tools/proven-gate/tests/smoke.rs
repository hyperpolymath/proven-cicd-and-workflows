// SPDX-License-Identifier: MPL-2.0
//! Rust smoke lane: the shipped binary starts, plans this repository, and
//! treats a waiver expiry date as inclusive before failing closed after it.

mod common;

use common::{detect_path, manifest, stdout, temp_repo, NA};
use std::path::Path;

#[test]
fn binary_plans_this_repository_without_waivers() {
    let root = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../..")
        .canonicalize()
        .expect("repository root");
    let output = detect_path(&root, None);
    let plan = stdout(&output);
    assert!(output.status.success(), "plan failed: {plan}");
    assert!(plan.contains("\"ok\": true"), "plan not ok: {plan}");
    assert!(
        plan.contains("\"id\": \"smoke-rust\""),
        "missing smoke-rust: {plan}"
    );
    assert!(
        plan.contains("\"id\": \"p2p-rust\""),
        "missing p2p-rust: {plan}"
    );
    assert!(plan.contains("\"waivers\": []"), "waiver still active: {plan}");
}

#[test]
fn waiver_boundary_is_inclusive_then_fail_closed() {
    let manifest = manifest(&[
        (
            "unit.waiver",
            "reason = \"boundary fixture\"\nuntil = \"2026-12-10\"",
        ),
        ("smoke", NA),
        ("build", NA),
        ("p2p", NA),
    ]);
    let repo = temp_repo("smoke", "waiver-boundary", &manifest);

    for today in ["2026-12-09", "2026-12-10"] {
        let output = repo.detect(today);
        assert!(
            output.status.success(),
            "{today} should pass: {}",
            stdout(&output)
        );
        assert!(stdout(&output).contains("\"until\": \"2026-12-10\""));
    }

    let expired = repo.detect("2026-12-11");
    assert_eq!(expired.status.code(), Some(1));
    assert!(stdout(&expired).contains("waiver-expired: unit/shell waiver expired 2026-12-10"));
}

#[test]
fn invalid_waiver_is_named_not_silently_ignored() {
    let manifest = manifest(&[
        ("unit.waiver", "reason = \"\"\nuntil = \"10/12/2026\""),
        ("smoke", NA),
        ("build", NA),
        ("p2p", NA),
    ]);
    let repo = temp_repo("smoke", "waiver-invalid", &manifest);
    let output = repo.detect("2026-12-10");
    assert_eq!(output.status.code(), Some(1));
    assert!(stdout(&output).contains("waiver-invalid: unit/shell"));
}
