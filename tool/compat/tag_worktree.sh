#!/usr/bin/env bash
# Checks out a release tag as a detached git worktree, and names the Dart SDK
# that tag pinned in its .fvmrc. It never fetches: a tag that is not visible
# fails with the fetch command to run. An SDK that is not installed is installed
# with `fvm install`; a missing fvm fails, since this script does not install fvm.
#
# usage: tool/compat/tag_worktree.sh <tag> <dest> [--cleanup]
#   prints the worktree path, then the path of the tag's dart on the last line.
#   --cleanup removes the worktree when the script exits (git worktree remove
#   --force, then git worktree prune); a failed run leaves nothing behind either.
set -euo pipefail

usage() {
  echo "usage: tool/compat/tag_worktree.sh <tag> <dest> [--cleanup]" >&2
  exit 2
}

[ "$#" -ge 2 ] || usage
tag="$1"
dest="$2"
cleanup=0
if [ "${3:-}" = "--cleanup" ]; then cleanup=1; fi

if ! git rev-parse --verify --quiet "refs/tags/$tag" >/dev/null; then
  echo "tag $tag is not visible: run \`git fetch --tags origin\`" >&2
  exit 1
fi

if [ "$cleanup" = "1" ]; then
  trap 'git worktree remove --force "$dest" 2>/dev/null || true; git worktree prune' EXIT
fi

git worktree add --detach "$dest" "$tag" >&2
dest_abs="$(cd "$dest" && pwd)"

fvmrc="$dest_abs/.fvmrc"
if [ ! -f "$fvmrc" ]; then
  echo "tag $tag has no .fvmrc: it pins no SDK" >&2
  exit 1
fi
flutter_version="$(sed -n 's/.*"flutter"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$fvmrc" | sed -n 1p)"
if [ -z "$flutter_version" ]; then
  echo "tag $tag: .fvmrc names no flutter version" >&2
  exit 1
fi

sdk_dart="$HOME/fvm/versions/$flutter_version/bin/dart"
if [ ! -x "$sdk_dart" ]; then
  fvm_cmd=""
  if command -v fvm >/dev/null 2>&1; then
    fvm_cmd="$(command -v fvm)"
  elif [ -x "$HOME/.pub-cache/bin/fvm" ]; then
    fvm_cmd="$HOME/.pub-cache/bin/fvm"
  fi
  if [ -z "$fvm_cmd" ]; then
    echo "the SDK $flutter_version that tag $tag pins is not installed, and fvm is not installed to install it" >&2
    exit 1
  fi
  echo "installing Flutter $flutter_version with $fvm_cmd (the SDK tag $tag pins)" >&2
  # The fvm launcher is a script that runs whichever `dart` the PATH names, so the
  # dart that runs the caller goes first (CELLAR_COMPAT_DART_BIN, set by the VM
  # helper from Platform.resolvedExecutable).
  if [ -n "${CELLAR_COMPAT_DART_BIN:-}" ]; then
    PATH="$CELLAR_COMPAT_DART_BIN:$PATH"
    export PATH
  fi
  if ! "$fvm_cmd" install "$flutter_version" >&2; then
    echo "fvm install $flutter_version failed" >&2
    exit 1
  fi
  if [ ! -x "$sdk_dart" ]; then
    echo "fvm install $flutter_version finished but $sdk_dart is not there" >&2
    exit 1
  fi
fi

echo "$dest_abs"
echo "$sdk_dart"
