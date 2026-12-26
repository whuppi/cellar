#!/usr/bin/env bash
# Makes the IndexedDB stores of transferred objects (transfers.dart.in) with the
# released 1.0.0 package in headless Chrome, and writes each one's dump:
# test/fixtures/cut_1_0_0/web/<state>.idb.json.
#
# usage: tool/compat/cut_1_0_0/make_web_states.sh <new folder> <output folder>
#
# DART names the SDK's dart, `dart` when unset; CHROME_EXECUTABLE is the test
# runner's.
set -euo pipefail

[ "$#" -eq 2 ] || { echo "usage: make_web_states.sh <new folder> <output folder>" >&2; exit 2; }
[ ! -e "$1" ] || { echo "make_web_states.sh: $1 exists" >&2; exit 2; }
here="$(cd "$(dirname "$0")" && pwd)"
dart="${DART:-dart}"
mkdir -p "$1/lib/api_1" "$1/lib/core" "$1/lib/web" "$1/test" "$2"
app="$(cd "$1" && pwd)"
out="$(cd "$2" && pwd)"

cp "$here/transfers.dart.in" "$app/lib/transfers.dart"
cp "$here/web_states_test.dart.in" "$app/test/states_test.dart"
cp "$here/../api_1/encryptor.dart.in" "$app/lib/api_1/encryptor.dart"
cp "$here/../core/test_encryptor.dart" "$here/../core/idb_dump.dart" "$app/lib/core/"
cp "$here/../web/idb_io.dart" "$app/lib/web/"
cat > "$app/pubspec.yaml" <<'YAML'
name: cut_1_0_0
publish_to: none
environment:
  sdk: ">=3.13.3 <4.0.0"
dependencies:
  cellar: 1.0.0
  web: ^1.1.0
dev_dependencies:
  test: ^1.33.0
YAML
cd "$app"
"$dart" pub get --offline >/dev/null 2>&1 || "$dart" pub get >/dev/null
"$dart" test -p chrome test/states_test.dart > run.log 2>&1 || { cat run.log >&2; exit 1; }
sed -n 's/^DUMP //p' run.log | while read -r state dump; do
  printf '%s' "$dump" | base64 -d > "$out/$state.idb.json"
  echo "$state: $(wc -c < "$out/$state.idb.json") bytes"
done
grep '1.0.0 reads' run.log
