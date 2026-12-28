<!--
═══════════════════════════════════════════════════════════════════════
MIGRATION GUIDE STANDARD — read before editing this file.
═══════════════════════════════════════════════════════════════════════
One guide for every version a user can be on. A user finds their version
in the table at the top and reads the sections it lists, in order. No
user is ever sent to the changelog alone to migrate.

WHEN A SECTION IS ADDED
  Every release whose entry holds a **Breaking:** bullet gets one
  section, written in the same PR as the entry:
    ## From <previous> to <X.Y.Z>
  <previous> is the newest stable release in CHANGELOG.md below X.Y.Z.
  Its changelog entry carries the migration-guide sentence that links
  the section (the changelog standard; tool/check_migration.sh checks
  every breaking entry from 2.0.0 on).
  A release with no Breaking bullet gets no section: the top table says
  so ("a release that is not listed broke nothing").
  A prerelease (X.Y.Z-dev.N) migrates under the X.Y.Z heading it ships
  as; while dev is ahead of prod, the section already exists on dev.

SECTION ORDER
  The top table first, then the chain newest first. When a section is
  added, its row goes into the top table in the same edit, and every row
  below it gains "then each one above" if it lacked it.

SECTION SHAPE
  ## From A to B
  <one or two sentences: what kind of change this release is and who it
   touches>
  <a numbered summary of the ideas that changed, when there are three
   or more, each linking its subsection>
  <the free names the snippets assume, one sentence>
  ### <one subsection per idea or per old call>
  <entries>
  ### Renamed  /  ### Removed   (only when the release has more renames
   or removals than entries can carry; tables, two columns: old | new)

ENTRY SHAPE — every Breaking bullet has at least one entry
  A bold line that starts with the old name in backticks, an em dash,
  then the explanation: what changed and what to write instead. Then:
    Before:   (its own paragraph: a blank line above it)
    a fenced block in the OLD version's code
    After:    (its own paragraph)
    a fenced block in the NEW version's code
  • The first backticked name of each Breaking bullet must appear in
    the section in backticks (tool/check_migration.sh checks it).
  • Before and After are complete statements a user can paste, using
    only the free names the section's intro promises.
  • Behaviour that changes without a compile error is said in words:
    the compiler will not warn.

THE WALL — runs in `make test-guards`
  • tool/check_migration.sh: the newest entry of either changelog with a
    Breaking bullet has its "From <previous> to <X.Y.Z>" section, and
    that section names every Breaking bullet's first backticked name.
    Every ## heading here is a "From X to Y" naming a version a
    changelog holds.

STYLE
  Present tense, second person, plain global English; no history of
  why a change was made (that is the PR), only what to change.
═══════════════════════════════════════════════════════════════════════
-->

# Migrating cellar

