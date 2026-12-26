# cellar example

A console tour of ten parts of cellar: storing and listing objects,
streaming and range reads, buckets with lifecycle rules, key-prefix
scoping, the changes stream, encryption, materialized
paths, volumes, a hand-built backend stack and typed errors.
Everything runs on the VM against a throwaway directory that the tour
deletes at the end, so it needs no setup and leaves nothing behind.

The same tour runs in a Flutter app on a phone: see `example_flutter/README.md`.

## Run

The tour uses `cellar_ciphers`, which cellar does not depend on, so it runs from
a small package of its own, `test/example`. `cellar_ciphers` needs Dart 3.13.3
or newer (Flutter 3.47.3).

```bash
cd test/example
fvm dart run bin/tour.dart
```

In an app of your own, add both packages with `dart pub add cellar
cellar_ciphers`, copy `main.dart` into `bin/` and run it. `dart build cli` makes
a program of it. `dart compile exe` leaves out the native library of the cipher,
and the program stops when it opens an encrypted bucket.

## Tests

```bash
# from the package root
make test-example

# or directly
cd test/example && fvm dart test
```

The test runs this exact showcase and pins every output line, so every
claim in the tour is proven on every run.

## What's inside

Ten sections, one per part of the tour:

| Section | Surface | What it covers |
|---|---|---|
| **store** | `write`, `read`, `head`, `list`, `copy`, `deletePrefix` | Content type and metadata, body-free listing, bulk delete by prefix |
| **stream** | `writeStream`, `readStream`, `readRange` | A 64 KiB object written and read as a stream, a four-byte range |
| **buckets** | `BucketConfig`, `Lifecycle`, `clearBucket` | A size-capped cache bucket evicts, a cleared bucket empties, the main bucket stays |
| **scope** | `keyPrefix` | Keys come back scope-relative while the object rests under `user/ada/` |
| **watch** | `Cellar.changes` | `KeyChanged` for a write, `PrefixChanged` for a prefix delete |
| **encrypt** | `CellarEncryption`, `aes256Gcm`, `readRange`, `writeStream` | Four bytes read out of an encrypted megabyte, a download that plays before it has ended, and another key that opens nothing |
| **materialize** | `materialize`, `MaterializedObject.dispose` | A real file path for code that cannot take Dart bytes |
| **volume** | `Cellar.volumes`, `VolumeDirectory` | A space an engine rewrites in place; cellar makes, lists, sizes and deletes it, and no object listing sees it |
| **backend** | `Cellar.withBackends`, `PartStoreBackend` | A hand-built stack under a key prefix |
| **errors** | `ObjectNotFoundError`, `InvalidKeyError` | Typed errors from reads and key validation |

## One file on purpose

The whole tour lives in `main.dart` because pub.dev renders that file as
the package's Example tab; splitting it would hide everything else from
that page.

## The cipher and the key

The encryption section uses `aes256Gcm` of `package:cellar_ciphers`. The first
run downloads its native library. The key is random and is forgotten when the
tour ends. A real app makes its key one time and keeps it where the system
keeps secrets.

## Native only on purpose

The tour writes to a real directory through `Cellar.withBackends` over a
`FileSystemBackend`, which needs `dart:io`, so the example and its test run on
the VM and never in the browser. The same operations run on IndexedDB through the web suite's
batteries.
