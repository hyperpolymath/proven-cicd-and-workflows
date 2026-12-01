#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# Distinguish untracked implementation debt from prose, templates, generated
# metadata, and issue-linked work. Proof circumventions remain a separate,
# stricter check over proof languages only.
set -uo pipefail
fail=0

readonly allow_file='.cicd-hygiene-allow'
allow_args=()
if [[ -f "$allow_file" ]]; then
  echo "Using allowlist $allow_file:"
  while IFS= read -r pat || [[ -n "$pat" ]]; do
    case "$pat" in
      ''|'#'*) continue ;;
      *)
        echo "  exclude: $pat"
        allow_args+=(":(exclude)$pat")
        ;;
    esac
  done < "$allow_file"
fi

# The horizon is deliberately explicit. These are implementation-language
# files, wherever they occur in the tree. Documentation, workflows,
# machine-readable templates, packaging recipes, and container templates are
# not silently relabelled as application source.
exclude_paths=(
  ':(exclude).github/**' ':(exclude).githooks/**'
  ':(exclude).machine_readable/**' ':(exclude)docs/**'
  ':(exclude)packaging/**' ':(exclude)container/**'
  ":(exclude)$allow_file"
)

source_paths=(
  '*.adb' '*.ads' '*.affine' '*.agda' '*.bash' '*.c' '*.cc' '*.clj' '*.cljs'
  '*.cjs' '*.cpp' '*.cr' '*.cts' '*.cxx' '*.eph' '*.erl' '*.ex' '*.exs'
  '*.fish' '*.fs'
  '*.fsx' '*.gleam' '*.go' '*.h' '*.hh' '*.hpp' '*.hs' '*.idr' '*.java'
  '*.js' '*.jsx' '*.kt' '*.kts' '*.lean' '*.lhs' '*.lua' '*.m' '*.mjs'
  '*.ml' '*.mli' '*.mm' '*.mts' '*.nu'
  '*.php' '*.pl' '*.pm' '*.py' '*.r' '*.rb' '*.res' '*.resi' '*.roc' '*.rs'
  '*.scala' '*.sh' '*.sol' '*.sql' '*.swift' '*.thy' '*.ts' '*.tsx' '*.v'
  '*.vala' '*.vapi' '*.zig'
  "${exclude_paths[@]}"
)

echo 'Scanning implementation source for untracked debt markers...'
debt="$({ git grep --untracked -n -E -w 'TODO|FIXME|XXX|HACK|STUB' -- \
  "${source_paths[@]}" "${allow_args[@]+"${allow_args[@]}"}" || true; } \
  | perl -ne '
    # A heredoc delimiter (<<'WORD' ... WORD) is a quoting device, not
    # debt. Strip openers; treat a bare marker line as a terminator only in
    # shell files, where it cannot be a comment (a bare TODO in a block
    # comment of another language is still a real marker).
    next unless /^(.*?):[0-9]+:(.*)$/s;
    ($f, $t) = ($1, $2);
    $t =~ s/<<-?\s*[\x27"\\]?(?:TODO|FIXME|XXX|HACK|STUB)[\x27"]?//g;
    next if $f =~ m{\.(?:sh|bash)$} && $t =~ /^\s*(?:TODO|FIXME|XXX|HACK|STUB)\s*$/;
    print if $t =~ /\b(?:TODO|FIXME|XXX|HACK|STUB)\b(?!\(#[0-9]+\))/;
  ')"
if [[ -n "$debt" ]]; then
  echo '::error::Untracked debt markers found in implementation source:' >&2
  printf '%s\n' "$debt"
  echo '::error::Resolve the debt or link it as MARKER(#issue).' >&2
  fail=1
else
  echo '  none.'
fi

echo 'Scanning proof code for undeclared circumventions...'
# The default policy scan covers proof languages with single-line comments.
# Coq has nested block comments and the proof-closing keyword Admitted.;
# a line grep without comment masking both misses the latter and produces
# false positives on quoted or commented specimens. Delegate Coq to the
# source-owned, fully tested lexical scanner below.
circ="$({ git grep --untracked -n -E -w 'sorry|believe_me|admit|postulate|assert_total' -- \
  '*.idr' '*.lean' '*.agda' '*.thy' \
  "${exclude_paths[@]}" \
  "${allow_args[@]+"${allow_args[@]}"}" || true; } \
  | grep -vE ':[0-9]+:[[:space:]]*(\|\|\||--|//|\(\*)' || true)"

hygiene_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
scanner="$hygiene_dir/scan-coq.pl"
classifier="$hygiene_dir/classify-v-source.sh"
if [[ ! -r "$scanner" || ! -r "$classifier" ]]; then
  echo "::error::NOT_RUN: Coq language classifier or scanner missing" >&2
  fail=1
else
  while IFS= read -r -d '' file; do
    if [[ ! -f "$file" ]]; then
      # A sparse-checkout checkout can list index entries omitted from the
      # working tree. Those were not scanned by the previous git-grep gate.
      # Skip only positively identified skip-worktree paths, not missing
      # normal source files (which must fail closed).
      if git ls-files -v -- "$file" | grep -q '^S '; then
        echo "NOT_APPLICABLE: $file omitted by sparse checkout"
        continue
      fi
    fi
    result=''
    rc=0
    language="$(bash "$classifier" "$file" 2>&1)" || rc=$?
    if [[ "$rc" -ne 0 ]]; then
      echo "::error::NOT_RUN: cannot classify $file: $language" >&2
      fail=1
      continue
    fi
    if [[ "$language" = verilog ]]; then
      echo "NOT_APPLICABLE: $file is explicitly declared Verilog"
      continue
    fi
    if [[ "$language" != coq ]]; then
      echo "::error::NOT_RUN: unexpected classifier result for $file: $language" >&2
      fail=1
      continue
    fi
    result="$(perl "$scanner" "$file" 2>&1)" || rc=$?
    case "$rc" in
      0) ;;
      1) circ+=$'\n'"$result" ;;
      *) echo "::error::NOT_RUN: Coq scanner failed for $file: $result" >&2; fail=1 ;;
    esac
  done < <(git ls-files --cached --others --exclude-standard -z -- '*.v' \
    "${exclude_paths[@]}" "${allow_args[@]+"${allow_args[@]}"}")
fi

if [[ -n "$circ" ]]; then
  echo '::error::Undeclared proof circumventions found:' >&2
  printf '%s\n' "$circ"
  echo "::error::If sanctioned, isolate the axioms, list the module in $allow_file," >&2
  echo '::error::and enforce the exact count with a trusted-base check.' >&2
  fail=1
else
  echo '  none.'
fi

if [[ "$fail" -eq 1 ]]; then
  echo '::error::Code hygiene gate failed.' >&2
  exit 1
fi
echo 'Hygiene check passed.'