| You are on | Read, in this order |
|:---|:---|
| 1.x | [1.0.0 → 2.0.0](#from-100-to-200) |

Each section covers one release that broke something, newest first; a release that is not listed broke nothing. Every entry has a Before and an After.

## From 1.0.0 to 2.0.0

2.0.0 renames the vocabulary to the object store's own words, makes the format of an encrypted object cellar's own, and changes what a failed read or write throws. Your stored data stays readable, except an object whose key names one of cellar's own files ([Keys](#keys)). On the filesystem the first open renames the files whose names hold a capital letter or are special to a system ([Files on disk](#files-on-disk)); on web the first open upgrades the database in place and moves the old objects to the new layout in the background. These ideas changed shape:

1. [Buckets](#buckets): a partition is a bucket, and a stored thing is an object.
2. [Encryptors](#encryptors): your app gives cellar a cipher and a wrapping key, and your old encryptor only reads what 1.0.0 stored. A bucket of an encrypted cellar refuses unencrypted objects unless you say otherwise.
3. [Web write errors](#web-write-errors): a failed web write throws `WriteError`, not `StateError`.
4. [Storage errors](#storage-errors): a failed filesystem operation throws a `StorageError`, not a `FileSystemException`, and a failed web read throws `ReadError`, not `StateError`.
5. [Metadata](#metadata): an encrypted object's metadata no longer holds cellar's own names, `ObjectInfo.encrypted` replaces them, and a write whose metadata name begins `cellar.` throws.
6. [Keys](#keys): a write refuses a key that names one of cellar's own files, and a key that would be both an object and a folder of objects.
7. [Custom backends](#custom-backends): `StorageBackend` has the new members `capabilities`, `listPage` and `walk`, no longer has `list` and `materialize`, and its `delete` and `replaceMetadata` take `ifMatch`.
8. [Lifecycle](#lifecycle): `runLifecycleNow` is `runLifecycle`, and `onEvictionError` is `onLifecycleError`, which gets one value.
9. [Materialized files](#materialized-files): `MaterializedFile.localPath` is `path` of a `MaterializedFile` on native and `uri` on every platform.
10. [Other renames](#other-renames): the stored thing is an object (`FileNotFoundError`, `CorruptedFileError`, `FileEncryptor`), and `updateMetadata`, `totalSize`, `StorageScope.key` and `prefix`, `IndexedDbBackend(dbName:)`, `Cellar.close` and `MaterializedFile.release` have new names.
11. [Part stores, removed names and new errors](#part-stores-removed-names-and-new-errors): the chunk layer is gone in favour of the part-store kit, and `StoreOpenError`, `IncompatibleStoreError`, `ChunkedBackendUpgrade` and the format marks arrive.
12. [Files on disk](#files-on-disk): `aA` and `aa` are two objects on every system, and a file's name on the disk can differ from the key.
13. [Backends and your own folder](#backends-leftovers-and-your-own-folder): `Cellar.atPath` is removed, and each partition is a `FileSystemBackend` you build.

How to migrate: cellar needs Dart 3.13 or newer now (3.11 in 1.0.0), so update the SDK first. Then update the dependency, run `dart analyze`, and fix each error with the entry for its idea below. A name the analyzer cannot find is in [Renamed in 2.0.0](#renamed-in-200) or has an entry of its own.

The snippets assume a `bytes`, a `photoBytes` and a `coverBytes` (each a `Uint8List`), a `roots` (a `StorageRoots`), a `cellar`, a `myEncryptor` and a `myCipher` (a `SealCipher`) of the types in the cellar API, and a `nativeLib` of your own that opens a file by its path. They also assume `wrappingKeyBytes` (a `Uint8List` of 32 random bytes), a `key` (a `String`), a `limit` (an `int`), a `modified` (a `DateTime`), a `myDecrypt` function that decrypts one chunk, a `myResolver` (an `EncryptionKeyResolver`) and a `myNotice` function that takes a `StorageNotice`.

### Buckets

**`PartitionConfig`** — A named category of data is a bucket: `PartitionConfig` is `BucketConfig`, the `partitions:` and `defaultPartition:` arguments of the `Cellar` constructors are `buckets:` and `defaultBucket:`, and the `partition:` argument of every data method is `bucket:`. `defaultPartitionName` is `defaultBucketName`.

Before:
```dart before:partitions
final cellar = Cellar(
  name: 'my_app',
  roots: roots,
  partitions: {
    'main': const PartitionConfig(),
    'image_cache': PartitionConfig(
      lifecycle: Lifecycle.cache(maxBytes: 100 * 1024 * 1024),
    ),
  },
  defaultPartition: 'main',
);
await cellar.write('thumb/abc', bytes, partition: 'image_cache');
```
After:
```dart after:partitions
final cellar = Cellar(
  name: 'my_app',
  roots: roots,
  buckets: {
    'main': const BucketConfig(),
    'image_cache': BucketConfig(
      lifecycle: Lifecycle.cache(maxBytes: 100 * 1024 * 1024),
    ),
  },
  defaultBucket: 'main',
);
await cellar.write('thumb/abc', bytes, bucket: 'image_cache');
```

**`Cellar.copyAcrossPartitions`** and `Cellar.moveAcrossPartitions` — Copying to another bucket is `copy` with `toBucket:`, and moving to another bucket is `move` with `toBucket:`: the source bucket is `bucket:`, as on every other data method, and a `toBucket:` that is null or the same bucket is the copy or move inside one bucket. `wipePartition` is `clearBucket`. `movePartition(fromPartition:, toPartition:)` is `moveBucket(fromBucket:, toBucket:)`, with the same `filter:`.

An encrypted object now stays encrypted in the other bucket, or the call fails before a byte is stored. 1.0.0 stored it unencrypted when the destination had no encryption, or had `encryptByDefault: false`. In 2.0.0 the destination encrypts it again. If the destination has no encryption, the call throws `CapabilityMissingError`; if your app gives no key for the new place, `EncryptionKeyMissingError` → to make a copy that is not encrypted, read the object and write it into a bucket that takes unencrypted objects. A bulk call (`copyPrefix`, `movePrefix`, `moveBucket`) stops at the first object that it cannot carry, and the objects before it are done.

Before:
```dart before:copyAcrossPartitions
await cellar.copyAcrossPartitions(
  fromPartition: 'main',
  fromKey: 'photos/a',
  toPartition: 'image_cache',
  toKey: 'thumb/a',
);
await cellar.wipePartition('image_cache');
await cellar.movePartition(fromPartition: 'main', toPartition: 'image_cache');
```
After:
```dart after:copyAcrossPartitions
await cellar.copy('photos/a', 'thumb/a', bucket: 'main', toBucket: 'image_cache');
await cellar.clearBucket('image_cache');
await cellar.moveBucket(fromBucket: 'main', toBucket: 'image_cache');
```

**`encrypt: true` without encryption** — A write with `encrypt: true` on a cellar without `encryption:`, or on a backend that you use directly, throws `CapabilityMissingError` before a byte is stored. 1.0.0 stored the plain bytes and reported success → pass `encryption:`, or leave `encrypt: true` out. Such an object that 1.0.0 stored is still unencrypted: write it again.

**`fileSize`** — There is no method for the size of one stored thing: read it from `head`.

Before:
```dart before:fileSize
final size = await cellar.fileSize('docs/report');
```
After:
```dart after:fileSize
final size = (await cellar.head('docs/report'))?.size;
```

**`partitionNames`** — The getters that listed or named the categories take the bucket spelling.

Before:
```dart before:partitionNames
final names = cellar.partitionNames;
final fallback = cellar.defaultPartition;
```
After:
```dart after:partitionNames
final names = cellar.bucketNames;
final fallback = cellar.defaultBucket;
```

### Encryptors

In 1.0.0 your `FileEncryptor` made the format of an encrypted object. In 2.0.0 cellar makes it. Your app gives cellar a cipher, the `SealCipher`, and a key of 32 bytes, the `WrappingKey`. Your old encryptor and key resolver have one job left: they read the objects that 1.0.0 encrypted.

**`CellarEncryption(encryptor:)`** — It is gone, and so is `keyResolver:`. Pass a cipher and a wrapping key, and put your two old classes into `encryptorFormat:`. The package [`cellar_ciphers`](https://pub.dev/packages/cellar_ciphers) has the cipher `aes256Gcm`, the `myCipher` of the samples here. The wrapping key is a new key: 32 random bytes that your app makes one time and keeps in the keystore of the system.

Before:
```dart before:cellarEncryption
final cellar = Cellar(
  name: 'my_app',
  roots: roots,
  encryption: CellarEncryption(encryptor: myEncryptor, keyResolver: myResolver),
);
```
After:
```dart after:cellarEncryption
final cellar = Cellar(
  name: 'my_app',
  roots: roots,
  encryption: CellarEncryption.withKey(
    myCipher,
    wrappingKeyBytes,
    encryptorFormat: EncryptorFormat(encryptor: myEncryptor, keyResolver: myResolver),
  ),
);
```

What then happens to your stored objects:

- **An object that 1.0.0 encrypted is read as before**, by your old encryptor. Without `encryptorFormat:` a read of it throws `UnsupportedEncryptionError` with the reason `encryptorNotGiven`.
- **A write, a copy or a move of such an object encrypts it in the new format.** A read does not change it, and neither does a change of its metadata.
- **A bucket now refuses unencrypted objects** unless you say otherwise. The next entry is about that.

**`CellarEncryption(encryptByDefault:)`** — It is gone. Each bucket says it itself, in `BucketConfig(encryptionMode:)`: `encryptByDefault: true` is `EncryptionMode.byDefault`, and `false` is `EncryptionMode.onRequest`. The default is new and stricter than both. It is `EncryptionMode.required`: every write is encrypted, `encrypt: false` throws `ArgumentError`, and a read of an unencrypted object throws `UnencryptedObjectError`. The code compiles unchanged if you never passed `encryptByDefault`, so check this: did your app store an unencrypted object in an encrypted cellar, with `encrypt: false`, or before it had `encryption:`? Then set the mode of that bucket.

Before:
```dart before:encryptByDefault
final cellar = Cellar(
  name: 'my_app',
  roots: roots,
  encryption: CellarEncryption(
    encryptor: myEncryptor,
    keyResolver: myResolver,
    encryptByDefault: false,
  ),
);
```
After:
```dart after:encryptByDefault
final cellar = Cellar(
  name: 'my_app',
  roots: roots,
  buckets: const {
    'default': BucketConfig(encryptionMode: EncryptionMode.onRequest),
  },
  encryption: CellarEncryption.withKey(
    myCipher,
    wrappingKeyBytes,
    encryptorFormat: EncryptorFormat(encryptor: myEncryptor, keyResolver: myResolver),
  ),
);
```

`Cellar.withBackends` takes the modes as `encryptionModes:`, a map from the name of a bucket to its mode. A bucket that is not in it is `required`, and a name that is no bucket throws `ArgumentError`.

**Move everything to the new format.** While a cellar has `encryptorFormat:`, a person who can change your stored files can put an object of the old format under any key, and the read gives back what your old encryptor accepts. So the promise of a `required` bucket holds only after `encryptorFormat:` is gone. This loop encrypts every old object again, and every unencrypted one. Run it while the bucket is `byDefault`:

```dart after:sealEverything
final blocked = <String>[];
await for (final object in cellar.walk('', withInfo: true)) {
  final info = object.info;
  if (info == null) continue; // damaged: head(object.key) says how
  if (info.seal != null) continue; // in the new format already
  try {
    if (info.encrypted) {
      // A copy onto itself encrypts an old object in the new format.
      await cellar.copy(info.key, info.key);
    } else {
      await cellar.writeStream(
        info.key,
        cellar.readStream(info.key),
        contentType: info.contentType,
        metadata: info.metadata,
        ifMatch: info.etag,
      );
    }
  } on KeyConflictError {
    blocked.add(info.key);
  }
}
```

- The loop writes the bytes of each of these objects again. So a large store takes time, and the disk needs room for a second copy of the largest object.
- Each object that is written again starts a new age. In a bucket with `maxAge` it lives longer than it would without the loop.
- `blocked` holds the keys that cannot be converted where they are. Only a store that 1.0.0 kept in chunks can have them: the store of a browser, or one under a `ChunkedBackend`. It could hold both `a` and `a/c`, and 2.0.0 writes neither while the other is there. Move or delete one of the two, and run the loop again.
- For a store of your own without conditions, read what the [README](../README.md#use-more-than-one-wrapping-key) says about other writers.

Then look for what is left. An object that only your old encryptor can read is encrypted and has no `seal`:

```dart after:encryptorFormatLeft
var left = 0;
await for (final object in cellar.walk('', withInfo: true)) {
  final info = object.info;
  // An object with no info is damaged: head(object.key) says how.
  if (info == null || !info.encrypted || info.seal == null) left++;
}
```

Run both loops for each bucket, with a cellar that has no `keyPrefix`, since a cellar with one sees only its own objects. When `left` is 0 for every bucket, take `encryptorFormat:` and the `encryptionMode` away. If a bucket must keep unencrypted objects, count only those with `encrypted` true and no `seal`, and take only `encryptorFormat:` away. A `PreconditionFailedError`, or a `WriteError` that says that the source kept changing, means that your app changed the object during the loop: run the loop again.

**`EncryptionKeyResolver`** — A new object gets its key from a `WrappingKeys`, which is asked with the bucket and the key name. `WrappingKeys.single` has one key for everything and `WrappingKeys.ring` has a current key and older ones. If your resolver chose a key by the key name, implement the interface:

```dart after:wrappingKeys
class UserKeys implements WrappingKeys {
  UserKeys(this.open);

  /// The wrapping key of each user who is signed in, by the user's name.
  final Map<String, WrappingKey> open;

  // 'user/ada/photos/1' belongs to ada.
  WrappingKey? _of(ObjectPlace place) => open[place.key.split('/')[1]];

  @override
  WrappingKey? current(ObjectPlace place) => _of(place);

  @override
  WrappingKey? withId(String id, ObjectPlace place) {
    final key = _of(place);
    return key?.id == id ? key : null;
  }
}
```

`withId` gets an id that is stored beside the object, and another person can have changed it. Answer a key only if it can be used for that place, as the sample does. There is no `clearCache`: cellar asks at every write and every read, and null means that there is no key now.

**`WriteOptions(encryptionKey:)`** — It is gone. The key of an object is chosen by its place, so that a read finds the same one.

**`EncryptedBackend`** — It takes `inner`, `bucket`, `encryption` (a `CellarEncryption`), `mode` and `plaintextStore`, in place of `encryptor`, `keyResolver`, `encryptByDefault` and `decryptCache`.

**`ObjectEncryptor`** — `FileEncryptor` has this name now. cellar calls only the members that decrypt: `isEncrypted`, `parseHeader`, `decryptBytes`, `decryptChunk`, `headerSize` and `chunkMacSize`. Your other members stay as they are, and nothing calls them. Two members changed their signature.

**`ObjectEncryptor.decryptChunk`** — The method takes a required named argument, `isFinalChunk`, which says whether the chunk is the last one of the object. If your chunks have no mark for the last one, ignore it: your objects read as before.

Before:
```dart before:decryptChunk
@override
Future<Uint8List> decryptChunk(
  Uint8List chunkWithMac,
  Object key,
  Uint8List nonce,
  int chunkIndex,
) async {
  return myDecrypt(chunkWithMac, key, nonce, chunkIndex);
}
```
After:
```dart after:decryptChunk
@override
Future<Uint8List> decryptChunk(
  Uint8List chunkWithMac,
  Object key,
  Uint8List nonce,
  int chunkIndex, {
  required bool isFinalChunk,
}) async {
  return myDecrypt(chunkWithMac, key, nonce, chunkIndex);
}
```

**An old object that lost its end.** No encryptor of 1.0.0 could mark the last chunk. So for your old objects, cellar compares the stored length with the size that the header or the metadata names. An object that lost its end throws `CorruptedObjectError` when you read, copy or move it.

**`ObjectEncryptor.parseHeader`** — It returns an `EncryptionHeader` instead of the record that 1.0.0's `parseHeader` returned. The record had five named fields, `chunkSize`, `originalSize`, `nonce`, `headerSize` and `chunkCount`, and `EncryptionHeader` has the same five. An encryptor of your own that declares the record as its return type no longer compiles: change the return type to `EncryptionHeader`, and keep the values. Code that only calls `parseHeader` and reads its fields needs no change.

Bytes that are no header of your encryptor must now throw an `InvalidHeaderError`. 1.0.0 named no error type, so an encryptor could throw any. The compiler does not point at this:

- **A listing** (`list`) did not call `parseHeader` in 1.0.0. Now it does. On the filesystem it calls it for every object that 1.0.0 encrypted, until that object is written again. On web it calls it only when the size in the metadata is missing or does not fit the stored length: 1.0.0 left such an object when the app stopped at the end of a streamed write. An `InvalidHeaderError` keeps the object in the listing. An error that is no `StorageError`, such as the `FormatException` below, ends the listing, so one damaged object hides all the others.
- **`head` and the reads** throw the error of your encryptor as it is, as they did in 1.0.0. `head` calls `parseHeader` for the same objects as a listing does.

Before:
```dart before:parseHeader
@override
({
  int chunkSize,
  int originalSize,
  Uint8List nonce,
  int headerSize,
  int chunkCount,
}) parseHeader(Uint8List headerBytes) {
  if (headerBytes.length < 32) {
    throw const FormatException('not a header of my encryptor');
  }
  final fields = ByteData.sublistView(headerBytes);
  final originalSize = fields.getUint32(8);
  return (
    chunkSize: fields.getUint32(4),
    originalSize: originalSize,
    nonce: Uint8List.sublistView(headerBytes, 16, 32),
    headerSize: 32,
    chunkCount: fields.getUint32(12),
  );
}
```
After:
```dart after:parseHeader
@override
EncryptionHeader parseHeader(Uint8List headerBytes) {
  if (headerBytes.length < 32) {
    // parseHeader does not get the key name, so the error holds a placeholder.
    throw const InvalidHeaderError(
      '(unknown)',
      cause: 'not a header of my encryptor',
    );
  }
  final fields = ByteData.sublistView(headerBytes);
  final originalSize = fields.getUint32(8);
  return EncryptionHeader(
    chunkSize: fields.getUint32(4),
    originalSize: originalSize,
    nonce: Uint8List.sublistView(headerBytes, 16, 32),
    headerSize: 32,
    chunkCount: fields.getUint32(12),
  );
}
```

Empty objects that 1.0.0 stored stay readable. That is true for a header alone, and also for a header with one final chunk, which 1.0.0 stored but could not read.

An old object whose header names a chunk size above `ObjectEncryptor.maxChunkSize`, 64 MiB, throws a `CorruptedObjectError`. cellar never asked your encryptor for more than 256 KiB, so this concerns you only if your encryptor uses a larger size of its own. Read such objects with 1.0.0 and write them with a smaller chunk size before you update.

**New errors** — Each is a `StorageError`, so the `default` of your `switch` covers them:

- `EncryptionKeyRejectedError`: your app gave a wrapping key, and it does not open the object. It is another key, the record was changed, or the object was put there from another place.
- `UnencryptedObjectError`: an unencrypted object is in a `required` bucket.
- `UnsupportedEncryptionError`: `reason` is `encryptorNotGiven` for an object of 1.0.0 without `encryptorFormat:`, `cipherNotGiven` for a cipher that is not in `cipher` or `alsoReads` (`found` is its number), and `laterFormat` for an object that a later cellar wrote.

A write with no key throws `EncryptionKeyMissingError`, as before. A changed chunk throws `ChunkVerificationError`. For an object in the new format, the wrong key no longer does.

### Web write errors

**`WriteError`** — A write, delete, copy or metadata change that fails in the browser throws a `WriteError`, and a `StorageFullError` (a kind of `WriteError`) when the origin's storage is full. When another writer is at work on the key, it is a `WriteBusyError`, also a kind of `WriteError`: nothing was stored, so try again later. In 1.0.0 such a failure was a `StateError` with a message, or was not reported: 1.0.0 answered when the browser accepted the request, and did not wait for the end of the transaction. The code compiles unchanged, so the compiler will not point at it: search for a `StateError` caught around a web write.

Before:
```dart before:writeError
try {
  await cellar.write('photos/a', bytes);
} on StateError catch (e) {
  print('Could not save: ${e.message}');
}
```
After:
```dart after:writeError
try {
  await cellar.write('photos/a', bytes);
} on StorageFullError {
  print('Storage is full. Free some space and try again.');
} on WriteError catch (e) {
  print('Could not save: ${e.cause}');
}
```

**A 1.0.0 tab still open on the upgrade day.** A 1.0.0 tab that has used the store keeps working until it is closed or reloaded, so its user can still read and write there while the new tab waits. The new tab reports `StoreAccess.heldByOlderBuild` after about one second. Its `open()` throws `StoreHeldError` after ten seconds, unless you set `heldStoreWait: null`, and then it waits. When the old tab closes, an `open()` that still waits completes, and `storeAccess` returns to `StoreAccess.free`. After a `StoreHeldError`, call `open()` again. A tab that starts 1.0.0 after that, from a cached page, cannot use the store: each read and write fails with a message such as `The requested version (1) is less than the existing version (2000)`, and nothing in the store changes. Show a notice while the state is `heldByOlderBuild`, and ask the person to close or reload the other tab. [On the web](../README.md#on-the-web) in the README has the code.

### Stopping a streamed write

**`onProgress`** — A throw from the `onProgress` of `Cellar.writeStream` or `WriteOptions` no longer stops the write. In 1.0.0 it did, on the filesystem, on web, over a `ChunkedBackend` and in an encrypted bucket. Now the throw goes to the zone's uncaught-error handler, the write goes on, and the object is stored. The code compiles unchanged, so the compiler will not point at it: search for a `throw` inside an `onProgress`. To stop a write, end its source stream with an error.

Before:
```dart before:onProgress
var cancelled = false;
final source = Stream<List<int>>.fromIterable([bytes]);
try {
  await cellar.writeStream(
    'videos/a',
    source,
    onProgress: (written, _) {
      if (cancelled) throw StateError('cancelled');
    },
  );
} on StateError {
  print('The upload was cancelled.');
}
```
After:
```dart after:onProgress
var cancelled = false;
final source = Stream<List<int>>.fromIterable([bytes]);
Stream<List<int>> untilCancelled() async* {
  await for (final chunk in source) {
    if (cancelled) throw StateError('cancelled');
    yield chunk;
  }
}

try {
  await cellar.writeStream('videos/a', untilCancelled());
} on StateError {
  print('The upload was cancelled.');
}
```
The future of `writeStream` completes with the error that ended the stream, unchanged. Nothing is stored: a new key holds no object, and a key that held one keeps it.

### Storage errors

**`StorageError`** — A failure of the store now throws one of the `StorageError` types, on every platform. In 1.0.0 a failed filesystem operation (a full disk, a refused permission, a failed flush, a read error) surfaced as the `FileSystemException` that `dart:io` threw, and a failed web read as a `StateError`. Now a failed write, delete, copy or metadata change throws `WriteError` (`StorageFullError` when the disk is full or over its quota, `WriteBusyError` when another writer is at work on the key and another try can succeed), and a failed read, `head`, `exists` or `list` throws `ReadError`. `materialize` throws `ReadError` when it cannot read the object, and `WriteError` when it cannot write a private or a decrypted copy. On web, a Blob URL that cannot be read later fails in the code that opens the URL, where cellar cannot see it. The original exception is in `cause`. A missing key throws `ObjectNotFoundError`, which was `FileNotFoundError` in 1.0.0, and copying a missing key on the filesystem now throws it too, naming the source key. The code compiles unchanged, so the compiler will not point at it: search for a `FileSystemException` or a `StateError` caught around a cellar call.

Before:
```dart before:storageError
try {
  await cellar.write('photos/a', bytes);
} on FileSystemException catch (e) {
  print('Could not save: ${e.osError?.message}');
}
try {
  await cellar.read('photos/a');
} on StateError catch (e) {
  print('Could not read: ${e.message}');
}
```
After:
```dart after:storageError
try {
  await cellar.write('photos/a', bytes);
} on StorageFullError {
  print('Storage is full. Free some space and try again.');
} on WriteError catch (e) {
  print('Could not save: ${e.cause}');
}
try {
  await cellar.read('photos/a');
} on ObjectNotFoundError {
  print('No such object.');
} on ReadError catch (e) {
  print('Could not read: ${e.cause}');
}
```

`StorageError` is no longer sealed, so a `switch` over it must end with a `default` branch, or it no longer compiles. The new `ReadError`, `StoreOpenError`, `StoreHeldError`, `IncompatibleStoreError`, `KeyConflictError`, `PreconditionFailedError`, `VolumeInUseError`, `LifecycleStopTimeoutError` and `KeyTooLongError` types are the reason to add it:

For example, a `switch` that names `ObjectNotFoundError`, `ReadError` and `WriteError` (which also covers `StorageFullError` and `WriteBusyError`) ends with a `_` branch for every other `StorageError`.

A `StateError` that reports using a closed cellar, and an `ArgumentError` for a wrong argument, are programmer errors and are still thrown as they were.

### Metadata

**`ObjectInfo`** — `ObjectInfo.metadata` holds exactly what you wrote. In 1.0.0 an encrypted object's metadata also held cellar's own `encrypted` and `originalSize`; they are gone from it, and `ObjectInfo.encrypted` says whether the object is stored encrypted. `size` was already the plain size of an encrypted object, so `originalSize` needs no replacement. (One exception: 1.0.0's `list` gave the stored size of an object whose streamed write had stopped before its last step.) The `ObjectInfo` constructor has two new required arguments, `encrypted` and `storedBytes`: a custom `StorageBackend` passes `encrypted: false`, since only the encryption layer knows otherwise, and as `storedBytes` the bytes that the object occupies in its store. The code compiles unchanged unless it builds an `ObjectInfo`, so search for `metadata['encrypted']` and `metadata['originalSize']`.

Before:
```dart before:objectInfo
final info = await cellar.head('docs/report');
final sealed = info!.metadata['encrypted'] == 'true';
final plainSize = int.parse(info.metadata['originalSize']!);
```
After:
```dart after:objectInfo
final info = await cellar.head('docs/report');
final sealed = info!.encrypted;
final plainSize = info.size;
```
A custom backend passes `encrypted: false` and `storedBytes` when it builds an `ObjectInfo`, since only the encryption layer knows an object is encrypted.

**Names that begin `cellar.`** — A 1.0.0 object whose metadata holds such a name keeps it in the store, but `head` and `list` no longer show it and an app can no longer write it. 2.0.0 also acts on the names it uses itself: it takes an object with your own `cellar.encrypted: 'true'` for an encrypted one. Rename the name before the upgrade.

**`generation`** — Only names that begin `cellar.` are cellar's own now (`cellar.enc.seal` is one). A write, `replaceMetadata` or `patchMetadata` that uses one throws an `ArgumentError` naming it, on every platform. In 1.0.0 the write went through. Your own `encrypted` and `originalSize` are free: 2.0.0 writes a name that begins `cellar.` for an encrypted object, `cellar.enc.seal`. In a store that 1.0.0 created, an object that 1.0.0 wrote with a bare `encrypted` is still read as encrypted. `generation`, `chunkCount` and `totalSize` are ordinary names now, since the 1.0.0 chunk layer that used them is gone (see [Part stores, removed names and new errors](#part-stores-removed-names-and-new-errors)). 1.0.0 accepted them too, but on web and over a `ChunkedBackend` your value replaced cellar's own value for the object, and `head` never returned the name: such an object could report a wrong size, or fail to read. In 2.0.0 the name is not in the object's metadata, and the next paragraphs say what a read of such an object gives. `validateMetadata` runs the same check on a map before you write it.

This is what 1.0.0 gave for an object of ten bytes, `0123456789`, stored in chunks of 4, 4 and 2 bytes, for each value the app had written:

| Your value | `read` | size in `head` | `readRange(start: 1, length: 100)` | `readRange(start: 6, length: 3)` |
|:---|:---|:---|:---|:---|
| `totalSize: '999'` | all 10 bytes | 999 | `CorruptedFileError` | `678` |
| `totalSize: '12'` | all 10 bytes | 12 | `123456789` | `678` |
| `totalSize: '9'` | all 10 bytes | 9 | `12345678` | `678` |
| `totalSize: '5'` | all 10 bytes | 5 | `1234` | empty |
| `totalSize: '12 MB'` | all 10 bytes | 0 | empty | empty |
| `chunkCount: '1'` | `0123` | 10 | `123456789` | `678` |
| `chunkCount: 'x'` | empty | 10 | `123456789` | `678` |

- **Your own `totalSize`:** 2.0.0 reads all the bytes, in `read` and in `readRange`. `head` and `list` give your number until cellar has moved the object to its new layout, which it does in the background, and the true size after that.
- **Your own `chunkCount`:** 2.0.0 gives what 1.0.0 gave. It does not move the object, does not change its metadata and deletes nothing of it. To make the object whole, read it with `readRange` from 0 to the size that `head` gives, and write those bytes to the key without that name in the metadata.
- **Your own `generation`:** a text that is no number changes nothing. With a number, 1.0.0 could not read the object, and 2.0.0 cannot either.

For an object that 1.0.0 stored in chunks, cellar cannot tell bytes lost from the last chunk from a size that the app wrote itself. 1.0.0 could not tell it either. Objects that 2.0.0 writes do not have this: the names it uses are cellar's own.

Before:
```dart before:generationMetadata
await cellar.write('docs/report', bytes, metadata: {'cellar.note': 'checked'});
```
After:
```dart after:generationMetadata
await cellar.write('docs/report', bytes, metadata: {'note': 'checked'});
```

### Keys of more than 320 characters

A key may have at most 320 characters, counted with a scope's prefix. A call that would create a longer key now throws `KeyTooLongError` before anything is written. Keys that 1.0.0 stored longer keep working: they can be read, listed, deleted and overwritten, and the source of a copy or move may be one of them. Move such a key to a short one to rename it. No key is refused when the store opens.

### Keys

**`x.meta.json`** — On the filesystem cellar keeps three kinds of file beside your objects: the metadata of an object `x` in `x.meta.json`, the file a write fills before it replaces the object in a name that contains `.cellar_write.`, and the file a Windows delete leaves in a name that contains `.cellar_tombstone.`. On the filesystem an object under such a name could be overwritten by one of those files, and a listing hid it; on web it was an object like any other. Now a call that would create a key with such a segment throws `InvalidKeyError` naming the segment, on every platform: a write, the destination of a copy or a move, and `volumes.create`. The code compiles unchanged: search for keys that end in `.meta.json`.

An object that 1.0.0 stored under such a key can be read, listed, deleted, and be the source of a copy or a move. Move it to another key to rename it. On web this holds for every such key. On the filesystem there are four exceptions:

- **An object `x` exists beside `x.meta.json`.** The file is then the metadata of `x`, and every call with the key `x.meta.json` throws `InvalidKeyError`. 1.0.0 used the file for both.
- **Its content is JSON in cellar's own shape**: an object with exactly the two fields `contentType` (a text or null) and `metadata` (an object of texts), when the object was stored with no content type and no metadata. Such a file cannot be told from one that a stopped delete of 1.0.0 left. The first open removes it and tells `onNotice` how many it removed. Read such an object out with 1.0.0 before you upgrade.
- **Its name ends in `.cellar_write.` and 13, 16 or 32 hexadecimal digits, or in `.cellar_tombstone.` and 13.** That is the name of an unfinished write or delete, and every call refuses it.
- **Its last segment has a dot before `.meta.json`** (`v1..meta.json`), or has 246 to 255 characters, where a capital letter counts as two. It stays on the disk, is not found by its key, and a write of `v1.` replaces it. Move such an object with 1.0.0 before you upgrade.

While `x.meta.json` stands as an object, a write of `x` throws `KeyConflictError` with `conflictsWith: 'x.meta.json'`, because the metadata of `x` needs that file name. In 1.0.0 the write replaced or removed the older object. Move or delete `x.meta.json` first. The same holds for an object below a folder of that name (`x.meta.json/y`).

Before:
```dart before:metaJson
await cellar.write('exports/data.meta.json', bytes);
```
After:
```dart after:metaJson
await cellar.write('exports/data-meta.json', bytes);
```

**`KeyConflictError`** — An object lives at its key, so a key cannot be both an object and the folder of other objects. On the filesystem, `a` is a file and `a/x` needs a folder named `a`: one of them could never be written. Web stored both. Now every platform refuses the second write with a `KeyConflictError` that carries `key` and `conflictsWith`, and nothing is written. Overwriting an object is never a conflict, and a key is free again once the object that stood in its way is deleted. A store that already holds both `a` and `a/x` on web (written by 1.0.0) keeps working for both keys: you can read, list, overwrite and delete each. Only a new key that would join the conflict (`a/y` while `a` and `a/x` exist) is refused. The code compiles unchanged unless a `switch` over `StorageError` has no `default` branch: it needs one now. Search for keys of one object that are a prefix, by `/`, of the key of another.

Before:
```dart before:keyConflict
await cellar.write('albums/summer', coverBytes);
await cellar.write('albums/summer/1', photoBytes); // worked on web, FileSystemException on a phone
```
After:
```dart after:keyConflict
await cellar.write('albums/summer/cover', coverBytes);
await cellar.write('albums/summer/1', photoBytes);
```

A custom `StorageBackend` throws `KeyConflictError` in `write`, `writeStream` and `copy` when the key's ancestor is an object or the key is the folder of an object, and `StorageBackendConformance` from `package:cellar/testing.dart` checks that.

A custom `StorageBackend` takes a `Stream<Uint8List>` in `writeStream`, and in `materializeStream` if it has one. In Dart `byteStream.transform(transformer)` throws a `TypeError` for such a stream → read the stream with `await for`, or write `transformer.bind(byteStream)`. The conformance suite checks this too.

### Volumes

Volumes are new in 2.0.0, so nothing migrates. Three things a consumer meets:

**`Volume` has three forms.** `VolumeOpfsDirectory` is the folder form of the origin private file system. A switch on `Volume` must handle it. `create` makes the folder form only when asked with `form: VolumeForm.directory`; null takes the store's default, and a key keeps the form it was made with. `forms()` answers the `VolumeForm`s the store can host for the bucket you name, and a form it leaves out throws `CapabilityMissingError`.

**A bucket under the cache root takes no volume.** `create`, and a copy or a move into such a bucket, throw an `ArgumentError` naming the bucket. Give the bucket a location outside the cache root.

**A custom `VolumeHost` takes `create(key, {form})`** with a `VolumeForm?`, null for the host's default, and implements `forms()`, which answers the `VolumeForm`s the host can make.

### Part stores, removed names and new errors

**`ChunkedBackend`** — The chunk decorator and its 1.0.0 record layer (`<key>__manifest`, `<key>__g<G>__c<i>`) are removed, with `ChunkedManifest`. A store that caps the size of one value implements `PartStore` and passes it to `PartStoreBackend` (see [Custom backends](#custom-backends)); objects are stored plainly on any other backend; a hand-built 1.0.0 chunk stack opens through `ChunkedBackendUpgrade(oldStore:, current:)`, which reads the old records once and writes every object through the current path. `MemoryPartStore` in `package:cellar/testing.dart` is an in-memory `PartStore` for tests. The three metadata names `generation`, `chunkCount` and `totalSize` are freed: only names beginning `cellar.` stay reserved.

When you pass one backend object as both `oldStore` and `current`, the old chunk layout's key shapes stay reserved: a write, copy or move to a key ending `__manifest` or of the shape `<key>__g<N>__c<I>` throws `InvalidKeyError`, because the 1.0.0 layout owns that shape in this store. With two backend objects, on two folders or on the same one, such a key is refused only when it names a record that the old store holds. An old object whose own key has a reserved shape keeps its old records when one backend object is both: it is read, written and deleted there and is not moved to a plain key. With two backend objects it moves as usual. When one backend object is both, old chunk records that no manifest names are removed when their key is written or deleted, as 1.0.0 reclaimed them; opening the store does not sweep old chunks.

`ChunkedBackendUpgrade` moves the old objects in the background, one at a time. Until all of them have moved:

- Two instances (isolates, processes or tabs) can share the store when its backend offers `keyLocks`. `FileSystemBackend` does, and so does `IndexedDbBackend` on a secure page. With any other backend keep one instance open; `onNotice` gets a message when this applies to your store.
- Never run 1.0.0 and 2.0.0 on the same store at the same time. 1.0.0 takes no lock, does not find an object that 2.0.0 has moved, and can show a deleted object as an empty one.
- An object that the upgrade moves keeps the etag it had, for as long as `ChunkedBackendUpgrade` is in your stack.
- A change waits while another instance moves or changes the same object. After 30 seconds it fails with `WriteError`. Nothing is changed, and you can try again.
- While a stream reads an old object, the bytes of that object stay on the disk until the stream ends, also when you delete the object.
- With a `trustedNow`, `maxAge` counts an old object from the first check after its move. An object that cannot be moved stays in the old layout and is never deleted by age then: one whose key has a reserved shape when one backend object is both stores, and one whose key is also a folder of other objects.

Before:
```dart before:chunkedBackend
final backend = ChunkedBackend(backing: FileSystemBackend('/var/data/main'));
```
After:
```dart after:chunkedBackend
final backend = ChunkedBackendUpgrade(
  oldStore: FileSystemBackend('/var/data/main'),
  current: FileSystemBackend('/var/data/main'),
);
```

If your 1.0.0 app wrote through `IndexedDbBackend.backing` an object whose key ends in `__g<number>__c<number>`, 2.0.0 reads, replaces and deletes it by its key but does not list it. Read it and write it again under the same key once, and it is an ordinary object. Do this before you write or delete the key that stands before `__g<number>`, since that removes it.

**`EncryptedBackend.decryptTempMarker`** — The 1.0.0 leftover marker is removed from the public API. A caller that matched temp keys by the marker has no 1.0.0 leftovers to match once the layer opens: the first open removes them, also one that a crash left without its metadata. In 1.0.0 a key of your own that contained `.__decrypted.` was hidden from listings, and the next `materialize` of an encrypted object deleted it. 2.0.0 lists such an object, unless its key ends as a 1.0.0 leftover's does (`.__decrypted.`, 16 digits, `-` and a number) and it has no content type and no metadata.

**`StoreOpenError`** — A new `StorageError` that any call throws, a read or a write, when the system or the browser refuses to open the store; nothing was read or written. It names the key of the call, carries the system's own name and message, and has the failure underneath in `cause`. When the store cannot open because the disk or the quota is full, the call throws `StorageFullError` instead, also for a read.

**`StoreHeldError`** — A new `StorageError` with `waited`, the time that the open had waited: an open on the web that waits for a database an older tab or build holds gives up with it after `heldStoreWait` (`Cellar(heldStoreWait:)`, 10 seconds by default; `null` for no limit). Nothing was read or written → catch it where a web open can wait, and end any `switch` over `StorageError` with a `default`.

**`CorruptedMetadataError`** — It is `CorruptedRecordError`. It is thrown for a damaged format mark of the store and for a damaged record of a volume. For an object whose metadata file cannot be parsed, the bucket decides:

- **A bucket that no cellar encrypted:** the object is answered with no content type and no metadata, and `onNotice` says so.
- **A bucket with encryption:** the metadata file held what a read needs, so `head`, a read, a copy and a move throw `CorruptedRecordError`. The bytes of an unencrypted object are not handed out either, since nothing says that it is one. One kind of object is read as before: one that 1.0.0 encrypted, when the cellar has `encryptorFormat:`.
- **A cellar without `encryption:`, on a bucket that was opened with encryption before:** a read, a copy, a move and a metadata change throw it, and `head` does not.

`materialize(decrypt: false)` gives the stored bytes, and a write of the key replaces the object.

Before:
```dart before:corruptedMetadata
try {
  await cellar.head(key);
} on CorruptedMetadataError catch (e) {
  print('metadata of ${e.key}: ${e.cause}');
}
```
After:
```dart after:corruptedMetadata
try {
  await cellar.head(key);
} on CorruptedRecordError catch (e) {
  print('a record at ${e.key}: ${e.cause}');
}
```

**`IncompatibleStoreError`** — A new `StorageError` for a store newer than this build: a format mark or database version above the one this code knows, or a mark in which a newer build says that this build must not use or change the store. It carries `found`, `opensOldest` and `opensNewest`, and `readable`, which is true when this build may read the store and not change it. Nothing in a refused store is changed, and `clearBucket` refuses it too. To reset such a store, use a build that knows its format, or delete its folder outside cellar. A single part-store record whose `v` is above the one this code knows throws the same error for its key alone, and `clearBucket` removes that record with the rest. The `default` of your `switch` over `StorageError` covers this error too.

**`BackendCapabilities.clearer`** — A new capability field, `StoreClearer` with one method `Future<void> clear()`: removes every object and the whole reserved space of the store (strangers included), leaving an empty store a fresh open treats as new; a volume that the system refuses to remove (on Windows, while a file of it is open) throws `VolumeInUseError` naming it after everything else is removed. The filesystem, IndexedDB and part-store backends offer it, and the encryption layer passes the inner backend's `clearer` through: it clears the inner store, then writes its own format mark again before the clear returns, and throws when it cannot. `ForwardingBackend` does not pass it through: its `capabilities` sets `clearer` to `null`. A custom backend that offers none passes `clearer: null`; `Cellar.clearBucket` then removes objects and known volumes only.

**`BackendCapabilities.keyLocks`** — A new required field, `KeyLocks?`: `take(key, space, exclusive:, wait:)` answers a `KeyLock` that holds between instances of the store, or null when `wait` is false and the key is held. The filesystem backend offers it, and so does `IndexedDbBackend` on a secure page; a custom backend that offers none passes `keyLocks: null`, and a wrapper passes `inner.capabilities.keyLocks` only when its keys are the inner backend's keys. `BackendCapabilities.none()` sets it to null.

**Format marks and records** — A filesystem store writes a format mark, `.cellar/format` in each bucket: a JSON map with the fields `v`, `born` and `minor`, and the fields a later build adds. A store that 1.0.0 wrote has no mark, and 2.0.0 reads that as version 1. The encryption layer keeps its own state mark, and the part-store engine writes `.cellar/format` as its record. Every record except one keeps fields a later build adds: unknown fields are kept through a rewrite, as are unknown properties of the IndexedDB `objects` and `volumes` rows and of a part-store record. Two parts of a file's metadata record follow what they describe: a field inside `body` stays while the file's size and time are unchanged, and the `previous` entry, which describes the object that was replaced, goes whole with its fields. The lifecycle's record of a bucket is a hint: a build drops a field it does not know when it saves the record, and ignores a record of a higher version. One that cannot be read is dropped and the bucket counted again. 1.0.0 data opens and is moved forward by itself: on web and in a chunk stack in the background, on the filesystem at the first open.

### Custom backends

Run the suites of `package:cellar/testing.dart` over your backend when it compiles: `StorageBackendConformance(create: (_) => MyBackend()).run()`. `create` receives the name of the bucket that the backend is for. With cellar's encryption over your backend, give that name to the layer: `create: (bucket) => EncryptedBackend(inner: MyBackend(), bucket: bucket, encryption: encryption)`.

**`StorageBackend`** — The interface has a new abstract member, `capabilities`, a `BackendCapabilities` value that says what the backend can do beyond the contract: today, host volumes (`volumes`), move an object to another key as one step of its store, keeping the time it was written (`mover`, an `ObjectMover`), report the stored bytes of its objects (`storedBytes`), check conditions (`conditions`, a bool), encrypt an object whose write asks for it (`encryption`, a bool), count the commits of other instances (`otherWriters`), check one object's stored bytes against a checksum kept with it (`verifier`, an `ObjectVerifier`), hand out a platform-local handle of an object (`materializer`, an `ObjectMaterializer`), read or request the persistence of the storage its bytes live in (`persistence`, a `PersistencePermission`), remove the leftovers of dead work during a long run (`leftovers`, a `LeftoverSweeper`) and write the time an object ages from (`ageStamps`, an `AgeStamper`), clear the whole store including its reserved space (`clearer`, a `StoreClearer`), take locks on keys that hold between instances of the store (`keyLocks`, a `KeyLocks`), and report whether this build can use the store now (`storeAccess`, a `StoreAccessReporter`). Each field but `conditions` and `encryption` is the object to call, or null. A method of `StorageBackend` works on every backend; what a backend may lack is one of these fields. Where cellar has another way, the call works all the same (a move without a `mover` copies the object and deletes the source); where it has none, the call throws `CapabilityMissingError`. A backend that offers nothing extra answers `BackendCapabilities.none()`: `conditions` and `encryption` false and every other field `null`. A backend with `encryption` false throws `CapabilityMissingError` for a write with `encrypt: true`, before it stores a byte. A backend that wraps another builds its value from the inner backend's with the full constructor, whose fields are all required: pass `inner.capabilities.<field>` only where the paragraphs below allow it, and `null` for the rest. A capability that a later version adds is an optional argument, and your wrapper does not offer it until you pass it. Extend `ForwardingBackend` to wrap a backend without writing the forwarding. A subclass offers the inner backend's `conditions`, `encryption`, `leftovers` and `storeAccess`, and nothing else: every other field is `null` until you override `capabilities`. Its `dispose()` leaves the inner backend to whoever built it.

Each class in this part is `abstract` only so the sample compiles on its own: your class implements every other member of the interface, as before.

Before:
```dart before:countingBackend
abstract class CountingBackend implements StorageBackend {
  CountingBackend(this.inner);
  final StorageBackend inner;
  int writes = 0;

  @override
  Future<void> write(
    String key,
    Uint8List bytes, [
    WriteOptions options = const WriteOptions(),
  ]) {
    writes++;
    return inner.write(key, bytes, options);
  }

  // ... every other method, each forwarded to inner
}
```
After:
```dart after:countingBackend
class CountingBackend extends ForwardingBackend {
  CountingBackend(super.inner);
  int writes = 0;

  @override
  Future<void> write(
    String key,
    Uint8List bytes, [
    WriteOptions options = const WriteOptions(),
  ]) {
    writes++;
    return super.write(key, bytes, options);
  }
}
```
A backend that implements the interface itself adds the `capabilities` member, which returns `BackendCapabilities.none()` when the backend offers nothing extra; the samples of the next entries show it.

A wrapper that keeps its inner backend's capabilities, because it changes no byte a capability depends on, passes each field through as `inner.capabilities.<field>`, such as `inner.capabilities.volumes` or `inner.capabilities.mover`. A wrapper that keeps both the keys and the bytes passes `clearer`, `ageStamps` and `keyLocks` too, which `ForwardingBackend` leaves `null`. The constructor requires every field, so the wrapper passes all of them.
**`persistence`** is a `PersistencePermission` (`state()` and `request()`, each answering a `StoragePersistence`) that says whether the system may delete the bytes of the storage your backend writes to without asking, or null when your backend cannot tell where its bytes live. Pass `persistence: null` unless your backend writes to a store whose system keeps such a rule (a browser origin, a cache folder). Pass `inner.capabilities.persistence` in a wrapper: it does not change where the bytes live. `FileSystemBackend` offers it: pass `purgeable: true` when the folder sits where the system may reclaim it, and it answers `bestEffort` only where the system cleans that folder file by file, and `persistent` otherwise.

**`verifier`** is an `ObjectVerifier` (`Future<VerifyOutcome> verify(String key)`) that reads the stored bytes of an object once and compares them with a checksum kept with it, or null when your backend keeps none. Pass `verifier: null` unless you keep a checksum of the bytes you store. Pass `inner.capabilities.verifier` only when your wrapper stores the inner backend's bytes as they are, since the checksum is of what the inner backend holds: a wrapper that changes the stored bytes (compression, say) passes `null`. `verify` answers `VerifyOutcome.noChecksum` for an object that has none, `VerifyOutcome.verified` when the bytes match, and throws `ObjectNotFoundError` for a missing key and `CorruptedObjectError` for a mismatch.

**`otherWriters`** is an `OtherWriters` that says whether another instance (a tab, a process, an isolate) has changed the store since a number it gave earlier. Pass `otherWriters: null` when your backend cannot tell, and the lifecycle runner then trusts the reports of this instance alone, as it does for a store with one writer. Pass `inner.capabilities.otherWriters` when your wrapper's commits are the inner backend's. A backend of your own that can count the commits of every instance (a shared counter raised inside each commit of an object, never by a put of a chunk) implements `OtherWriters` (`commitToken`, `settle`) and offers itself; the documentation of `OtherWriters` states what must change a token and what must not.

**`DisposeGuard`** — `markDisposed`, `checkNotDisposed` and `disposedError` are `@protected`: a backend calls them on itself. A helper class of your backend that calls one gets a warning from the analyzer: give the helper a private method of the backend that makes the call.

**`storedBytes`** is a `StoredBytesReporter` that says what the backend did to the stored bytes of its objects, or null when it says nothing (a caller must then walk the listing to know a total). Pass `storedBytes: null` for a backend that reports nothing. Pass `inner.capabilities.storedBytes` only when your wrapper's own listing names the same keys with the same sizes as the inner backend's, since a report speaks of what `listPage` would answer. A backend of your own that wants to report builds a `StoredBytesEmitter`, gives notice with `changing(key, before: …)` inside the key's commit queue before the first step that changes a listing, closes every notice with `changed(key, before: …, after: …)` (equal sizes when nothing changed) or `unknown(prefix)` on every path, calls `unknown(prefix)` before and after a change it does not measure, and offers the object as `storedBytes`; the documentation of `StoredBytesReporter` states the rules of a report.

**`mover`** is an `ObjectMover`, or null. Pass `mover: null` and `StorageScope.move` keeps copying the object and then deleting the source, which is what it did before. Pass `inner.capabilities.mover` only when moving through your wrapper gives the same result as moving through the inner backend: the inner mover is called with the keys as they are, and your wrapper never sees the call. A wrapper that stores an object under a name derived from its key (as a chunk layer does) passes `mover: null`. A backend that can rename an object implements `ObjectMover` (`Future<void> move(String sourceKey, String destKey)`, whose documentation states the promise: the destination holds the object with its content type, metadata and last-modified time and the source none, a crash leaves the source or both and never neither, a missing source is a `ObjectNotFoundError`, and the key rule applies to the destination) and offers itself as `mover: this`; `StorageBackendConformance` from `package:cellar/testing.dart` then checks it. When cellar's encryption is on top of your backend, a move of an encrypted object does not call your mover: it writes the stored bytes again at the new key with a new record, so the object takes the time of the move, while an object that is not encrypted goes through your mover and keeps its time.

**`StorageBackend.materialize`** — It is no method of `StorageBackend` any more: a backend that cannot hand out a handle (an in-memory store, a remote store) had to throw from it, which nothing could check. It is `ObjectMaterializer.materialize`, offered as `capabilities.materializer`, an `ObjectMaterializer` or null. A backend of your own that hands out handles implements `ObjectMaterializer`, renames the `exclusive` argument of its method to `privateCopy`, adds the interface's second method, `materializeStream(stream, key:)`, which makes a handle of bytes that are no stored object, and offers itself; a backend that threw from `materialize` deletes the method and passes `materializer: null`. A wrapper passes `inner.capabilities.materializer` only when its objects keep the inner backend's keys and bytes, since the handle is of what the inner backend stores; `ForwardingBackend` does not forward `materialize`, so an extension of it passes the inner materializer through in its `capabilities`. `Cellar.materialize` and `StorageScope.materialize` keep their names, take `privateCopy` for `exclusive`, return a `MaterializedObject` ([Materialized files](#materialized-files)) and throw `CapabilityMissingError` for `materializer` over a stack that offers none. A plaintext store you give an `EncryptedBackend` must offer a materializer, or the constructor throws `ArgumentError`. `FileSystemBackend`, `IndexedDbBackend` and `EncryptedBackend` no longer have the method either: where you called `backend.materialize(key)`, call `backend.capabilities.materializer!.materialize(key)`. No backend of the package is a capability itself, so read `backend.capabilities.<field>` and never test a backend with `is`.

Before:
```dart before:materializeBackend
abstract class MyFileBackend implements StorageBackend {
  @override
  Future<MaterializedFile> materialize(
    String key, {
    bool decrypt = true,
    bool exclusive = false,
  }) => throw UnimplementedError(); // your code makes the file

  // ... every other method
}

abstract class MyRemoteBackend implements StorageBackend {
  @override
  Future<MaterializedFile> materialize(
    String key, {
    bool decrypt = true,
    bool exclusive = false,
  }) => throw UnsupportedError('a remote store has no file');
}
```
After:
```dart after:materializeBackend
abstract class MyFileBackend implements StorageBackend, ObjectMaterializer {
  @override
  Future<MaterializedFile> materialize(
    String key, {
    bool decrypt = true,
    bool privateCopy = false,
  }) => throw UnimplementedError(); // your code makes the file

  @override
  BackendCapabilities get capabilities => BackendCapabilities(
    volumes: null,
    mover: null,
    storedBytes: null,
    conditions: false,
    encryption: false,
    otherWriters: null,
    verifier: null,
    materializer: this,
    persistence: null,
    leftovers: null,
    ageStamps: null,
    clearer: null,
    keyLocks: null,
    storeAccess: null,
  );
}

abstract class MyRemoteBackend implements StorageBackend {
  // No materialize: the capability is absent, and a call that needs it
  // throws CapabilityMissingError.
  @override
  BackendCapabilities get capabilities => const BackendCapabilities.none();
}
```

**Conditions** — `delete` and `replaceMetadata` of `StorageBackend` take a new optional named parameter, `ifMatch`, and `WriteOptions` carries `ifAbsent` and `ifMatch` for a write. The `conditions` field of `BackendCapabilities` is true when the backend checks a condition as part of the change itself, so that no other change of the key lands between the check and the change, and gives every `ObjectInfo` an `etag`; false otherwise. A backend that has no conditions answers `conditions: false`, returns null etags, and must throw `CapabilityMissingError` (with `capability: 'conditions'` and the key) when a call carries `ifAbsent` or `ifMatch`, before it changes anything. It must never do the call without the condition. A backend that has them throws `PreconditionFailedError` (the `key`, the etag `expected`, the etag `actual` or null for no object) when the condition does not hold, also for `delete` and `replaceMetadata` of a key that holds no object, and changes nothing. A wrapper passes the three through to its inner backend and answers the inner backend's `conditions`. `CapabilityMissingError` is an `Error`, not a `StorageError`: it is a mistake of the calling code, so `on StorageError` does not catch it, and a caller who needs conditions asks `capabilities.conditions` first.

**Keys that are cellar's** — A backend also holds cellar's own records, under keys whose last segment begins with `.cellar-` (`.cellar-state`, `user/u1/.cellar-state`). Such a key is never an application's. Store it, list it and delete it as any other key; cellar's layers hide it from the application. A backend that you use directly accepts such a name too: do not write one.

**A store that caps one value: the part-store kit** — A backend for a store that cannot hold a large value implements `PartStore` instead: `maxValueBytes`, `capabilities`, a record space (`readRecord`, `writeRecord`, `deleteRecord`, `listRecords` paged by key) and a part space (`putPart`, `readPart`, `deleteParts`, `listGenerations` paged). Its `capabilities` is a `PartStoreCapabilities(conditions:, holds:)`: `conditions` is true when its record space checks `ifMatch` and `ifAbsent` in its own write and delete, and `holds` is a `PartHolds` (`holdShared` and `tryHoldExclusive` per generation, each answering a `PartHold` to release), or null for a store that has none. `readPart` takes a `start` and a `length`, and the engine asks only for the bytes a call needs: a 16-byte `readRange` asks for 16 bytes of one part. A store that cannot read a range reads the part and cuts it. `PartStoreBackend(store: store, partSize: ..., checksum: ..., verifyReads: ...)` turns one into a whole `StorageBackend`; `MemoryPartStore` in `package:cellar/testing.dart` is an in-memory one for tests. The content type and the metadata of an object must fit in one record, and each record keeps 256 bytes free for the fields of a later 2.x version. A store needs a `maxValueBytes` of at least 545 to take an object with neither, and 809 to take one that is encrypted. One metadata entry with a one-letter name can hold 473 ASCII characters at a limit of 1,024 bytes, 3,545 at 4,096 and 64,985 at 65,536. A hand-built 1.0.0 chunk stack opens through `ChunkedBackendUpgrade(oldStore:, current:)`.

Before:
```dart before:conditions
abstract class MyWrapper implements StorageBackend {
  MyWrapper(this.inner);
  final StorageBackend inner;

  @override
  Future<void> delete(String key) => inner.delete(key);

  @override
  Future<void> updateMetadata(
    String key, {
    String? contentType,
    Map<String, String> metadata = const {},
  }) => inner.updateMetadata(key, contentType: contentType, metadata: metadata);
}
```
After, for a backend that has no conditions:
```dart after:conditions
abstract class MyBackend implements StorageBackend {
  @override
  Future<void> delete(String key, {String? ifMatch}) async {
    if (ifMatch != null) {
      throw CapabilityMissingError(
        key: key,
        capability: 'conditions',
        backend: runtimeType.toString(),
      );
    }
    // ... delete as before
  }

  @override
  Future<void> replaceMetadata(
    String key, {
    String? contentType,
    Map<String, String> metadata = const {},
    String? ifMatch,
  }) async {
    if (ifMatch != null) {
      throw CapabilityMissingError(
        key: key,
        capability: 'conditions',
        backend: runtimeType.toString(),
      );
    }
    // ... change as before
  }
}
```
and in `write` and `writeStream`, the same throw when `options.ifAbsent || options.ifMatch != null`. A wrapper forwards `ifMatch: ifMatch` in both calls.

**`StorageBackend.listPage`** — The interface has a second new abstract member, `listPage(prefix, {cursor, limit, withInfo})`: at most `limit` objects whose key begins with `prefix`, as a `ListPage` of `ObjectEntry` values (key, stored bytes, last-modified time, and `info`), and a cursor that continues the walk, null when it is complete. Without `withInfo` a page reads no metadata and each `info` is null; with it each `info` is what `head` answers for the object, and a null `info` marks an object whose information cannot be read. An object that exists for the whole walk is returned once. A `limit` below 1, or a cursor you did not make for that prefix, is an `ArgumentError`. A decorator that extends `ForwardingBackend` already forwards it; one that hides or renames keys overrides it.

A backend of your own that keeps its objects in a map can answer `listPage` from its keys: sort the keys that begin with `prefix` and come after `cursor`, return the first `limit` of them, and use the last one returned as the next cursor. It fills `info` with `fillInfo`, which reads `head` for each entry, only when `withInfo` is true. `package:cellar/backend.dart` has the two refusals: `validatePageLimit(limit)`, and `cursorKey(cursor, tag, prefix)`, which answers the key of a cursor written as your tag and a key and throws for any other.

**`StorageBackend.walk`** — `walk(prefix, {withInfo})` is the interface's third new abstract member: a `Stream<ObjectEntry>` of the objects whose key begins with `prefix`, each yielded once, in no promised order. Each folder of the store is read once, however many entries the caller takes. A walk is not resumable: a caller that must stop and resume takes `listPage` and its cursor. A backend with no walk of its own returns `walkOfPages(this, prefix, withInfo: withInfo)`, which reads its pages one after another. With `withInfo` each entry's `info` is what `head` answers for the object, and a null `info` marks an object whose information cannot be read. A decorator that extends `ForwardingBackend` already forwards it; one that hides or renames keys overrides it.

A backend of your own that keeps its objects in a map yields one `ObjectEntry` for each key that begins with `prefix`, with the stored length and the time of its last write, and `info` from `head` only when `withInfo` is true.

### Lifecycle

**`runLifecycleNow`** — The method that runs a lifecycle pass on demand is `runLifecycle`. With no argument it does what `runLifecycleNow` did: a pass for every bucket that has a `maxAge` or `maxBytes`, and nothing when none has. Its new `bucket:` argument runs the pass of one bucket, and throws an `ArgumentError` for a name that is not a bucket and for a bucket that has neither rule.

Before:
```dart before:runLifecycleNow
await cellar.runLifecycleNow();
```
After:
```dart after:runLifecycleNow
await cellar.runLifecycle();
await cellar.runLifecycle(bucket: 'image_cache');
```

**`Cellar(onEvictionError:)`** — The callback is `onLifecycleError`, on `Cellar` and on `Cellar.withBackends`. It gets one `LifecycleFailure` where it got a bucket, a key and an error, and the value also holds the `stackTrace`. The callback hears of every failure of a lifecycle pass, not only of an eviction. The typedef `EvictionErrorCallback` is gone: write `void Function(LifecycleFailure failure)`. `Cellar` has no getter for the callback any more.

Before:
```dart before:onEvictionError
final cellar = Cellar(
  name: 'my_app',
  roots: roots,
  onEvictionError: (partition, key, e) => print('$partition/$key: $e'),
);
```
After:
```dart after:onEvictionError
final cellar = Cellar(
  name: 'my_app',
  roots: roots,
  onLifecycleError: (failure) => print(
    '${failure.bucket}/${failure.key}: ${failure.error}',
  ),
);
```

**Keeping a limit as you write** — If you listed a bucket after every write to keep it under a size, set `enforceOnWrite` on its `Lifecycle` instead. A write that takes the bucket over `maxBytes` starts a pass at once and does not wait for it; a write under the limit makes no listing while cellar knows the bucket's size, and after a `deletePrefix` it counts the bucket again. With `enforceOnWrite`, a pass evicts down to `evictTo`, which is nine tenths of `maxBytes` unless you set it, so one walk makes room for many writes. Set `evictTo` equal to `maxBytes` to evict only down to the limit. `enforceOnWrite` or `evictTo` without `maxBytes` fails an assert of the `Lifecycle` constructor where asserts are on, and throws `ArgumentError` from `Cellar.open` where they are off. `Cellar.open` also throws `CapabilityMissingError` for `storedBytes` when the bucket's backend reports none (a backend of your own without `capabilities.storedBytes`).

Before:
```dart before:enforceOnWrite
await cellar.write(key, bytes);
var total = await cellar.totalSize('');
for (final item in await cellar.list('')) {
  if (total <= limit) break;
  await cellar.delete(item.key);
  total -= item.size;
}
```
After:
```dart after:enforceOnWrite
// 'image_cache': BucketConfig(lifecycle: Lifecycle.cache(maxBytes: limit, enforceOnWrite: true))
await cellar.write(key, bytes);
```

**Keeping what is read** — A pass evicts the oldest written object first, read or not, unless you set `order: EvictionOrder.unreadFirst` on the `Lifecycle`. Then a `read`, `readStream`, `readRange` or `materialize` marks the key in memory, and a marked object is kept for two turnovers of the bucket while the oldest unread ones go. If you rewrote an object to keep it young, set the order instead. A bucket with `unreadFirst`, `enforceOnWrite` or a `maxAge` also keeps a small record beside its objects, under a name no key can use; no listing, size or report shows it, and `deletePrefix('')` removes it. A custom `StorageBackend` needs nothing, but must accept the key `.cellar-state` and store it as an object.

Before:
```dart before:unreadFirst
await cellar.write(key, bytes); // again, so the object counts as new
```
After:
```dart after:unreadFirst
// 'image_cache': BucketConfig(lifecycle: Lifecycle.cache(maxBytes: limit, order: EvictionOrder.unreadFirst))
await cellar.read(key);
```

**Reading the size of a bucket** — `cellar.storedBytes()` answers the stored bytes of a bucket, the quantity `maxBytes` limits. After the first call it needs no listing, because the backend reports each change with its size. The next call lists again after a `deletePrefix` or a `clearBucket`, and after another instance (a tab, a process) wrote to the same store. A bucket whose backend reports no sizes is listed on every call. `storedBytes(prefix: '')` walks the bucket's pages each time and keeps no total.

### Materialized files

**`MaterializedFile.localPath`** — One string held a filesystem path on native and a Blob URL on web. Now `materialize` returns a `MaterializedObject`, which is exactly one of two types: a `MaterializedFile` on native, whose `path` is the filesystem path and is never null, and a `MaterializedUri` on web. Both have `uri`, where the bytes are on every platform: a `file:` URI on native, a `blob:` URL on web. Give `path` to native code that opens a file, never a path built from `uri`, whose text is percent-encoded, and give `uri` to anything that takes a URL. The new `isSnapshot` says whether you hold a copy that stays as it is until `dispose`, or a file the store still owns, which a write of the key can change and a delete can remove. A second `dispose()` does nothing more.

Before:
```dart before:materializeHandle
final handle = await cellar.materialize('models/tiny');
nativeLib.load(handle.localPath);
```
After:
```dart after:materializeHandle
final handle = await cellar.materialize('models/tiny');
switch (handle) {
  case MaterializedFile(:final path):
    nativeLib.load(path);
  case MaterializedUri():
    throw StateError('no file on this platform');
}
```

**The path of a shared `materialize` on the filesystem** — In 1.0.0 `materialize(key)` returned the stored file's own path. Now it returns a hard link of that file under `.cellar/handles/` of the bucket, with `isSnapshot` true. A write, a delete or an eviction of the key no longer changes or removes what the handle names, and on Windows a program that holds the path open no longer makes a write or a delete of the key fail. `dispose()` now removes the link, so do not keep the path or use it after `dispose()`. Code that took the path as the key's own file, to compare it with a path it computed, to write to it or to read it after a delete, must read through the handle and `dispose` it. A handle's path may be under `/proc` and have no file name, so read `isSnapshot`, not the shape of the path. A filesystem that makes no hard links (FAT, exFAT) still answers the stored file's own path, with `isSnapshot` false and a dispose that does nothing; on Android and Linux it answers the path of an open descriptor instead.

On Windows the `path` of a `MaterializedFile` now uses backslashes throughout, where `localPath` held `/` after the root. The `path` of a `VolumeDirectory`, which is new, uses them too. Code that compared such a path with a string built with `/`, or split it at `/`, must compare with `Uri.file` or split with the system's separator.

A backend of your own builds the value with the constructor of one of the two types, `MaterializedFile(path:, key:, isSnapshot:, dispose:)` for a file of this device or `MaterializedUri(uri:, key:, isSnapshot:, dispose:)` for something only a URI names; the constructor that took `localPath` is gone. `ObjectMaterializer.materialize` returns a `MaterializedObject`, and a backend may declare the narrower type it makes.

### Behaviour that changes without a compile error

On a system outside the support model, `open()` now throws `UnsupportedError` naming `Platform.operatingSystem` and pointing to `docs/SUPPORT.md`, before any folder is created. 1.0.0 gave such a system a generic Unix file-system backend, which was never run or tested there. A system the support model lists is unchanged.

A `maxBytes` limit counts the bytes a bucket stores, where 1.0.0 counted the length a read returns. The two differ for an encrypted object, which stores a check of 16 bytes for each chunk and one at its end, so an encrypted bucket now starts evicting at a smaller total of plain bytes. Nothing fails to compile.

`storedBytes(prefix: prefix)` counts the bytes the objects occupy in the store, where `totalSize(prefix)` in 1.0.0 added the length a read returns. The two differ for an encrypted object, which counts its stored size, so a total you compared with a plain size now reads larger. The plain sizes are the sum of `ObjectInfo.size` over `list(prefix)`. It walks the prefix a page at a time, so it holds no listing of the whole prefix.

The first open of a bucket on web upgrades its IndexedDB database in place. A 1.0.0 build opening an upgraded database fails with a version error, so ship every tab and deployment on 2.0.0 together. An object that is held by a read or by another tab when the upgrade reaches it is moved by that tab or at a later open; until then it reads, lists and changes as any other object, and the upgrade's notice counts it. While another tab moves an object, a read of it waits for that move to end. A metadata change of an object that is not moved yet, or a move of it to another key, waits up to 30 seconds for its readers or for the tab that moves it, and then fails with `WriteError`, having changed nothing.

`replaceMetadata` on a filesystem key that holds no object now throws `ObjectNotFoundError`. In 1.0.0 it wrote a metadata file for an object that did not exist. Web already threw, so code that runs on both platforms needs no change. Write the object first, or catch `ObjectNotFoundError`.

With a `keyPrefix` on `Cellar` (or on a `StorageScope`), every `StorageError` now names the key you wrote. An error that came from the store used to name the stored key: `ObjectNotFoundError` from `read('x')` named `user/u1/x`, with the prefix. Code that compared `error.key` with the stored key, or cut the prefix off it, now gets the key without the prefix: remove the cutting. One error keeps the prefix: the `KeyTooLongError` for a key above cellar's own limit names the whole stored key, because the limit counts the prefix.

The decrypted copy that `materialize` hands out for an encrypted object no longer goes into the bucket. In 1.0.0 it was written beside the ciphertext, under a hidden key, until its `release()`, and a copy that a crash left stayed there until the first `materialize` of a later run. Now `Cellar(name:, roots:)` writes it under `<purgeable>/<name>/.cellar-plaintext/<bucket>/`, where `<purgeable>` is `StorageRoots.purgeable`. A `Cellar.withBackends` stack writes it to the `plaintextStore` you gave its `EncryptedBackend`, or, without one, to the handles folder of the bucket's own backend. The copy is removed when the last handle of the object is disposed. A copy that a crash left is removed when the bucket is next opened with its encryption. Two cellars on one folder each decrypt their own copy. The first open of an encrypted bucket on a 1.0.0 store empties its plaintext store of the decrypted copies 1.0.0 left there, and removes the old leftovers in the bucket, before anything lists or counts it. The encryption layer writes its own hidden mark (`.cellar-state-encrypted`) on the inner store, so later opens do not walk the bucket again. An encrypted object is decrypted again at the first `materialize` after its last handle was disposed. A 1.0.0 `Cellar` decrypted at every call; only an `EncryptedBackend` that you built with a `decryptCache` could reuse a copy. A file under the plaintext folder is a copy, never data: leave it out of your own backup and never read it after `dispose()`. On web the decrypted copy is a file of the origin private file system, or a Blob in memory where the page cannot make such a file (it needs `createWritable`: Chrome 86, Firefox 111, Safari 26), and `onNotice` says so once. A file that a closed tab left is removed by the next sweep of the bucket.

A handle of `materialize` on web is now a Blob URL of the bytes as they are stored, with no copy, where in 1.0.0 it was a Blob built in memory that could not be read above a few hundred megabytes. The URL and what it reads are the same to your code. The handle keeps the version it shows until you call `dispose()`, also when the key is written or deleted meanwhile, so dispose every handle.

- **The metadata file of an object with no metadata.** Every object on the filesystem now has a metadata file, even one with no metadata, and a clear of metadata writes it again rather than removing it. A 1.0.0 object that has none gains its file at its next write or metadata change, or when a pass of a bucket with a `maxAge` dates it. Its reads and its metadata are the same.
- **The etag.** On the filesystem an etag is an opaque token of `r` and 32 lowercase hex digits, written with every commit. 1.0.0 had no etag; an object it wrote has one in a time form until its next write. Compare etags for equality only.

**An etag changes only with a change of your own.** An etag changes when one of your calls changes the object's bytes, content type or metadata. An upgrade keeps it: an object that the upgrade moves keeps the etag it had. Equal etags mean an equal object. Two `ObjectInfo` are equal when their key, sizes, content type, times, encryption, etag and metadata are all equal.

**A backup tool must keep file times exactly.** A reader compares the `modified` time of an object's body with the file's own time to the microsecond. After a restore that does not keep file times to the microsecond, each object has another etag, so a call with an `ifMatch` you kept from before throws `PreconditionFailedError`. The bytes, the content type, the metadata and the checksum are as before.

**An event means "may have changed".** An event from `changes` means the key or prefix may have changed. A call that fails after it began to change the store announces too, so read the key again.

**Callbacks that only hear cannot fail cellar's work.** A callback that only hears (`onNotice`, `onProgress`, `onEvicted` and `onLifecycleError`) cannot fail cellar's work: what it throws goes to the zone's uncaught-error handler, and the call that ran it carries on. A `canEvict` that throws, or does not answer within three seconds, keeps that object, and the error goes to `onLifecycleError`. Do not await a call of the same cellar inside `canEvict`: the answer waits at most three seconds, and then the object is kept. A `trustedNow` that throws or does not answer within three seconds is ignored for that pass.

**`EncryptionKeyMissingError` where 1.0.0 gave the stored bytes.** Once a 2.0.0 cellar with encryption has opened a bucket, a cellar without `encryption:` cannot read the encrypted objects of that bucket by mistake: `read`, `readStream`, `readRange`, `materialize`, `copy` and `move` of such an object throw `EncryptionKeyMissingError`, and `onNotice` says so once at each open. `head` and the listings answer with `encrypted: true`. The unencrypted objects of the bucket work as before, and `materialize(decrypt: false)` gives the stored bytes. In a cellar with encryption, `copy` and `move` of an encrypted object throw the same error when your app gives no wrapping key for one of the two places. 1.0.0 copied the stored bytes, which could leave a copy that its own key cannot decrypt.

**Objects that 1.0.0 copied or moved between partitions.** This concerns you only if your 1.0.0 cellar had `encryptByDefault: false` and you wrote some objects with `encrypt: true`, or if you used `Cellar.withBackends` with backends you wrapped yourself and a destination that had no encryption layer or one with `encryptByDefault: false`. A cellar with the default settings is not affected. In those setups `copyAcrossPartitions`, `moveAcrossPartitions` and `movePartition` decrypted an encrypted object and stored it in the destination **unencrypted**, and a move then deleted the encrypted original. 1.0.0 still labelled the object as encrypted, and its own calls disagreed about it: `read` gave the bytes, while `readStream`, `readRange` and `materialize` tried to decrypt them. The same state arose if your code passed the metadata from `head` to an unencrypted `write`. Such objects have been readable on the device by anything that can read the store's files or the browser's storage. 2.0.0 takes them for the unencrypted objects they are, in every call, and `head(...).encrypted` is `false` for them. So a `required` bucket refuses them with `UnencryptedObjectError`, and the other modes read them. To encrypt one, write it again with `encrypt: true`. In 2.0.0 a copy or a move of an encrypted object keeps it encrypted, or fails.

**Two streamed writes of one encrypted key** do not wait for each other: a streamed write holds no key while its stream runs, and the last commit wins, as on an unencrypted bucket. So a `delete` does not wait for a streamed write in progress either.

**`dispose` ends the calls in flight first.** `Cellar.dispose()` ends an `open()` that is running, which then throws `StateError`. It waits at most five seconds for the lifecycle work of all buckets together (and throws `LifecycleStopTimeoutError` if some does not stop), then disposes the backends that the cellar built, side by side, each within five seconds: ten seconds in all, for any number of buckets. The backends you gave to `Cellar.withBackends` are yours to dispose, and take their own time. A file system backend waits at most five seconds for its calls in flight; then it only ends what it began: a write from a stream closes its file and throws `StateError`, and a file call that has not come back ends by itself. An IndexedDB backend does not wait for calls in flight, and at most five seconds for the work it started itself, such as a sweep. Once `dispose` has begun, a call on the cellar throws `StateError`. On Windows, a store's folder cannot be deleted or moved until every backend you built is disposed.

**Enums, volumes and change events can grow.** A minor version may add a value to an enum, a subtype to `Volume` and a subtype to `CellarChange`. Give every `switch` over one a `default` or `_` branch. `Volume` and `CellarChange` are not sealed, so a `switch` expression over one does not compile without that branch. When a `switch` over an enum names every value of today, the analyzer reports the branch as unreachable: name only the values you treat in their own way. `MaterializedObject` and `StoredBytesReport` are closed, and a `switch` over them can name every subtype.

**Among objects of equal age no order is promised** for an eviction pass, and an object's age counts from the moment its write was called, not from its commit.

**A prefix delete keeps volumes.** `deletePrefix`, the empty prefix included, deletes objects only. Volumes under the prefix and everything in the reserved space stay where they are; `volumes.delete` removes a volume. `Cellar.clearBucket` clears the whole store through `BackendCapabilities.clearer` (`StoreClearer.clear()`), which removes every object and the whole reserved space, strangers included. On a backend without `clearer`, `clearBucket` removes the objects and the volumes it knows, and leaves the rest of the reserved space as it is.

**A prefix delete and a power cut, on the filesystem.** `deletePrefix` over a whole folder leaves that folder whole or gone after a power cut. A prefix that covers several folders or single files can be cut between them. A volume without a journal or a write barrier (FAT, exFAT, a network share) does not hold this.

**A handle keeps its bytes.** On the filesystem, a delete or a write of the key does not wait for a program that reads the handle, and the handle keeps the bytes it had.

**`clear` on the web does not wait for a blocked browser request.** Each volume removal waits at most one second for the browser to release it, and the removal still happens after that.

### Files on disk

This section is about native platforms. On web nothing here applies: IndexedDB always kept `aA` and `aa` apart.

In 1.0.0 the path of an object's file was its key. macOS, Windows and Android's shared storage treat `aA` and `aa` as one file, so on those systems a write of one key replaced the object of the other, with no error. Now every key has a file name of its own on every system: a capital is stored as `!` and the small letter, so `Photos/IMG_1.JPG` is the file `!photos/!i!m!g_1.!j!p!g`. The keys in your code stay as they are. These things change without a compile error:

**An interrupted 1.0.0 write reads correctly.** 1.0.0 stored an object's bytes and its metadata in two steps. Where a 1.0.0 write was interrupted between them, the metadata file is missing or is the previous object's. For every object whose metadata file 2.0.0 did not write, 2.0.0 looks at the first bytes to tell an encrypted object from an unencrypted one, as 1.0.0's `read` did, so these objects read correctly. In 1.0.0 `readStream`, `readRange`, `head`, `list`, `copy` and `materialize` went by the metadata file, so for such an object they gave the stored bytes, the stored size or an error; now they agree with `read`. This costs one small read for each such object in `head` and in a listing with information, until the object is written again (on a busy Mac, a listing with information of 10,000 objects that 1.0.0 wrote took 15 seconds instead of 3, and one `head` 2.3 milliseconds instead of 0.8; a store that 2.0.0 wrote costs what it did). An unencrypted object that 1.0.0 stored and whose bytes begin with your encryptor's header is taken for an encrypted one. The content type and the metadata of such an object may be those of the object before it; `onNotice` says so when the bytes prove it.

A cellar opened without `encryption:` cannot look at bytes. For an object with no metadata file it hands out the stored bytes; in a store that 1.0.0 wrote, that can be an encrypted object whose write was interrupted. A cellar opened without `encryption:` that moves such an object, or changes its metadata, records it as an unencrypted object. After that, a cellar with encryption reads it as unencrypted too, and gives you the encrypted bytes. So open a store that 1.0.0 wrote with its encryption and `encryptorFormat:` first, and do not move its objects or change their metadata without it.

If your 1.0.0 app read an encrypted object, added to it and wrote it back unencrypted with the metadata from `head`, a cellar without `encryption:` throws `EncryptionKeyMissingError` for that object although it is not encrypted, since only your encryptor can tell. To read it, open the cellar with its encryption and `encryptorFormat:`, and give the bucket an `encryptionMode` other than `required`, because the object is not encrypted.

**The first open takes longer, once.** The first operation on a bucket that 1.0.0 wrote renames every file whose key holds a capital letter, and every other operation waits for it. A Mac renames 20,000 objects in about 5 seconds; a slow phone needs longer. `onNotice` gets a message with the count before it starts, and then one every 5,000 renames. The count leaves out the metadata files, which are renamed too, so a later message can show more renames than the count. When the app is closed in the middle, the next open continues. A name that the system refuses to rename (the disk is full, another program has the file open) keeps its old name: you can read, list and delete that object, a write of it tries the rename again, and so does each later open. A bucket with only small letters in its keys renames nothing, unless a part of a key is a Windows device name (`con`, `nul`), ends in a dot or is longer than 245 characters.

**A store with keys inside `.cellar/` is not supported.** `.cellar` is now cellar's own folder in each bucket. 1.0.0 did not check a `keyPrefix`, or the keys of a `FileSystemBackend` used directly, so an app could write there. 2.0.0 does not list such an object, and can delete it. Move these objects to other keys with 1.0.0, before the first open of 2.0.0.

**Do not build `<root>/<name>/<bucket>/<key>` yourself.** Code that built that path by itself does not find the object any more: the root is `persistent`, `purgeable` or `noBackup` by the bucket's settings, a bucket named like a Windows device has an encoded folder, and a key's file name follows the store's rule. Use `materialize`, which gives you a path to open. The last part of that path is the last part of the key as you wrote it (`IMG_1.JPG`), with three exceptions. A part that is a Windows device name (`con`, `nul`), ends in a dot or is longer than 245 characters keeps its encoded name. A path under `/proc` ends in a number. On a filesystem that makes no hard links the path is the stored file's own, with its encoded name (`!i!m!g_1.!j!p!g`). Code that must work for every key takes the name and the extension from the key.

Before:
```dart before:filesOnDisk
nativeLib.open('${roots.support}/my_app/default/Photos/IMG_1.JPG');
```
After:
```dart after:filesOnDisk
final photo = await cellar.materialize('Photos/IMG_1.JPG') as MaterializedFile;
nativeLib.open(photo.path);
// When the library has closed the file:
await photo.dispose();
```

**A folder that people look into is no place for a store.** Some apps used a 1.0.0 store to hand files to a person or to another program, for example with `Cellar.atPath` on a download folder. The first open of 2.0.0 renames every file in it whose name holds a capital letter, a space or another character that a stored name spells out, also a file that cellar did not write. Do not open such a folder with 2.0.0. Keep your data in a folder of its own, and give a file away with `materialize`, or read it and write a copy to the folder yourself.

**A key must be spelled the same everywhere.** On macOS and Windows, 1.0.0 found the object `aA` when you asked for `AA`. Now `AA` is another key, and the read throws `ObjectNotFoundError`, as it always did on Linux, iOS and web. Search for keys that your code writes in one spelling and reads in another. Two keys that a 1.0.0 store had already merged into one file stay one object: the file does not say that there were two.

**A `keyPrefix` that ends in `/`, has `//` in it, or has a part that begins with a dot.** 1.0.0 accepted such a prefix, and the system took the empty parts out of the path: with `keyPrefix: 'user/'` the object `doc` was the file `user/doc`. 2.0.0 looks for another name, finds nothing and opens the bucket as if it was empty. The files stay where they are. Pass the prefix without the extra slash (`'user'`, `'a/b'`). For a part that begins with a dot (`.tenant`), rename its folder in the bucket to a name without the dot before the first open of 2.0.0, and pass that name. On web, where a key is only a text, keep the prefix exactly as it was.

**A key that ends in a dot, on Windows.** Windows drops the dots at the end of a file name, so 1.0.0 kept the object `v1.` in a file named `v1` and listed it as `v1`. An object with a content type or metadata is listed as `v1.` after the upgrade, since its metadata file still holds the full name; read it by that key, not by `v1`. An object with neither stays `v1`, as 1.0.0 listed it. The same goes for a folder in a key: `Mr./photo` stays `Mr/photo`. When in doubt, list the bucket and read by the keys you get.

**1.0.0 does not find these objects afterwards.** See [Going back to 1.0.0](#going-back-to-100). If a 1.0.0 build opens the store anyway, it does not find an object whose key holds a capital letter, and it does not delete it. What it writes is found by the next open of 2.0.0; where both wrote one key, the object that 1.0.0 wrote replaces the older one. Never run both versions on one store at the same time.

### Backends, leftovers and your own folder

**`Cellar.atPath`** — It is removed. In 1.0.0 the folder held one folder per partition, and the `name:` you gave was not part of any path. The default partition was in `<folder>/default`, so a 1.0.0 store opened with `Cellar.atPath(folder, name: 'exports')` is the folder `<folder>/default`. Build a `FileSystemBackend` for each partition, at `<folder>/<partition>`, and pass the map to `Cellar.withBackends`. If you had other partitions, map each one the same way: `image_cache` was `<folder>/image_cache`. Then `Cellar.withBackends` leaves the backends to you: dispose the cellar first, then each backend you built. For an encrypted bucket, wrap its backend in an `EncryptedBackend` with a `plaintextStore` of your own. If people or other programs use the files of the folder by their names, read [Files on disk](#files-on-disk) first: the first open renames them.

Before:
```dart before:atPath
final cellar = Cellar.atPath(
  '/var/lib/my_service/data',
  name: 'exports',
);
```
After:
```dart after:atPath
final backends = {
  'default': FileSystemBackend('/var/lib/my_service/data/default'),
};
final cellar = Cellar.withBackends(
  backends,
  defaultBucket: 'default',
);
await cellar.open();
// When you are done: await cellar.dispose(); then dispose each backend.
```

**`FileSystemBackend.sweepTombstones`** — It is gone. A backend runs its open sweep and applies its backup setting at its first operation by itself, and offers the sweep during a long run as `capabilities.leftovers`, a `LeftoverSweeper` with `sweep()`. When any bucket of a `Cellar` has a lifecycle rule, the cellar sweeps every bucket at each tick of the lifecycle timer. When none has, it sweeps a bucket beside a use of it, at most once an hour. Replace `backend.sweepTombstones()` with `backend.capabilities.leftovers!.sweep()`. An unfinished write that 1.0.0 left (a file whose name ends in `.cellar_write.` and 13 hexadecimal digits) is in no listing, and the first open removes it. On Windows it stays when no object is at its key, because 1.0.0 deleted the old object there before it put the new one in its place, so the file can be the only copy. `onNotice` then names the file and its key at each open. To look at it, copy the file while nothing has the store open: it holds the bytes of the object, whole or cut. To keep them, write them to that key, and the next sweep removes the file. On a store with no file locks, the open sweep removes the unfinished writes and the handles of every other instance, and a later sweep leaves them. With file locks, a sweep removes them only when a free lock shows that their instance is gone, or, when the lock file of that instance is missing, after 24 hours without a change.

**`BackendCapabilities`** — The class is new, and its full constructor requires `leftovers` as it requires every other field. `LeftoverSweeper` is exported from `package:cellar/backend.dart`. A backend of your own that sweeps nothing passes `leftovers: null`; one that sweeps passes a `LeftoverSweeper`; a decorator passes `inner.capabilities.leftovers` through. `BackendCapabilities.none()` sets it to null.

### Other renames

`StorageBackend.list` is gone, and so are the `list` and the `updateMetadata` of `FileSystemBackend`, `IndexedDbBackend` and `EncryptedBackend`: use `listPage` and `replaceMetadata` on them. `listPage` takes `withInfo`; when it is true each entry's `info` is what `head` answers for the object. A backend of your own deletes `list` and fills `info` with `fillInfo(page, head)`, or in its own pass when it has the information at hand. `Cellar.list` and `StorageScope.list` keep their names and list the same objects, `Cellar.list` now sorted by key, and a corrupt encrypted object is listed with its stored size, as `head` names the corruption.

Each name below has a new spelling and the same behaviour, unless the entry says otherwise. The analyzer finds every use.

**`FileNotFoundError`** — The stored thing is an object, so `FileNotFoundError` is `ObjectNotFoundError`, `CorruptedFileError` is `CorruptedObjectError` and `FileEncryptor` is `ObjectEncryptor`.

Before:
```dart before:renamedErrors
try {
  await cellar.read('photos/a');
} on FileNotFoundError {
  print('No such object.');
} on CorruptedFileError {
  print('The object is damaged.');
}
abstract class MyEncryptor implements FileEncryptor {}
```
After:
```dart after:renamedErrors
try {
  await cellar.read('photos/a');
} on ObjectNotFoundError {
  print('No such object.');
} on CorruptedObjectError {
  print('The object is damaged.');
}
abstract class MyEncryptor implements ObjectEncryptor {}
```

**`Cellar.updateMetadata`** — It is `replaceMetadata`, on `Cellar`, `StorageScope` and `StorageBackend`. It replaces all metadata, and `patchMetadata` merges. Rename it in your calls and in every backend and wrapper you write.

Before:
```dart before:updateMetadata
await cellar.updateMetadata('docs/report', metadata: {'v': '2'});
```
After:
```dart after:updateMetadata
await cellar.replaceMetadata('docs/report', metadata: {'v': '2'});
```

**`totalSize`** — `Cellar.totalSize(prefix)` is `storedBytes(prefix: prefix)` and `StorageScope.totalSize(prefix)` is `storedBytesUnder(prefix)`. The new calls walk the prefix a page at a time and count the bytes stored, which is more than the plain size for an encrypted object; see [Behaviour that changes without a compile error](#behaviour-that-changes-without-a-compile-error).

Before:
```dart before:totalSize
final scope = StorageScope(FileSystemBackend('/var/data/main'));
final total = await cellar.totalSize('docs/');
final scoped = await scope.totalSize('docs/');
```
After:
```dart after:totalSize
final scope = StorageScope(FileSystemBackend('/var/data/main'));
final total = await cellar.storedBytes(prefix: 'docs/');
final scoped = await scope.storedBytesUnder('docs/');
```

**`StorageScope.key`** — `key(path)` and `prefix(path)` of `StorageScope` are `backendKey` and `backendPrefix`. They return the key or prefix as the backend stores it, with the scope's `keyPrefix` in front. The positional parameters of `StorageScope` have new names too (`key`, `prefix`, `fromKey` and `toKey`), which changes none of your calls.

Before:
```dart before:scopeKey
final scope = StorageScope(FileSystemBackend('/var/data/main'), keyPrefix: 'user/u1');
final stored = scope.key('photos/a');
final storedPrefix = scope.prefix('photos/');
```
After:
```dart after:scopeKey
final scope = StorageScope(FileSystemBackend('/var/data/main'), keyPrefix: 'user/u1');
final stored = scope.backendKey('photos/a');
final storedPrefix = scope.backendPrefix('photos/');
```

**`BucketConfig(osBackup:)`** — `PartitionConfig` is `BucketConfig`, and its `osBackup` argument is `excludeFromBackup`, which is inverted: `true` keeps the bucket out of the system's backup, and the default is `false`. On a system that cannot leave a folder out, `onNotice` says so once. An exclusion that is already on the folder when you open with `true` becomes cellar's, and a later `false` takes it off. One that cellar has only met at opens with `false` is never touched. If 1.0.0 excluded a bucket from backup and you want it backed up now, open it with `excludeFromBackup: true` first, then with `false`.

`FileSystemBackend(osBackup:)` changed in the same way: it is `excludeFromBackup:`, inverted, and its default is `false`. `FileSystemBackend(os:)` is removed. It was for cellar's own tests, and no library exported its type.

Before:
```dart before:osBackup
PartitionConfig(osBackup: false);
FileSystemBackend('/var/data/main', osBackup: false);
```
After:
```dart after:osBackup
BucketConfig(excludeFromBackup: true);
FileSystemBackend('/var/data/main', excludeFromBackup: true);
```

**`StorageRoots.support`** and `StorageRoots.cache` — The arguments of `StorageRoots(support:, cache:)` are `persistent:` and `purgeable:`, and `noBackup:` is new and optional: a folder the system's backup skips.

When you add `StorageRoots.noBackup`, a bucket with `excludeFromBackup: true` that already has its folder under `persistent` (the `support` of 1.0.0) opens there, with all its objects. Cellar does not move it. A new bucket is made under `noBackup`. On iOS and macOS the bucket is left out of the backup in either place. On Android it stays in the backup until you move its folder, and `onNotice` says so at each open, with both paths.

To move the bucket, move the folder `<persistent>/<name>/<bucket>` to `<noBackup>/<name>/<bucket>` while no process has the store open, before you open the cellar. Take both paths from the notice, since a bucket named like a Windows device has an encoded folder name. From the next open the bucket is there, and the notice stops. If both folders exist, cellar opens the one under `noBackup`, and `onNotice` names the other.

When you change `Lifecycle.purgeable` of a bucket that has objects, cellar opens the bucket under the root the new setting names, as 1.0.0 did. The objects under the other root are not in the bucket. They stay on the disk, and `onNotice` names their folder at each open. To keep them, move the folder to the other root before the first open with the new setting. Do not change `purgeable` to false and add `noBackup` in one release: the bucket may then open on an older copy under `persistent`. Make the two changes in two releases, or move the folder first.

Before:
```dart before:storageRoots
StorageRoots(support: '/var/lib/my_app', cache: '/var/cache/my_app');
```
After:
```dart after:storageRoots
StorageRoots(persistent: '/var/lib/my_app', purgeable: '/var/cache/my_app');
```

**`Lifecycle.osManaged`** — The argument is `purgeable`. It says which folder holds the bucket: `StorageRoots.purgeable` when true, `StorageRoots.persistent` when false (or `StorageRoots.noBackup`, when you give it and the bucket has `excludeFromBackup: true`). What the system does with its cache folder is the platform's.

Before:
```dart before:osManaged
final rules = Lifecycle.cache(maxBytes: 100 * 1024 * 1024, osManaged: false);
```
After:
```dart after:osManaged
final rules = Lifecycle.cache(maxBytes: 100 * 1024 * 1024, purgeable: false);
```

**`Lifecycle(wipeOnOpen:)`** and the getter `Lifecycle.wipeOnOpen` — The argument and the getter are `clearOnOpen`. A bucket with `clearOnOpen: true` removes its objects every time `Cellar.open` runs, as `Lifecycle.scratch()` did in 1.0.0. A cellar with a `keyPrefix` removes only the objects under its prefix, as in 1.0.0, and the volumes under it.

Before:
```dart before:wipeOnOpen
final scratch = Lifecycle(wipeOnOpen: true);
```
After:
```dart after:wipeOnOpen
final scratch = Lifecycle(clearOnOpen: true);
```

**`Lifecycle.hasRules`** — It is no longer public. It was true when `maxBytes`, `maxAge` or `wipeOnOpen` was set. Test those fields yourself, with `clearOnOpen` in place of `wipeOnOpen`.

Before:
```dart before:hasRules
final active = Lifecycle.cache(maxBytes: limit).hasRules;
```
After:
```dart after:hasRules
final lifecycle = Lifecycle.cache(maxBytes: limit);
final active =
    lifecycle.maxBytes != null || lifecycle.maxAge != null || lifecycle.clearOnOpen;
```

**`ChunkedBackend`** — The class is removed, with `ChunkedManifest`; see [Part stores, removed names and new errors](#part-stores-removed-names-and-new-errors).

**`IndexedDbBackend(dbName:)`** — The argument is `databaseName:`.

Before:
```dart before:dbName
final web = IndexedDbBackend(dbName: 'my_app_main');
```
After:
```dart after:dbName
final web = IndexedDbBackend(databaseName: 'my_app_main');
```

**`IndexedDbBackend(chunkSize:)`** — The argument is removed. Drop it: a store written with any chunk size opens and is upgraded. `IndexedDbBackend` is no `ChunkedBackend` any more, so its members `backing`, `chunkSize`, `manifestFor` and `chunkKeyFor` are gone too.

Before:
```dart before:chunkSize
final web = IndexedDbBackend(dbName: 'my_app_main', chunkSize: 1024 * 1024);
```
After:
```dart after:chunkSize
final web = IndexedDbBackend(databaseName: 'my_app_main');
```

**`Cellar.close`** — `Cellar.close` and `MaterializedFile.release` are `dispose`, and the `release:` argument of a handle's constructor is `dispose:`. A second `dispose()` of either does nothing more.

Before:
```dart before:closeRelease
final handle = MaterializedFile(
  localPath: '/var/data/main/photos/a',
  key: 'photos/a',
  release: () async {},
);
await handle.release();
await cellar.close();
```
After:
```dart after:closeRelease
final handle = MaterializedFile(
  path: '/var/data/main/photos/a',
  key: 'photos/a',
  isSnapshot: false,
  dispose: () async {},
);
await handle.dispose();
await cellar.dispose();
```

**`Cellar.materialize(exclusive:)`** — The argument is `privateCopy:`, on `Cellar.materialize` and `StorageScope.materialize`, and every `ObjectMaterializer` takes it too. It asks for a copy of the object that you may change or delete, where `exclusive` read as a lock.

Before:
```dart before:materializeExclusive
final handle = await cellar.materialize('models/tiny', exclusive: true);
```
After:
```dart after:materializeExclusive
final handle = await cellar.materialize('models/tiny', privateCopy: true);
await handle.dispose();
```

**`Cellar`** — `Cellar` is `final` now, so a class of yours can neither extend nor implement it. So is every other class that 1.0.0 let you extend or implement:

- `CellarEncryption`, `Lifecycle`, `BucketConfig` (`PartitionConfig`), `StorageRoots`, `ObjectInfo`, `MaterializedFile`, `WriteOptions` and `StorageScope`;
- `FileSystemBackend`, `IndexedDbBackend` and `EncryptedBackend`: to change what one does, wrap it in a class that extends `ForwardingBackend` (see [Custom backends](#custom-backends));
- every error class: throw one of cellar's errors with your own error as its `cause`, or an exception type of your own.

The interfaces `StorageBackend`, `EncryptionKeyResolver` and `ObjectEncryptor` (`FileEncryptor`) are for you to implement, and `DisposeGuard` is for you to mix in, as before.

A fake for your tests is `memoryCellar()` from `package:cellar/testing.dart`: an in-memory cellar with the same methods, which your tests can open and use in place of the fake.

Before:
```dart before:fakeCellar
abstract class FakeCellar implements Cellar {
  // ... your fake's methods
}
```
After:
```dart after:fakeCellar
final cellar = memoryCellar();
await cellar.open();
```

### Going back to 1.0.0

Going back is not supported. On the filesystem a 1.0.0 build opens a store that 2.0.0 has written, but it gets some things wrong. On web it cannot open one:

- On the filesystem and on web there is no way back after the first open of 2.0.0. Ship every process and tab on 2.0.0 together.
- A 1.0.0 build does not find an object whose key holds a capital letter, and it does not delete it. What it writes is found by the next open of 2.0.0; where both wrote one key, the object that 1.0.0 wrote replaces the older one.
- Its `list('')` and `listKeys('')` show more than your objects, in a cellar with no `keyPrefix`: the files in cellar's own folder, as keys that begin `.cellar/`, and each object that has an encoded file name, under that name (`!photos/a`).
- Its `maxBytes` counts those entries too, the files of your volumes included, so a pass evicts more of your other objects to get under the limit. It cannot delete the entries themselves: each try fails with an `InvalidKeyError`, which `onEvictionError` gets, and nothing under `.cellar/` changes.
- For an encrypted object that 2.0.0 wrote, every read of a 1.0.0 build gives the stored, encrypted bytes, `head` gives the stored size, and nothing throws. A 1.0.0 build does not know the format.
- An encrypted object that a 1.0.0 build writes is read by a 2.0.0 cellar with `encryptorFormat:`, also in a store that 2.0.0 created.
- A 1.0.0 build that reads an object that `ChunkedBackendUpgrade` moved sees `cellar.carriedEtag` in its metadata.
- On web, a 1.0.0 build cannot open a database that 2.0.0 has upgraded. Its `open()` returns, and the first use throws a `StateError` with the browser's version error. Nothing in the database changes.
- Never run both versions on one store at the same time.

To go back, keep a copy of each store folder, or of the browser's database, taken before the first open of 2.0.0. Put that copy back, and run only the 1.0.0 build on it. Anything written to the store since the first open is lost with the copy.

### Renamed in 2.0.0

| Old | New | Why |
|:---|:---|:---|
| `PartitionConfig` | `BucketConfig` | The vocabulary is the object store's. |
| `defaultPartitionName` | `defaultBucketName` | The vocabulary is the object store's. |
| `Cellar(partitions:, defaultPartition:)` | `Cellar(buckets:, defaultBucket:)` | The vocabulary is the object store's. |
| `Cellar.defaultPartition` | `Cellar.defaultBucket` | The vocabulary is the object store's. |
| `partition:` on every data method | `bucket:` | The vocabulary is the object store's. |
| `copyAcrossPartitions` | `copy(fromKey, toKey, {bucket, toBucket})` | One verb for a copy; `toBucket` says where it lands. |
| `moveAcrossPartitions` | `move(fromKey, toKey, {bucket, toBucket})` | One verb for a move; `toBucket` says where it lands. |
| `fromPartition:` · `toPartition:` of `copyAcrossPartitions` and `moveAcrossPartitions` | `bucket:` · `toBucket:` | The source of a copy or a move is `bucket:`, as on every other data method. |
| `Cellar.wipePartition` | `Cellar.clearBucket` | The name for removing everything in a container is `clear`, as in Dart's `Map.clear`. |
| `movePartition(fromPartition:, toPartition:)` | `moveBucket(fromBucket:, toBucket:)` | The vocabulary is the object store's. |
| `partitionNames` | `bucketNames` | The vocabulary is the object store's. |
| `Cellar.fileSize` · `StorageScope.fileSize` | `head(key)?.size` | It answered 0 for a missing key, which a size cannot be; `head` answers null. |
| `Cellar.totalSize(prefix)` · `StorageScope.totalSize` | `Cellar.storedBytes(prefix: prefix)` · `StorageScope.storedBytesUnder` | The sum over a prefix is the same quantity as the bucket's stored bytes, so it is one method; it walks pages, so nothing holds every object at once. |
| `ChunkedManifest` · `ChunkedBackend` | removed | The chunk layer is gone; a store that caps a value implements `PartStore` and `PartStoreBackend`. See [Part stores, removed names and new errors](#part-stores-removed-names-and-new-errors). |
| `StorageScope.key` · `StorageScope.prefix` | `backendKey` · `backendPrefix` | The name says what comes back: the key as the backend stores it, with the scope's `keyPrefix` in front. |
| `Cellar.runLifecycleNow` | `runLifecycle` | One verb for running a pass. |
| `MaterializedFile.localPath` | `MaterializedFile.path` after a `switch` · `uri` (every platform) | A Blob URL is no path. |
| `EncryptedBackend(decryptCache:)` | `EncryptedBackend(plaintextStore:)` | It keeps a copy only while a handle is held; it is not a cache. |
| the `decrypt-cache` and `decrypt-fresh` metadata values | no metadata value | The same reason; a decrypted handle carries no name of its own. |
| `FileNotFoundError` | `ObjectNotFoundError` | One word for the stored thing: object. |
| `CorruptedFileError` | `CorruptedObjectError` | One word for the stored thing: object. |
| `CorruptedMetadataError` | `CorruptedRecordError` | It is thrown for a record that cellar keeps; "metadata" is the caller's map. |
| `FileEncryptor` | `ObjectEncryptor` | One word for the stored thing: object. |
| `updateMetadata` | `replaceMetadata` | It replaces all metadata; `patchMetadata` merges. |
| `PartitionConfig(osBackup:)` · `FileSystemBackend(osBackup:)` | `excludeFromBackup:` | It says what `true` does; the value is inverted. |
| `StorageRoots(support:, cache:)` | `StorageRoots(persistent:, purgeable:)` | The names say what the system may do with each folder. |
| `Lifecycle.osManaged` | `Lifecycle.purgeable` | It says whether the bucket is under `StorageRoots.purgeable`; what the system does with its cache is the platform's. |
| `ChunkedBackend(backing:)` · `ChunkedBackend.backing` | removed | The class is gone; `ChunkedBackendUpgrade(oldStore:, current:)` reads a 1.0.0 chunk stack once. |
| `IndexedDbBackend(dbName:)` | `databaseName:` | The argument names the database, as the other web calls do. |
| `Cellar.close` | `Cellar.dispose` | `dispose` gives a resource back for good and may be called twice; `close` is for a stream. |
| `MaterializedFile.release` · `release:` of its constructors | `dispose` · `dispose:` | The same verb as the rest of the package. |
| `Lifecycle.wipeOnOpen` | `Lifecycle.clearOnOpen` | One verb per concept: `clear` removes every object and keeps the container, as `Map.clear` does. |
| `materialize(exclusive:)` | `materialize(privateCopy:)` | "exclusive" reads as a lock; the need is a private copy of the object. |
| `Cellar(onEvictionError:)` · `EvictionErrorCallback` | `onLifecycleError:` · `void Function(LifecycleFailure)` | It hears of every failure of a lifecycle pass, not only of an eviction. |
| `package:cellar/cellar_lowlevel.dart` | `package:cellar/backend.dart` | "lowlevel" names a level and is not a word; the library is named for its need. |
