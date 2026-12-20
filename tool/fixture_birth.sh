#!/usr/bin/env bash
# Wall 8: fixture birth is a release gate that runs AFTER publishing, not a
# unit test.
#
# It pulls the published package of <release> from pub.dev, so run it after
# the release is on pub.dev. At a release that adds a fixture (a
# test/fixtures/stores/<owner>/format_<N>/at_<release>/ folder), it builds
# the fixture again from that package and compares the hashes of the files
# it produces with the files committed in the fixture folder. A fixture
# folder born at the release therefore carries a `birth.dart` builder that
# takes an output directory and writes the store through the published
# package; the script runs it in a temporary package pinned to `cellar:
# <release>`. If it fails, retract the published version within seven days
# of publication (docs/UPDATING.md).
#
# FIXTURE_BIRTH_VERSION overrides the release (otherwise the newest top
# changelog heading). When no fixture folder is born at that release the gate
# passes and says so.
set -euo pipefail

here="$(cd "$(dirname "$0")/.." && pwd)"
if [ -n "${DART:-}" ]; then
  read -r -a dart <<< "$DART"
else
  dart=(dart)
fi

changelog_top() {
  local file="$1"
  [ -f "$here/$file" ] || return 0
  awk '/^## /{print substr($0, 4); exit}' "$here/$file"
}

version_ge() {
  local a="$1" b="$2"
  local am an ap bm bn bp
  IFS=. read -r am an ap _ <<EOF
$a
EOF
  IFS=. read -r bm bn bp _ <<EOF
$b
EOF
  [ "$am" -gt "$bm" ] && return 0
  [ "$am" -lt "$bm" ] && return 1
  [ "$an" -gt "$bn" ] && return 0
  [ "$an" -lt "$bn" ] && return 1
  [ "$ap" -ge "$bp" ]
}

top_version() {
  local pre stable base_pre base_stable
  pre="$(changelog_top CHANGELOG.pre.md)"
  stable="$(changelog_top CHANGELOG.md)"
  if [ -n "$pre" ] && [ -n "$stable" ]; then
    base_pre="${pre%%-*}"
    base_stable="${stable%%-*}"
    if version_ge "$base_stable" "$base_pre"; then
      printf '%s\n' "$stable"
    else
      printf '%s\n' "$pre"
    fi
    return 0
  fi
  [ -n "$stable" ] && printf '%s\n' "$stable" && return 0
  [ -n "$pre" ] && printf '%s\n' "$pre" && return 0
  return 1
}

version="${FIXTURE_BIRTH_VERSION:-}"
if [ -z "$version" ]; then
  version="$(top_version)" || {
    echo "fixture birth: no release version in the changelog" >&2
    exit 1
  }
fi

folders=()
while IFS= read -r folder; do
  [ -n "$folder" ] && folders+=("$folder")
done < <(find "$here/test/fixtures/stores" -type d -path "*/format_*/at_$version" | sort)

if [ "${#folders[@]}" -eq 0 ]; then
  echo "fixture birth: no fixture born at $version; nothing to rebuild"
  exit 0
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

for folder in "${folders[@]}"; do
  rel="${folder#"$here"/}"
  builder="$folder/birth.dart"
  if [ ! -f "$builder" ]; then
    echo "fixture birth: $rel is born at $version but has no birth.dart builder" >&2
    exit 1
  fi
  echo "── fixture birth: rebuilding $rel from cellar $version"
  pkg="$work/pkg"
  rm -rf "$pkg"
  mkdir -p "$pkg/bin"
  cat > "$pkg/pubspec.yaml" <<EOF
name: fixture_birth
publish_to: none
environment:
  sdk: ">=3.13.0 <4.0.0"
dependencies:
  cellar: $version
EOF
  cp "$builder" "$pkg/bin/birth.dart"
  (cd "$pkg" && "${dart[@]}" pub get >/dev/null)
  out="$work/out"
  rm -rf "$out"
  mkdir -p "$out"
  (cd "$pkg" && "${dart[@]}" run bin/birth.dart "$out")

  actual="$work/actual.sha"
  expected="$work/expected.sha"
  (cd "$out" && find . -type f | LC_ALL=C sort | while IFS= read -r f; do
    printf '%s  %s\n' "$(shasum -a 256 < "$f" | awk '{print $1}')" "${f#./}"
  done) > "$actual"
  if [ ! -s "$actual" ]; then
    echo "fixture birth: $rel builder wrote no files" >&2
    exit 1
  fi
  (cd "$folder" && find . -type f \
    ! -name 'fixture.dart' ! -name 'sha256.dart' ! -name 'birth.dart' \
    | LC_ALL=C sort | while IFS= read -r f; do
      printf '%s  %s\n' "$(shasum -a 256 < "$f" | awk '{print $1}')" "${f#./}"
    done) > "$expected"
  if ! diff -u "$expected" "$actual" > "$work/diff"; then
    echo "fixture birth: $rel differs from the published package $version:" >&2
    cat "$work/diff" >&2
    exit 1
  fi
  echo "  $rel: $(wc -l < "$actual" | tr -d ' ') files match"
done
echo "✓ fixture birth at $version matches the published package"
