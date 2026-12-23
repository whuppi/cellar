#!/usr/bin/env bash
# Writes the committed web fixtures of a release tag from that tag's real web code,
# in Chrome (`make compat-web-fixtures`). The release's cellar library is the tag's
# worktree (a path dependency), built with the SDK the tag pins; the driver is
# today's tool/compat/core and the API folder, copied into a temp package with the
# release's adapter made web-safe (no dart:io). Nothing is overwritten: a file that
# already exists makes the run fail, so the committed bytes stay as they were.
#
# usage: tool/compat/web/run_compat_web.sh <tag> <output folder>
#   CELLAR_COMPAT_SCRATCH names a scratch folder; CELLAR_COMPAT_ONLY (optional)
#   names runs as `<stack>/<seed>`, comma separated.
set -euo pipefail

usage() {
  echo "usage: tool/compat/web/run_compat_web.sh <tag> <output folder>" >&2
  exit 2
}

[ "$#" -eq 2 ] || usage
tag="$1"
out="$2"

here="$(cd "$(dirname "$0")" && pwd)"
# The tag's api, from its row of the table (tool/compat/core/fixture_stacks.dart).
api="$(grep -A3 "^  '$tag': CompatTag(" "$here/../core/fixture_stacks.dart" | sed -n 's/.*api: \([0-9]*\),.*/\1/p' | sed -n 1p)"
if [ "$api" != "1" ]; then
  echo "run_compat_web.sh: the web driver builds api 1 only; tag $tag has api ${api:-none}" >&2
  exit 2
fi
repo="$(cd "$here/../../.." && pwd)"
scratch="${CELLAR_COMPAT_SCRATCH:?set CELLAR_COMPAT_SCRATCH to a scratch folder}"
scratch="$(cd "$scratch" && pwd)"
out="$(mkdir -p "$out" && cd "$out" && pwd)"
tmp="$(mktemp -d "$scratch/run-compat-web-XXXXXX")"
worktree_dest="$tmp/tag"
pkg="$tmp/pkg"

cleanup() {
  git -C "$repo" worktree remove --force "$worktree_dest" >/dev/null 2>&1 || true
  git -C "$repo" worktree prune >/dev/null 2>&1 || true
  rm -rf "$tmp"
}
trap cleanup EXIT
trap 'exit 143' TERM
trap 'exit 130' INT

info="$(bash "$here/../tag_worktree.sh" "$tag" "$worktree_dest")"
worktree_path="$(printf '%s\n' "$info" | sed -n '1p')"
sdk_dart="$(printf '%s\n' "$info" | sed -n '2p')"

sdk_constraint="$(sed -n 's/^[[:space:]]*sdk:[[:space:]]*\(.*\)$/\1/p' "$worktree_path/pubspec.yaml" | sed -n 1p)"
if [ -z "$sdk_constraint" ]; then
  echo "tag $tag: its pubspec.yaml names no sdk constraint" >&2
  exit 1
fi

runner="$here/../runner_web"
mkdir -p "$pkg/lib/api" "$pkg/lib/web" "$pkg/test"
cp -R "$here/../core" "$pkg/lib/core"
cp "$here/../web/idb_io.dart" "$pkg/lib/web/idb_io.dart"
# The release's adapter, made web-safe. dart:io is not on the web, and a failure
# of the IndexedDB store is the release's StateError (indexed_db_backend_web.dart),
# so that is what the adapter's file-system branches name here.
sed -e "/^import 'dart:io';\$/d" -e 's/FileSystemException/StateError/g' \
  "$here/../api_1/adapter.dart.in" > "$pkg/lib/api/adapter.dart"
cp "$here/../api_1/encryptor.dart.in" "$pkg/lib/api/encryptor.dart"
cp "$here/../api_1/known_defects.dart" "$pkg/lib/api/known_defects.dart"
cp "$runner/generate_test.dart.in" "$pkg/test/generate_test.dart"
cp "$runner/hybrid_save.dart.in" "$pkg/test/hybrid_save.dart"
sed -e "s|@SDK_CONSTRAINT@|$sdk_constraint|" \
    -e "s|@CELLAR_PATH@|$worktree_path|" \
    "$runner/pubspec.yaml.in" > "$pkg/pubspec.yaml"

cd "$pkg"
if "$sdk_dart" pub get --offline >&2; then
  echo "pub get: offline" >&2
else
  echo "pub get: offline failed, trying online" >&2
  "$sdk_dart" pub get >&2
  echo "pub get: online" >&2
fi

CELLAR_COMPAT_OUT="$out" CELLAR_COMPAT_TAG="$tag" "$sdk_dart" test -p chrome test/generate_test.dart
