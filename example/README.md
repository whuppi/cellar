# cellar example

A console tour of ten parts of cellar: storing and listing objects,
streaming and range reads, buckets with lifecycle rules, key-prefix
scoping, the changes stream, bring-your-own encryption, materialized
paths, volumes, a hand-built backend stack and typed errors.
Everything runs on the VM against a throwaway directory that the tour
deletes at the end, so it needs no setup and leaves nothing behind.

The same tour runs in a Flutter app on a phone: see `example_flutter/README.md`.

## Run

```bash
# from the package root
fvm dart run example/main.dart
```

## Tests

```bash
# from the package root
make test-example

# or directly
fvm dart test test/runners/example_runner_test.dart
```

The test runs this exact showcase and pins every output line, so every
claim in the tour is proven on every run. It also runs as part of
`make test-unit`, since it is a `*_test.dart` entry point.

## What's inside

Ten sections, one per part of the tour:

| Section | Surface | What it covers |
|---|---|---|
| **store** | `write`, `read`, `head`, `list`, `copy`, `deletePrefix` | Content type and metadata, body-free listing, bulk delete by prefix |
| **stream** | `writeStream`, `readStream`, `readRange` | A 64 KiB object written and read in chunks, a four-byte range |
| **buckets** | `BucketConfig`, `Lifecycle`, `clearBucket` | A size-capped cache bucket evicts, a cleared bucket empties, the main bucket stays |
| **scope** | `keyPrefix` | Keys come back scope-relative while the object rests under `user/ada/` |
| **watch** | `Cellar.changes` | `KeyChanged` for a write, `PrefixChanged` for a prefix delete |
| **encrypt** | `CellarEncryption`, `ObjectEncryptor`, `EncryptionKeyResolver` | A toy cipher behind both seams: reads decrypt, bytes at rest are ciphertext, `encrypt: false` stays plain |
| **materialize** | `materialize`, `MaterializedObject.dispose` | A real file path for code that cannot take Dart bytes |
| **volume** | `Cellar.volumes`, `VolumeDirectory` | A space an engine rewrites in place; cellar makes, lists, sizes and deletes it, and no object listing sees it |
| **backend** | `Cellar.withBackends`, `ChunkedBackend`, `FileSystemBackend` | A hand-built stack under a key prefix |
| **errors** | `ObjectNotFoundError`, `InvalidKeyError` | Typed errors from reads and key validation |

## One file on purpose

The whole tour lives in `main.dart` because pub.dev renders that file as
the package's Example tab; splitting it would hide everything else from
that page.

## The cipher is a toy

The encryption section uses an XOR cipher with a checksum per chunk, only
to show the two seams. It is not secure. Real code implements
`ObjectEncryptor` over libsodium, Web Crypto or another vetted library.

## Native only on purpose

The tour writes to a real directory through `Cellar.withBackends` over a
`FileSystemBackend`, which needs `dart:io`, so the example and its test run on
the VM and never in the browser. The same operations run on IndexedDB through the web suite's
batteries.
