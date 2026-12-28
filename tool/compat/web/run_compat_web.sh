#!/usr/bin/env bash
# Writes the committed web fixtures of a release tag from that tag's real web code,
# in Chrome (`make compat-web-fixtures`). The release's cellar library is the tag's
# worktree (a path dependency), built with the SDK the tag pins; the driver is
# today's tool/compat/core and the api folder of the tag's api, copied into a temp
# package with the release's adapter made web-safe (no dart:io) where it needs it.
# A run whose two files are there is skipped before the browser starts; a half pair
# fails. With VERIFY=1 every named run is compared with its committed record and
# nothing is written.
#
# usage: tool/compat/web/run_compat_web.sh <tag> <output folder>
#   CELLAR_COMPAT_SCRATCH names a scratch folder; CELLAR_COMPAT_ONLY (optional)
#   names runs as `<stack>/<seed>`, comma separated; VERIFY=1 verifies instead.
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
case "$api" in
  1|2) ;;
  *)
    echo "run_compat_web.sh: tag $tag has no api the web driver builds (1 or 2): ${api:-none}" >&2
    exit 2
    ;;
esac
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

# The runs of the tag, and which of them still have to be written or verified.
verify="${VERIFY:-0}"
pending=""
runs="$("$sdk_dart" "$here/web_runs.dart" "$tag")"
while IFS= read -r run; do
  [ -n "$run" ] || continue
  if [ -n "${CELLAR_COMPAT_ONLY:-}" ]; then
    case ",$CELLAR_COMPAT_ONLY," in
      *",$run,"*) ;;
      *) continue ;;
    esac
  fi
  base="$out/${run%/*}/seed_${run#*/}"
  have_gz=0
  have_json=0
  [ -f "$base.idb.json.gz" ] && have_gz=1
  [ -f "$base.json" ] && have_json=1
  if [ "$have_gz" != "$have_json" ]; then
    echo "$tag $run: one of the pair is there; the pair is both files or neither" >&2
    exit 1
  fi
  if [ "$verify" = "1" ]; then
    if [ "$have_gz" = 0 ]; then
      echo "$tag $run: VERIFY=1 and no pair to verify" >&2
      exit 1
    fi
  elif [ "$have_gz" = 1 ]; then
    echo "$tag $run: already there, skipped" >&2
    continue
  fi
  pending="${pending:+$pending,}$run"
done <<< "$runs"

if [ -z "$pending" ]; then
  echo "$tag: every run is there, nothing to write" >&2
  exit 0  # passes: each run was looked at above, and one with half its files failed
fi

sdk_constraint="$(sed -n 's/^[[:space:]]*sdk:[[:space:]]*\(.*\)$/\1/p' "$worktree_path/pubspec.yaml" | sed -n 1p)"
if [ -z "$sdk_constraint" ]; then
  echo "tag $tag: its pubspec.yaml names no sdk constraint" >&2
  exit 1
fi

runner="$here/../runner_web"
mkdir -p "$pkg/lib/api" "$pkg/lib/web" "$pkg/test"
cp -R "$here/../core" "$pkg/lib/core"
cp "$here/../web/idb_io.dart" "$pkg/lib/web/idb_io.dart"
# The release's adapter. For api 1 it is made web-safe: dart:io is not on the web,
# and a failure of the IndexedDB store is the release's StateError
# (indexed_db_backend_web.dart), so that is what the adapter's file-system branches
# name here. Api 2's adapter imports no dart:io.
if [ "$api" = "1" ]; then
  sed -e "/^import 'dart:io';\$/d" -e 's/FileSystemException/StateError/g' \
    "$here/../api_1/adapter.dart.in" > "$pkg/lib/api/adapter.dart"
  cp "$here/../api_1/encryptor.dart.in" "$pkg/lib/api/encryptor.dart"
else
  cp "$here/../api_2/adapter.dart" "$pkg/lib/api/adapter.dart"
  cp "$here/../api_2/encryptor.dart" "$pkg/lib/api/encryptor.dart"
fi
cp "$here/../api_$api/known_defects.dart" "$pkg/lib/api/known_defects.dart"
cp "$runner/open_api_$api.dart.in" "$pkg/lib/api/open.dart"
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

CELLAR_COMPAT_OUT="$out" CELLAR_COMPAT_TAG="$tag" CELLAR_COMPAT_ONLY="$pending" \
  CELLAR_COMPAT_VERIFY="$verify" "$sdk_dart" test -p chrome test/generate_test.dart
