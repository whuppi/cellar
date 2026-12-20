#!/usr/bin/env bash
# The downgrade laws against cellar 1.0.0 from pub.dev (tool/downgrade_driver.dart
# over test/downgrade_100):
# - native: the 1.0.0 downgrade law, as measured: list('') and listKeys('')
#   name `.cellar/` entries too; by-key reads, writes, replaces and deletes
#   work; a lifecycle limit above the total evicts nothing; a tight limit
#   refuses every `.cellar/` delete with InvalidKeyError and evicts only
#   objects; `.cellar/` and volumes are unchanged; 2.0.0 reopens;
# - web (Chrome): 1.0.0's first use of a 2.0.0 store throws its StateError
#   and the store is unchanged.
#
# The 2.x downgrade law uses this package shape pinned to the previous
# release from 2.0.1 on.
# Needs the pub registry for cellar 1.0.0 and Chrome for the web law.
set -euo pipefail

here="$(cd "$(dirname "$0")/.." && pwd)"
if [ -n "${DART:-}" ]; then
  read -r -a dart <<< "$DART"
else
  dart=(dart)
fi
pkg="$here/test/downgrade_100"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

echo "── downgrade law against cellar 1.0.0 (test/downgrade_100, native)"
(cd "$pkg" && "${dart[@]}" pub get >/dev/null)
"${dart[@]}" run "$here/tool/downgrade_driver.dart" "$pkg" "$work" -- "${dart[@]}"
echo "── downgrade law against cellar 1.0.0 (test/downgrade_100, Chrome)"
(cd "$pkg" && "${dart[@]}" test -p chrome test/web_test.dart)
