#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# tests/estate-runner-routing.sh: the owned-runner routing of
# docs/OWNED-RUNNERS.adoc (see tests/estate-runner-routing.mjs for the checks).
# Needs bun (Bun.YAML parses the workflows). A missing tool is exit 2 (not
# run), never a pass.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
command -v bun >/dev/null 2>&1 || { echo "estate-runner-routing: not_run: bun is not installed" >&2; exit 2; }
exec bun "$HERE/estate-runner-routing.mjs"
