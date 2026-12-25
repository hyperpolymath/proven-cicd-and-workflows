#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
set -euo pipefail
# This is a scoped lexical policy check, not an effect or import analysis.
# Callers narrowing the scope must include the FFI implementation's imports.
fail() { echo "::error::$*" >&2; exit 1; }
tmp=$(mktemp)
trap 'rm -f "$tmp"' EXIT
git ls-files -z -- '*.zig' > "$tmp" || fail 'cannot enumerate tracked Zig sources'
mapfile -d '' -t sources < "$tmp"
selected=()
if [[ -n ${FFI_PATHS:-} ]]; then
    while IFS= read -r path || [[ -n "$path" ]]; do
        [[ -n "$path" ]] || continue
        # Literal repository-relative roots: no negative patterns or traversal.
        [[ "$path" != /* && "$path" != -* && "$path" != :* && "$path" != *'..'* && "$path" != *'*'* && "$path" != *'?'* ]] \
            || fail "invalid FFI source root: $path"
        path=${path%/}
        matched=0
        for source in "${sources[@]}"; do
            if [[ "$source" == "$path" || "$source" == "$path/"* ]]; then
                selected+=("$source"); matched=1
            fi
        done
        [[ $matched == 1 ]] || fail "FFI source root matches no tracked Zig files: $path"
    done <<< "$FFI_PATHS"
    [[ ${#selected[@]} -gt 0 ]] || fail 'explicit FFI scope is empty'
else
    selected=("${sources[@]}")
fi
if [[ ${#selected[@]} == 0 ]]; then
    echo 'NOT APPLICABLE: no tracked Zig sources'
    exit 0
fi
for source in "${selected[@]}"; do
    [[ -f "$source" ]] || fail "missing tracked source: $source"
    # Token policy adapted from stateful-artefacts' reviewed issue #42 fixture.
    awk '
        function reject() {
            printf "%s:%d: external or unclassified std.fs/std.io use\n", FILENAME, start
            failed = 1
            state = 0
        }
        function token(t) {
            if (state == 0) {
                if (t == "std") { state = 1; start = NR }
            } else if (state == 1) {
                state = (t == "." ? 2 : 0)
            } else if (state == 2) {
                if (t == "fs") reject()
                else state = (t == "io" || t == "Io" ? 3 : 0)
            } else if (state == 3) {
                if (t == ".") state = 4
                else reject()
            } else if (state == 4) {
                if (t == "fixedBufferStream") state = 5
                else reject()
            } else {
                if (t == "(") state = 0
                else reject()
            }
        }
        {
            # Zig multiline-string lines start with two backslashes.
            if ($0 ~ /^[[:space:]]*\\\\/) next
            word = ""
            quote = ""
            escaped = 0
            for (i = 1; i <= length($0); i++) {
                c = substr($0, i, 1)
                if (quote != "") {
                    if (escaped) escaped = 0
                    else if (c == "\\") escaped = 1
                    else if (c == quote) quote = ""
                    continue
                }
                if (c ~ /[A-Za-z0-9_]/) { word = word c; continue }
                if (word != "") { token(word); word = "" }
                if (c == "/" && substr($0, i + 1, 1) == "/") break
                if (c == "\"" || c == sprintf("%c", 39)) {
                    quote = c
                    # A string is not a namespace member or a function call.
                    token("string")
                } else if (c !~ /[[:space:]]/) token(c)
            }
            if (word != "") token(word)
        }
        END {
            if (state >= 3) reject()
            exit failed
        }
    ' "./$source" || fail "cannot certify $source against the Zig FFI direct I/O policy"
done
echo "Zig FFI lexical policy: checked ${#selected[@]} source files"
