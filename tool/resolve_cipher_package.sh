#!/usr/bin/env bash
# Resolves a package of this repo that uses cellar_ciphers, for one make target.
#
# usage: DART=<dart> tool/resolve_cipher_package.sh <target> <folder>
#
# cellar itself knows nothing of cellar_ciphers. Until that package is on
# pub.dev it comes from a checkout, through <folder>/pubspec_overrides.yaml,
# which git ignores. Where it cannot be had, one line says that <target> did
# not run, and the exit code is 3. Any other failure to resolve prints pub's
# own message and keeps its exit code. NOT_RUN_LOG names a file that gets the
# line too.
set -euo pipefail

[ "$#" -eq 2 ] || { echo "usage: resolve_cipher_package.sh <target> <folder>" >&2; exit 2; }
read -ra dart <<< "${DART:?resolve_cipher_package: DART must be set, e.g. fvm dart}"

rc=0
out=$(cd "$2" && "${dart[@]}" pub get 2>&1) || rc=$?
[ "$rc" -ne 0 ] || exit 0  # passes: the package resolved, so the target can run
if grep -q "could not find package cellar_ciphers" <<< "$out"; then
  line="NOT RUN: $1: cellar_ciphers is not on pub.dev, and $2/pubspec_overrides.yaml names no checkout of it"
  echo "$line"
  [ -z "${NOT_RUN_LOG:-}" ] || echo "$line" >> "$NOT_RUN_LOG"
  exit 3
fi
printf '%s\n' "$out" >&2
exit "$rc"
