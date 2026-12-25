#!/usr/bin/env python3
# SPDX-License-Identifier: MPL-2.0
"""Reject any gate-name variant other than exactly "CI / gate".

Scans workflow/template text for `context:` values and ruleset JSON for
required_status_checks contexts. A value is gate-like when, ignoring case
and surrounding space, it is ci, a slash or hyphen, gate. Gate-like values
pass only when byte-identical to the canonical name. Non-gate contexts
(scan / gitleaks and friends) are ignored.

Exit 0: no variant found. Exit 1: variants listed, one per line.
Usage: check_gate_name.py PATH [PATH...]   (files or directories)
"""
import json, re, sys
from pathlib import Path

CANONICAL = "CI / gate"
GATE_LIKE = re.compile(r"^\s*ci\s*[/-]\s*gate\s*$", re.IGNORECASE)
CONTEXT_LINE = re.compile(r"""context:\s*["']([^"'\n]+)["']|context:\s*([^\s"'\n#,}]+)""")

def check_value(value, where, bad):
    if GATE_LIKE.match(value) and value != CANONICAL:
        bad.append(f"{where}: gate-name variant {value!r}, canonical is {CANONICAL!r}")

def scan_text(path, bad):
    for n, line in enumerate(path.read_text(errors="replace").splitlines(), 1):
        m = CONTEXT_LINE.search(line)
        if m:
            check_value((m.group(1) or m.group(2)).strip(), f"{path}:{n}", bad)

def scan_json(path, bad):
    try:
        data = json.loads(path.read_text())
    except (json.JSONDecodeError, UnicodeDecodeError):
        return scan_text(path, bad)
    def walk(node):
        if isinstance(node, dict):
            if isinstance(node.get("context"), str):
                check_value(node["context"], str(path), bad)
            for v in node.values():
                walk(v)
        elif isinstance(node, list):
            for v in node:
                walk(v)
    walk(data)

def main(argv):
    bad, scanned = [], 0
    for arg in argv[1:]:
        p = Path(arg)
        files = [p] if p.is_file() else sorted(
            f for f in p.rglob("*") if f.is_file() and f.suffix in
            {".yml", ".yaml", ".json", ".template", ".txt"})
        for f in files:
            scanned += 1
            (scan_json if f.suffix == ".json" else scan_text)(f, bad)
    for line in bad:
        print(line)
    print(f"checked {scanned} files, gate-name variants found: {len(bad)}")
    return 1 if bad else 0

if __name__ == "__main__":
    sys.exit(main(sys.argv))
