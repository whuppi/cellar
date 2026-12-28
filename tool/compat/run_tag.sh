#!/usr/bin/env bash
# Runs ops [first, first + count) of a seed's sequence on a store that a release
# tag's real code opens, and prints one JSON line: the answers and the final dump.
#
# usage: tool/compat/run_tag.sh <tag> <api> <store folder> <seed> <count> <first> [stack]
#   api: 1 (the tag's own public API; tool/compat/api_1) or 2 (tool/compat/api_2).
#   stack: plain (the default), chunked, chunked64 or encrypted: the stack the store is
#     opened under, as the release's own docs open it. Api 2 writes plain,
#     encrypted and partStore.
#   stack encrypt-check: prints the release encryptor's bytes for the check
#     plaintexts instead of running ops (the folder, seed, count and first are
#     then ignored).
#   stack states: makes the states of runner/bin/states.dart.in, each in a folder
#     of its own under the store folder (seed, count and first are ignored).
#
# The driver is TODAY's: tool/compat/core and the api folder are copied from this
# tree into a temp package, and the tag's worktree supplies only the cellar library
# (a path dependency), built with the SDK the tag's .fvmrc pins. The temp package
# and the worktree are removed on exit. Offline `pub get` is tried first; online
# is the fallback, and the script says which one worked.
set -euo pipefail

usage() {
  echo "usage: tool/compat/run_tag.sh <tag> <api> <store folder> <seed> <count> <first> [stack]" >&2
  exit 2
}

[ "$#" -eq 6 ] || [ "$#" -eq 7 ] || usage
tag="$1"
api="$2"
folder="$3"
seed="$4"
count="$5"
first="$6"
stack="${7:-plain}"

here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/../.." && pwd)"

case "$api" in
  1)
    case "$stack" in
      plain|chunked|chunked64|chunkedEncrypted|encrypted|encrypt-check|states) ;;
      *) echo "run_tag.sh: stack $stack is not defined" >&2; exit 2 ;;
    esac
    adapter_src=adapter.dart.in
    encryptor_src=encryptor.dart.in
    ;;
  2)
    case "$stack" in
      plain|encrypted|partStore) ;;
      *) echo "run_tag.sh: api 2 writes no stack $stack (plain, encrypted, partStore)" >&2; exit 2 ;;
    esac
    adapter_src=adapter.dart
    encryptor_src=encryptor.dart
    ;;
  *) echo "run_tag.sh: api $api is not defined (1 or 2)" >&2; exit 2 ;;
esac

scratch="${CELLAR_COMPAT_SCRATCH:?set CELLAR_COMPAT_SCRATCH to a scratch folder}"
# Absolute: the script changes folder below, and the cleanup runs after that.
scratch="$(cd "$scratch" && pwd)"
tmp="$(mktemp -d "$scratch/run-tag-XXXXXX")"
worktree_dest="$tmp/tag"
pkg="$tmp/pkg"

cleanup() {
  git -C "$repo" worktree remove --force "$worktree_dest" >/dev/null 2>&1 || true
  git -C "$repo" worktree prune >/dev/null 2>&1 || true
  rm -rf "$tmp"
}
# A killed run (a timeout sends TERM) must clean its worktree too, so the next run
# does not find it.
trap cleanup EXIT
trap 'exit 143' TERM
trap 'exit 130' INT

# The worktree and the SDK path the tag pins (tag_worktree.sh prints both).
info="$(bash "$here/tag_worktree.sh" "$tag" "$worktree_dest")"
worktree_path="$(printf '%s\n' "$info" | sed -n '1p')"
sdk_dart="$(printf '%s\n' "$info" | sed -n '2p')"

sdk_constraint="$(sed -n 's/^[[:space:]]*sdk:[[:space:]]*\(.*\)$/\1/p' "$worktree_path/pubspec.yaml" | sed -n 1p)"
if [ -z "$sdk_constraint" ]; then
  echo "tag $tag: its pubspec.yaml names no sdk constraint" >&2
  exit 1
fi

mkdir -p "$pkg/lib/api" "$pkg/bin"
cp -R "$here/core" "$pkg/lib/core"
cp "$here/api_$api/$adapter_src" "$pkg/lib/api/adapter.dart"
cp "$here/api_$api/known_defects.dart" "$pkg/lib/api/known_defects.dart"
cp "$here/api_$api/$encryptor_src" "$pkg/lib/api/encryptor.dart"
for extra in part_folder compat_part_store; do
  if [ -f "$here/api_$api/$extra.dart" ]; then cp "$here/api_$api/$extra.dart" "$pkg/lib/api/$extra.dart"; fi
done
cp "$here/runner/open_api_$api.dart.in" "$pkg/lib/api/open.dart"
cp "$here/runner/bin/run.dart.in" "$pkg/bin/run.dart"
cp "$here/runner/bin/states.dart.in" "$pkg/bin/states.dart"
sed -e "s|@SDK_CONSTRAINT@|$sdk_constraint|" \
    -e "s|@CELLAR_PATH@|$worktree_path|" \
    "$here/runner/pubspec.yaml.in" > "$pkg/pubspec.yaml"

cd "$pkg"
if "$sdk_dart" pub get --offline >&2; then
  echo "pub get: offline" >&2
else
  echo "pub get: offline failed, trying online" >&2
  "$sdk_dart" pub get >&2
  echo "pub get: online" >&2
fi

if [ "$stack" = "states" ]; then
  "$sdk_dart" run bin/states.dart "$folder"
else
  "$sdk_dart" run bin/run.dart "$folder" "$seed" "$count" "$first" "$stack"
fi
