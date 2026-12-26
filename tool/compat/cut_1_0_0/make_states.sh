#!/usr/bin/env bash
# Makes the stores a cut of 1.0.0 leaves, with the released 1.0.0 package, and
# prints what 1.0.0 itself reads from each.
#
# usage: tool/compat/cut_1_0_0/make_states.sh <new folder>
#
# test/fixtures/cut_1_0_0 holds the bucket folder of each state. DART names the
# SDK's dart, `dart` when unset.
set -euo pipefail

[ "$#" -eq 1 ] || { echo "usage: make_states.sh <new folder>" >&2; exit 2; }
[ ! -e "$1" ] || { echo "make_states.sh: $1 exists" >&2; exit 2; }
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/../../.." && pwd)"
dart="${DART:-dart}"
mkdir -p "$1/app/bin/api_1" "$1/app/bin/core" "$1/stores"
out="$(cd "$1" && pwd)"

cp "$here/states.dart.in" "$out/app/bin/states.dart"
cp "$here/transfers.dart.in" "$out/app/bin/transfers.dart"
cp "$here/../api_1/encryptor.dart.in" "$out/app/bin/api_1/encryptor.dart"
cp "$here/../core/test_encryptor.dart" "$out/app/bin/core/"
cat > "$out/app/pubspec.yaml" <<'YAML'
name: cut_1_0_0
publish_to: none
environment:
  sdk: ">=3.13.3 <4.0.0"
dependencies:
  cellar: 1.0.0
YAML
cd "$out/app"
"$dart" pub get --offline >/dev/null 2>&1 || "$dart" pub get >/dev/null
"$dart" compile exe bin/states.dart -o states >/dev/null

stores="$out/stores"
reads() { cp -R "$stores/$1" "$out/read_$1"; echo "$1: 1.0.0 $(./states "$out/read_$1" read)"; }

for act in write writeStream; do
  for how in kill full; do
    ./states "$stores/$act-$how" "$act" "$how"
    reads "$act-$how"
  done
done
./states "$stores/stale" plainFirst
./states "$stores/stale" write kill
reads stale
./states "$stores/rev" write
./states "$stores/rev" plainNow kill
reads rev
# A write cut inside the metadata file, then a look: 1.0.0 deletes the file.
./states "$stores/looked" write
printf '{"contentType":nu' > "$stores/looked/p/app/main/secret.meta.json"
./states "$stores/looked" read
reads looked
./states "$stores/whole" whole
./states "$stores/headerAlone" headerAlone
# Objects of four chunks. The tests cut them; this prints what 1.0.0 reads when
# the last two chunks are gone.
./states "$stores/chunks" chunks
cp -R "$stores/chunks" "$out/read_chunks"
for key in buffered streamed; do
  head -c 168 "$stores/chunks/p/app/main/$key" > "$out/read_chunks/p/app/main/$key"
done
./states "$out/read_chunks" readChunks | sed 's/^/chunks, cut to two: 1.0.0 /'
./states "$stores/copiedOver" copiedOver
./states "$stores/longName" longName
# A materialize killed between the decrypted file and its metadata file.
./states "$stores/decryptedTemp" decryptedTemp kill
# A streamed write of no bytes, cut between its two metadata commits.
for act in emptyStream emptyStreamHeaderAlone; do
  ./states "$stores/$act" "$act" killSecond
  reads "$act"
done
# Encrypted objects copied and moved into a partition that stores them plain:
# the state is the partition `other`.
for act in transferDefaultOff transferNoLayer transferChunked; do
  ./states "$stores/$act" "$act"
done
# An encrypted object that 1.0.0 writes into a store of today's code.
(cd "$repo" && "$dart" run tool/compat/cut_1_0_0/new_store.dart "$stores/later")
./states "$stores/later" write
reads later
