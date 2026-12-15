// SPDX-License-Identifier: MPL-2.0
//! Shared harness for the Rust smoke and p2p lanes.
//!
//! Both lanes drive the shipped `proven-gate` binary against a throwaway
//! fixture repository. Keeping that machinery here, once, means each lane
//! file carries only its own assertions: the smoke lane checks that the
//! binary plans this repository and that waiver expiry is inclusive then
//! fail-closed, the p2p lane checks that a planned command crosses the
//! planner-to-runner seam and that a refused plan never executes.

#![allow(dead_code)]

use std::fmt::Write as _;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::{Command, Output};
use std::time::{SystemTime, UNIX_EPOCH};

/// Path of the shipped binary under test, as Cargo built it for this crate.
pub fn gate() -> &'static str {
    env!("CARGO_BIN_EXE_proven-gate")
}

/// A throwaway fixture repository, removed when the test ends (including
/// on panic, so a failing lane leaves no litter behind).
pub struct Fixture {
    dir: PathBuf,
}

impl Fixture {
    pub fn path(&self) -> &Path {
        &self.dir
    }

    /// Write an extra file into the fixture (for example a language marker).
    pub fn write(&self, name: &str, contents: &str) {
        fs::write(self.dir.join(name), contents).expect("write fixture file");
    }

    pub fn read(&self, name: &str) -> String {
        fs::read_to_string(self.dir.join(name)).expect("read fixture file")
    }

    pub fn exists(&self, name: &str) -> bool {
        self.dir.join(name).exists()
    }

    /// Run `proven-gate detect` on this fixture as of `today`.
    pub fn detect(&self, today: &str) -> Output {
        detect_path(&self.dir, Some(today))
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.dir);
    }
}

/// Create a fixture repository holding `manifest` as `.proven.toml`, plus a
/// shell marker so shell categories are part of the plan. `lane` and `name`
/// only namespace the temporary directory.
pub fn temp_repo(lane: &str, name: &str, manifest: &str) -> Fixture {
    let nonce = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .expect("clock after epoch")
        .as_nanos();
    let dir = std::env::temp_dir().join(format!(
        "proven-gate-{lane}-{name}-{}-{nonce}",
        std::process::id()
    ));
    fs::create_dir_all(&dir).expect("create fixture");
    let fixture = Fixture { dir };
    fixture.write(".proven.toml", manifest);
    fixture.write("fixture.sh", "echo fixture\n");
    fixture
}

/// Build a manifest from `(section, body)` pairs under the v1 schema header,
/// so each test states only the categories it is exercising.
pub fn manifest(sections: &[(&str, &str)]) -> String {
    let mut out = String::from("schema = \"proven/manifest/v1\"\n");
    for (section, body) in sections {
        writeln!(out, "[categories.{section}]\n{body}").expect("write manifest section");
    }
    out
}

/// The manifest body marking a category not applicable in a fixture.
pub const NA: &str = "na = \"fixture\"";

/// Run `proven-gate detect` on `dir`, optionally pinning the date so waiver
/// boundaries are deterministic.
pub fn detect_path(dir: &Path, today: Option<&str>) -> Output {
    let mut command = Command::new(gate());
    command.args(["detect", &dir.to_string_lossy()]);
    if let Some(today) = today {
        command.args(["--today", today]);
    }
    command.output().expect("run proven-gate detect")
}

pub fn stdout(output: &Output) -> String {
    String::from_utf8_lossy(&output.stdout).into_owned()
}
