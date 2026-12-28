#!/usr/bin/env bash
# Offline test of disk_free.sh: this machine's own line has both numbers; a
# file system whose name holds a space is read right; a df that fails, and one
# that says nothing, give "unknown" and exit 0.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
dir="$(mktemp -d)"
trap 'rm -rf "$dir"' EXIT

expect() { # what, pattern, line
  if ! printf '%s\n' "$3" | grep -E "$2" > /dev/null; then
    echo "FAIL: $1: $3" >&2
    exit 1
  fi
}

fake_df() { # the body of the program
  printf '#!/bin/sh\n%s\n' "$1" > "$dir/df"
  chmod +x "$dir/df"
}

out="$(bash "$here/disk_free.sh" "at the start")"
expect "this machine" '^disk at the start: temp [0-9]+ MB free on /.*, home [0-9]+ MB free on /' "$out"
[ "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" = 1 ] || { echo "FAIL: more than one line: $out" >&2; exit 1; }
if [ "$(uname -s)" = Darwin ]; then
  expect "the swap of a Mac" 'swap used [0-9.]+M$' "$out"
fi

fake_df 'echo "Filesystem 1024-blocks Used Available Capacity Mounted on"
echo "C:/Program Files/Git 1000000 200000 819200 20% /"'
expect "a name with a space" 'temp 800 MB free on /, home 800 MB free on /' \
  "$(PATH="$dir:$PATH" bash "$here/disk_free.sh" "at the end")"

fake_df 'exit 1'
expect "a df that fails" 'temp unknown, home unknown' \
  "$(PATH="$dir:$PATH" bash "$here/disk_free.sh" "at the end")"

fake_df 'exit 0'
expect "a df that says nothing" 'temp unknown, home unknown' \
  "$(PATH="$dir:$PATH" bash "$here/disk_free.sh" "at the end")"

echo "disk_free_test: PASS"
