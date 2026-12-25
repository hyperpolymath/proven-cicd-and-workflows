#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# proven-install-idris2.sh VERSION
#
# Bootstrap Idris2 from source at the commit pinned for VERSION and put it on
# the job's PATH. A version with no pinned commit is refused: a tag can move.
# Installs under PROVEN_IDRIS2_PREFIX (default $HOME/.idris2). A compiler
# already there that reports the same version is kept. Exit status: 0 the
# pinned compiler is usable, 1 the build or its check failed, 2 could not run.
set -euo pipefail
die() { local rc=$1 msg=$2; echo "::error::proven-install-idris2: $msg" >&2; exit "$rc"; }

[[ $# -eq 1 && -n $1 ]] || die 2 "usage: proven-install-idris2.sh VERSION"
version=$1
case $version in
  0.8.0) sha=15a3e4e70843f7a34100f6470c04b791330788df ;;  # idris-lang/Idris2 refs/tags/v0.8.0
  *) die 2 "no pinned commit for Idris2 '$version'; add its full SHA to this script" ;;
esac
prefix=${PROVEN_IDRIS2_PREFIX:-${HOME:?HOME is not set}/.idris2}
[[ $prefix == /* ]] || die 2 "PROVEN_IDRIS2_PREFIX must be an absolute path, got '$prefix'"
want="Idris 2, version $version"
# An inherited IDRIS2_PREFIX would point the build and the compiler at another installation.
unset IDRIS2_PREFIX

reports_pin() { [[ -x $prefix/bin/idris2 ]] && [[ $("$prefix/bin/idris2" --version 2>/dev/null) == "$want" ]]; }

if reports_pin; then
  echo "proven-install-idris2: $want is already installed in $prefix"
else
  if ! command -v chezscheme >/dev/null || ! printf '#include <gmp.h>\n' | cc -x c -fsyntax-only - 2>/dev/null; then
    command -v apt-get >/dev/null || die 2 "chezscheme and gmp.h are needed and there is no apt-get to install them"
    sudo=(); [[ $(id -u) -eq 0 ]] || sudo=(sudo)
    "${sudo[@]}" apt-get update
    "${sudo[@]}" env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      chezscheme libgmp-dev git make gcc ca-certificates
  fi
  dir=$(mktemp -d)
  trap 'rm -rf "$dir"' EXIT
  git -C "$dir" init -q
  git -C "$dir" remote add origin https://github.com/idris-lang/Idris2.git
  git -C "$dir" fetch -q --depth=1 origin "$sha"
  git -C "$dir" checkout --detach -q FETCH_HEAD
  [[ $(git -C "$dir" rev-parse HEAD) == "$sha" ]] || die 1 "checked-out commit is not $sha"
  # VERSION_TAG= : without the tag ref the Makefile would append the commit to the version string.
  make -C "$dir" bootstrap SCHEME=chezscheme PREFIX="$prefix" VERSION_TAG=
  make -C "$dir" install PREFIX="$prefix" VERSION_TAG=
  reports_pin || die 1 "$prefix/bin/idris2 does not report '$want' after the build"
fi

if [[ -n ${GITHUB_PATH:-} ]]; then echo "$prefix/bin" >> "$GITHUB_PATH"; fi
"$prefix/bin/idris2" --version
