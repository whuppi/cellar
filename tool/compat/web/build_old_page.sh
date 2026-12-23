#!/usr/bin/env bash
# Compiles a release's own page of cellar to JavaScript (dart2js), for the
# cross-version web suite (`make test-cross-version`). The page is the tag's
# cellar library as a path dependency, built with the SDK the tag pins
# (tool/compat/tag_worktree.sh). Its source is old_page_main.dart.in beside
# this script. The output is written again on every run: it is a result under
# test-results/, never a committed fixture.
#
# usage: tool/compat/web/build_old_page.sh <tag> <output .js>
#   CELLAR_COMPAT_SCRATCH names a scratch folder for the worktree and the package.
set -euo pipefail

usage() {
  echo "usage: tool/compat/web/build_old_page.sh <tag> <output .js>" >&2
  exit 2
}

[ "$#" -eq 2 ] || usage
tag="$1"
out_arg="$2"

here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/../../.." && pwd)"
scratch="${CELLAR_COMPAT_SCRATCH:?set CELLAR_COMPAT_SCRATCH to a scratch folder}"
scratch="$(cd "$scratch" && pwd)"
out_dir="$(mkdir -p "$(dirname "$out_arg")" && cd "$(dirname "$out_arg")" && pwd)"
out="$out_dir/$(basename "$out_arg")"
tmp="$(mktemp -d "$scratch/old-page-XXXXXX")"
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

mkdir -p "$pkg/lib"
cp "$here/old_page_main.dart.in" "$pkg/lib/old_page.dart"
sed -e "s|@SDK_CONSTRAINT@|$sdk_constraint|" \
    -e "s|@CELLAR_PATH@|$worktree_path|" \
    "$here/old_page_pubspec.yaml.in" > "$pkg/pubspec.yaml"

cd "$pkg"
echo "build old page: $tag, pub get" >&2
if "$sdk_dart" pub get --offline >&2; then
  echo "pub get: offline" >&2
else
  echo "pub get: offline failed, trying online" >&2
  "$sdk_dart" pub get >&2
  echo "pub get: online" >&2
fi

echo "build old page: $tag, dart2js to $out" >&2
rm -f "$out"
"$sdk_dart" compile js -O1 -o "$out" lib/old_page.dart >&2
echo "build old page: wrote $out" >&2
