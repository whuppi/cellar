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

2.0.0 renames the vocabulary to the object store's own words, changes one method every custom `ObjectEncryptor` implements, and changes what a failed read or write throws. Stored data is not touched: every directory name, IndexedDB database and store name, metadata key and sidecar filename reads byte-for-byte as before, so no data migration runs. Ten ideas changed shape:

1. [Buckets](#buckets): a partition is a bucket, and a stored thing is an object.
2. [Encryptors](#encryptors): `decryptChunk` takes a required `isFinalChunk`.
3. [Web write errors](#web-write-errors): a failed web write throws `WriteError`, not `StateError`.
4. [Storage errors](#storage-errors): a failed filesystem operation throws a `StorageError`, not a `FileSystemException`, and a failed web read throws `ReadError`, not `StateError`.
5. [Metadata](#metadata): an encrypted object's metadata no longer holds cellar's own names, `ObjectInfo.encrypted` replaces them, and a write that uses one of those names throws.
6. [Keys](#keys): a write refuses a key that names one of cellar's own files, and a key that would be both an object and a folder of objects.
7. [Custom backends](#custom-backends): `StorageBackend` has a new member, `capabilities`, and `delete` and `replaceMetadata` take `ifMatch`.
8. [Lifecycle](#lifecycle): `runLifecycleNow` is `runLifecycle`.
9. [Materialized files](#materialized-files): `MaterializedFile.localPath` is `path` of a `MaterializedFile` on native and `uri` on every platform.
10. [Other renames](#other-renames): the stored thing is an object (`FileNotFoundError`, `CorruptedFileError`, `FileEncryptor`), and `updateMetadata`, `totalSize`, `StorageScope.key` and `prefix`, `Lifecycle.osManaged`, `ChunkedBackend(backing:)`, `IndexedDbBackend(dbName:)`, `Cellar.close` and `MaterializedFile.release` have new names.

How to migrate: update the dependency, run `dart analyze`, and fix each error with the entry for its idea below. A name the analyzer cannot find is in [Renamed in 2.0.0](#renamed-in-200).

The snippets assume a `bytes`, a `photoBytes` and a `coverBytes` (each a `Uint8List`), a `roots` (a `StorageRoots`), a `cellar` and a `myEncryptor` of the types in the cellar API, and a `nativeLib` of your own that opens a file by its path.

### Buckets

**`PartitionConfig`** — A named category of data is a bucket: `PartitionConfig` is `BucketConfig`, the `partitions:` and `defaultPartition:` arguments of the `Cellar` constructors are `buckets:` and `defaultBucket:`, and the `partition:` argument of every data method is `bucket:`. `defaultPartitionName` is `defaultBucketName`.

Before:
```dart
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
```dart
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

**`copyAcrossPartitions`** — Copying to another bucket is `copy` with `toBucket:`, and moving to another bucket is `move` with `toBucket:`: the source bucket is `bucket:`, as on every other data method, and a `toBucket:` that is null or the same bucket is the copy or move inside one bucket. `wipePartition` and `movePartition` take the bucket spelling, `wipeBucket` and `moveBucket`.

Before:
```dart
await cellar.copyAcrossPartitions(
  fromPartition: 'main',
  fromKey: 'photos/a',
  toPartition: 'image_cache',
  toKey: 'thumb/a',
);
await cellar.wipePartition('image_cache');
```
After:
```dart
await cellar.copy('photos/a', 'thumb/a', bucket: 'main', toBucket: 'image_cache');
await cellar.wipeBucket('image_cache');
```

**`fileSize`** — There is no method for the size of one stored thing: read it from `head`. `totalSize(prefix)` is `storedBytes(prefix: prefix)`.

Before:
```dart
final size = await cellar.fileSize('docs/report');
```
After:
```dart
final size = (await cellar.head('docs/report'))?.size;
```

**`partitionNames`** — The getters that listed or named the categories take the bucket spelling.

Before:
```dart
final names = cellar.partitionNames;
final fallback = cellar.defaultPartition;
```
After:
```dart
final names = cellar.bucketNames;
final fallback = cellar.defaultBucket;
```

### Encryptors

**`ObjectEncryptor.decryptChunk`** — The method takes a required named argument, `isFinalChunk`, which says whether the chunk is the file's last. An encryptor whose chunk authentication covers finality (the STREAM construction, as in age and Tink's Streaming AEAD) needs it to verify a chunk at all; any other encryptor can ignore it. `EncryptedBackend` now passes it, so a truncated encrypted file fails to decrypt instead of reading as a short file.

Before:
```dart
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
```dart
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

### Web write errors

**`WriteError`** — A write, delete, copy or metadata change that fails in the browser throws a `WriteError`, and a `StorageFullError` (a kind of `WriteError`) when the origin's storage is full. In 1.0.0 every such failure was a `StateError` with a message. The code compiles unchanged, so the compiler will not point at it: search for a `StateError` caught around a web write.

Before:
```dart
try {
  await cellar.write('photos/a', bytes);
} on StateError catch (e) {
  print('Could not save: ${e.message}');
}
```
After:
```dart
try {
  await cellar.write('photos/a', bytes);
} on StorageFullError {
  print('Storage is full. Free some space and try again.');
} on WriteError catch (e) {
  print('Could not save: ${e.cause}');
}
```

### Storage errors

**`StorageError`** — Every failure of a cellar call is now one of the `StorageError` types, on every platform. In 1.0.0 a failed filesystem operation (a full disk, a refused permission, a failed flush, a read error) surfaced as the `FileSystemException` that `dart:io` threw, and a failed web read as a `StateError`. Now a failed write, delete, copy or metadata change throws `WriteError` (`StorageFullError` when the disk is full or over its quota), and a failed read, `head`, `exists`, `list` or `materialize` throws `ReadError`. The original exception is in `cause`. A missing key is still `ObjectNotFoundError`, and copying a missing key on the filesystem now throws it too, naming the source key. The code compiles unchanged, so the compiler will not point at it: search for a `FileSystemException` or a `StateError` caught around a cellar call.

Before:
```dart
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
```dart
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

`StorageError` is sealed, so a `switch` over it that has no default branch no longer compiles until it handles `ReadError`:

```dart
final text = switch (error) {
  ObjectNotFoundError() => 'not found',
  ReadError() => 'could not read',
  WriteError() => 'could not write', // also covers StorageFullError
  // ... every other StorageError type
};
```

A `StateError` that reports using a closed cellar, and an `ArgumentError` for a wrong argument, are programmer errors and are still thrown as they were.

### Metadata

**`ObjectInfo`** — `ObjectInfo.metadata` holds exactly what you wrote. In 1.0.0 an encrypted object's metadata also held cellar's own `encrypted` and `originalSize`; they are gone from it, and `ObjectInfo.encrypted` says whether the object is stored encrypted. `head` and `list` already reported the plain size of an encrypted object in `size`, so `originalSize` needs no replacement. The `encrypted` argument of the `ObjectInfo` constructor is required: a custom `StorageBackend` passes `encrypted: false`, since only the encryption layer knows otherwise. The code compiles unchanged unless it builds an `ObjectInfo`, so search for `metadata['encrypted']` and `metadata['originalSize']`.

Before:
```dart
final info = await cellar.head('docs/report');
final sealed = info!.metadata['encrypted'] == 'true';
final plainSize = int.parse(info.metadata['originalSize']!);
```
After:
```dart
final info = await cellar.head('docs/report');
final sealed = info!.encrypted;
final plainSize = info.size;
```
A custom backend:
```dart
return ObjectInfo(
  key: key,
  size: size,
  lastModified: modified,
  encrypted: false,
);
```

**`generation`** — Five metadata names are cellar's own: `generation`, `chunkCount`, `totalSize`, `encrypted` and `originalSize`, and so is every name that begins `cellar.`. A write, `replaceMetadata` or `patchMetadata` that uses one now throws an `ArgumentError` naming it, on every platform. In 1.0.0 the write went through, and a caller's `generation` on a large object, or a caller's `encrypted`, could make the object unreadable. The stored spellings are unchanged, so no stored data needs a migration; rename a key of your own that uses one of these names, and rewrite the objects that hold it. `validateMetadata` runs the same check on a map before you write it.

Before:
```dart
await cellar.write('docs/report', bytes, metadata: {'generation': '3'});
```
After:
```dart
await cellar.write('docs/report', bytes, metadata: {'revision': '3'});
```

### Keys

**`x.meta.json`** — On the filesystem cellar keeps three kinds of file beside your objects: the metadata of an object `x` in `x.meta.json`, the file a write fills before it replaces the object in a name that contains `.cellar_write.`, and the file a Windows delete leaves in a name that contains `.cellar_tombstone.`. A key with a segment that ends in `.meta.json` or contains one of the two markers could be overwritten by one of those files, and a listing hides it. Now a write, copy, move or metadata change onto such a key (and a volume key too) throws `InvalidKeyError` naming the segment, on every platform. Reading, `head`, `exists`, deleting and listing do not refuse such a key, so an object that an earlier version stored under one on web stays readable and deletable. On the filesystem such an object was already unreachable by listing, because a listing hides cellar's own files. The code compiles unchanged: search for keys that end in `.meta.json`.

Before:
```dart
await cellar.write('exports/data.meta.json', bytes);
```
After:
```dart
await cellar.write('exports/data-meta.json', bytes);
```

**`KeyConflictError`** — An object lives at its key, so a key cannot be both an object and the folder of other objects. On the filesystem, `a` is a file and `a/x` needs a folder named `a`: one of them could never be written. Web stored both. Now every platform refuses the second write with a `KeyConflictError` that carries `key` and `conflictsWith`, and nothing is written. Overwriting an object is never a conflict, and a key is free again once the object that stood in its way is deleted. A store that already holds both `a` and `a/x` on web (written by 1.0.0) keeps working for both keys: you can read, list, overwrite and delete each. Only a new key that would join the conflict (`a/y` while `a` and `a/x` exist) is refused. The code compiles unchanged unless a `switch` over `StorageError` has no default branch: it needs a `KeyConflictError` case. Search for keys of one object that are a prefix, by `/`, of the key of another.

Before:
```dart
await cellar.write('albums/summer', coverBytes);
await cellar.write('albums/summer/1', photoBytes); // worked on web, WriteError on a phone
```
After:
```dart
await cellar.write('albums/summer/cover', coverBytes);
await cellar.write('albums/summer/1', photoBytes);
```

A custom `StorageBackend` throws `KeyConflictError` in `write`, `writeStream` and `copy` when the key's ancestor is an object or the key is the folder of an object, and `StorageBackendConformance` from `package:cellar/testing.dart` checks that. A custom `ChunkStore.applyAtomically` takes four more optional arguments, `absent`, `noManifestUnder`, `unlessExists` and `writtenAt`; see its documentation. `writtenAt` maps a key among the puts to the time its record is stored as written, instead of the time of the step: the chunk layer passes it when it moves an object, so the object keeps the time it was written, and a key that is not among the puts is an `ArgumentError`. A backing that offers a chunk store and ignores `writtenAt` makes a move stamp the destination with the time of the move; a backing that offers none is moved by a copy and a delete, and takes the time of the copy.

### Custom backends

**`StorageBackend`** — The interface has a new abstract member, `capabilities`, a `BackendCapabilities` value that says what the backend can do beyond the contract: today, host volumes (`volumes`), offer the chunk layer atomic record steps (`chunkStore`), move an object to another key as one step of its store, keeping the time it was written (`mover`, an `ObjectMover`), report the stored bytes of its objects (`storedBytes`), check conditions (`conditions`, a bool), count the commits of other instances (`otherWriters`), check one object's stored bytes against a checksum kept with it (`verifier`, an `ObjectVerifier`), hand out a platform-local handle of an object (`materializer`, an `ObjectMaterializer`) and read or request the persistence of the storage its bytes live in (`persistence`, a `PersistencePermission`). Each field but `conditions` is the object to call, or null. A method of `StorageBackend` works on every backend; what a backend may lack is one of these fields, and a call that needs a missing one throws `CapabilityMissingError`. A backend that offers nothing extra answers `BackendCapabilities.none()`: `volumes: null`, `chunkStore: null`, `mover: null`, `storedBytes: null`, `conditions: false`, `otherWriters: null`, `verifier: null`, `materializer: null` and `persistence: null`. A backend that wraps another builds its value from the inner backend's with the full constructor, whose fields are all required: pass `null` for `volumes` and `chunkStore` unless your wrapper offers them itself, and `mover`, `storedBytes`, `conditions`, `otherWriters`, `verifier`, `materializer` and `persistence` as the paragraphs below say, `inner.capabilities.<field>` only where they allow it. When cellar adds a capability later, your wrapper stops compiling until you decide whether to offer it. Extend `ForwardingBackend` to wrap a backend without writing the forwarding; it offers nothing until you override `capabilities`, and its `dispose()` leaves the inner backend to whoever built it.

Before:
```dart
class CountingBackend implements StorageBackend {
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
```dart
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
A backend that implements the interface itself adds the member:
```dart
@override
BackendCapabilities get capabilities => const BackendCapabilities.none();
```
A wrapper that keeps its inner backend's capabilities, because it changes no byte a capability depends on:
```dart
@override
BackendCapabilities get capabilities => BackendCapabilities(
  volumes: inner.capabilities.volumes,
  chunkStore: inner.capabilities.chunkStore,
  mover: inner.capabilities.mover,
  storedBytes: inner.capabilities.storedBytes,
  conditions: inner.capabilities.conditions,
  otherWriters: inner.capabilities.otherWriters,
  verifier: inner.capabilities.verifier,
  materializer: inner.capabilities.materializer,
  persistence: inner.capabilities.persistence,
);
```
**`persistence`** is a `PersistencePermission` (`state()` and `request()`, each answering a `StoragePersistence`) that says whether the system may delete the bytes of the storage your backend writes to without asking, or null when your backend cannot tell where its bytes live. Pass `persistence: null` unless your backend writes to a store whose system keeps such a rule (a browser origin, a cache folder). Pass `inner.capabilities.persistence` in a wrapper: it does not change where the bytes live.

**`verifier`** is an `ObjectVerifier` (`Future<VerifyOutcome> verify(String key)`) that reads the stored bytes of an object once and compares them with a checksum kept with it, or null when your backend keeps none. Pass `verifier: null` unless you keep a checksum of the bytes you store. Pass `inner.capabilities.verifier` only when your wrapper stores the inner backend's bytes as they are, since the checksum is of what the inner backend holds: a wrapper that changes the stored bytes (compression, say) passes `null`. `verify` answers `VerifyOutcome.noChecksum` for an object that has none, `VerifyOutcome.verified` when the bytes match, and throws `ObjectNotFoundError` for a missing key and `CorruptedObjectError` for a mismatch.

**`otherWriters`** is an `OtherWriters` that says whether another instance (a tab, a process, an isolate) has changed the store since a number it gave earlier. Pass `otherWriters: null` when your backend cannot tell, and the lifecycle runner then trusts the reports of this instance alone, as it does for a store with one writer. Pass `inner.capabilities.otherWriters` when your wrapper's commits are the inner backend's. A backend of your own that can count the commits of every instance (a shared counter raised inside each commit of an object, never by a put of a chunk) implements `OtherWriters` (`mark`, `settle`) and offers itself; the documentation of `OtherWriters` states what a mark must and must not move.

**`storedBytes`** is a `StoredBytesReporter` that says what the backend did to the stored bytes of its objects, or null when it says nothing (a caller must then walk the listing to know a total). Pass `storedBytes: null` for a backend that reports nothing. Pass `inner.capabilities.storedBytes` only when your wrapper's own listing names the same keys with the same sizes as the inner backend's, since a report speaks of what `listPage` would answer. A backend of your own that wants to report builds a `StoredBytesEmitter`, gives notice with `changing(key, before: …)` inside the key's commit queue before the first step that changes a listing, closes every notice with `changed(key, before: …, after: …)` (equal sizes when nothing changed) or `unknown(prefix)` on every path, calls `unknown(prefix)` before and after a change it does not measure, and offers the object as `storedBytes`; the documentation of `StoredBytesReporter` states the rules of a report.

**`mover`** is an `ObjectMover`, or null. Pass `mover: null` and `StorageScope.move` keeps copying the object and then deleting the source, which is what it did before. Pass `inner.capabilities.mover` only when moving through your wrapper gives the same result as moving through the inner backend: the inner mover is called with the keys as they are, and your wrapper never sees the call. A wrapper that stores an object under a name derived from its key (as a chunk layer does) passes `mover: null`. A backend that can rename an object implements `ObjectMover` (`Future<void> move(String sourceKey, String destKey)`, whose documentation states the promise: the destination holds the object with its content type, metadata and last-modified time and the source none, a crash leaves the source or both and never neither, a missing source is a `ObjectNotFoundError`, and the key rule applies to the destination) and offers itself as `mover: this`; `StorageBackendConformance` from `package:cellar/testing.dart` then checks it.

**`materialize`** is no method of `StorageBackend` any more: a backend that cannot hand out a handle (an in-memory store, a remote store) had to throw from it, which nothing could check. It is `ObjectMaterializer.materialize`, offered as `capabilities.materializer`, an `ObjectMaterializer` or null. A backend of your own that hands out handles implements `ObjectMaterializer`, keeps its method and offers itself; a backend that threw from `materialize` deletes the method and passes `materializer: null`. A wrapper passes `inner.capabilities.materializer` only when its objects keep the inner backend's keys and bytes, since the handle is of what the inner backend stores; an extension of `ForwardingBackend` no longer forwards `materialize`, so it passes the inner one through in its `capabilities`. `Cellar.materialize` and `StorageScope.materialize` keep their signatures and throw `CapabilityMissingError` for `materializer` over a stack that offers none. A decrypt cache you give an `EncryptedBackend` must offer a materializer, or the constructor throws `ArgumentError`.

Before:
```dart
class MyFileBackend implements StorageBackend {
  @override
  Future<MaterializedFile> materialize(
    String key, {
    bool decrypt = true,
    bool exclusive = false,
  }) async => /* a file of the object */;

  @override
  BackendCapabilities get capabilities => const BackendCapabilities.none();
}

class MyRemoteBackend implements StorageBackend {
  @override
  Future<MaterializedFile> materialize(
    String key, {
    bool decrypt = true,
    bool exclusive = false,
  }) => throw UnsupportedError('a remote store has no file');
}
```
After:
```dart
class MyFileBackend implements StorageBackend, ObjectMaterializer {
  @override
  Future<MaterializedFile> materialize(
    String key, {
    bool decrypt = true,
    bool exclusive = false,
  }) async => /* a file of the object */;

  @override
  BackendCapabilities get capabilities => BackendCapabilities(
    volumes: null,
    chunkStore: null,
    mover: null,
    storedBytes: null,
    conditions: false,
    otherWriters: null,
    verifier: null,
    materializer: this,
    persistence: null,
  );
}

class MyRemoteBackend implements StorageBackend {
  // No materialize: the capability is absent, and a call that needs it
  // throws CapabilityMissingError.
  @override
  BackendCapabilities get capabilities => const BackendCapabilities.none();
}
```

**Conditions** — `delete` and `replaceMetadata` of `StorageBackend` take a new optional named parameter, `ifMatch`, and `WriteOptions` carries `ifAbsent` and `ifMatch` for a write. The `conditions` field of `BackendCapabilities` is true when the backend checks a condition as part of the change itself, so that no other change of the key lands between the check and the change, and gives every `ObjectInfo` an `etag`; false otherwise. A backend that has no conditions answers `conditions: false`, returns null etags, and must throw `CapabilityMissingError` (with `capability: 'conditions'` and the key) when a call carries `ifAbsent` or `ifMatch`, before it changes anything. It must never do the call without the condition. A backend that has them throws `PreconditionFailedError` (the `key`, the etag `expected`, the etag `actual` or null for no object) when the condition does not hold, also for `delete` and `replaceMetadata` of a key that holds no object, and changes nothing. A wrapper passes the three through to its inner backend and answers the inner backend's `conditions`. `CapabilityMissingError` is an `Error`, not a `StorageError`: it is a mistake of the calling code, so `on StorageError` does not catch it, and a caller who needs conditions asks `capabilities.conditions` first.

**A chunk store of your own** (`ChunkStore`, offered as `capabilities.chunkStore`) gives every record an etag and answers `conditions: true`: `ChunkedBackend` throws an `ArgumentError` for a backing that offers a chunk store and answers `conditions: false`. Two members carry the check that lets the chunk layer hold every change to the manifest it decided from. `applyAtomically` takes `Map<String, String?> unchanged`: each record key named must have exactly that etag when the step runs, and a null value means the key must have no record. Check it inside the step, before the key rule and before anything of the step is visible, and fail the whole step with `PreconditionFailedError(recordKey, expected: <the etag given>, actual: <the etag now, or null>)` when one differs; no record changes. `changeMetadata` takes `{String? ifMatch}`: the record must have that etag, checked inside the step; another etag, or no record, is `PreconditionFailedError` (`actual: null` when there is no record), and with no `ifMatch` a missing record stays `ObjectNotFoundError`. A put and a metadata change give the record an etag no record has had; a delete of a key with no record is still not an error.

`ChunkStore.applyAtomically` also takes `List<String> present`: every record key named must have a record when the step runs. The chunk layer names the chunk records a streamed write or a move put, so a prefix delete that removed one of them (from this tab or another) fails the commit instead of leaving a manifest over chunks that are gone. Check it inside the step, after `unchanged` and before the key rule and before anything is visible, and fail the whole step with `ObjectNotFoundError(recordKey)` for the first record that is missing; no record changes. IndexedDB answers it with one `getAllKeys` over the range from the smallest to the largest name.
```dart
@override
Future<void> applyAtomically({
  required Map<String, ({Uint8List bytes, WriteOptions options})> puts,
  required List<String> deletes,
  List<String> absent = const [],
  String? noManifestUnder,
  String? unlessExists,
  Map<String, DateTime> writtenAt = const {},
  Map<String, String?> unchanged = const {},
  List<String> present = const [],
}) async {
  // In your step, before anything is visible:
  for (final MapEntry(:key, value: expected) in unchanged.entries) {
    final actual = await versionOf(key); // null when the record is absent
    if (actual != expected) {
      throw PreconditionFailedError(key, expected: expected, actual: actual);
    }
  }
  for (final record in present) {
    if (!await hasRecord(record)) throw ObjectNotFoundError(record);
  }
  // ...then the key rule, then the puts and the deletes.
}
```

Before:
```dart
@override
Future<void> delete(String key) => inner.delete(key);

@override
Future<void> updateMetadata(
  String key, {
  String? contentType,
  Map<String, String> metadata = const {},
}) => inner.updateMetadata(key, contentType: contentType, metadata: metadata);
```
After, for a backend that has no conditions:
```dart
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
```
and in `write` and `writeStream`, the same throw when `options.ifAbsent || options.ifMatch != null`. A wrapper forwards `ifMatch: ifMatch` in both calls.

**`StorageBackend.listPage`** — The interface has a second new abstract member, `listPage(prefix, {cursor, limit})`: at most `limit` objects whose key begins with `prefix`, as a `ListPage` of `ObjectEntry` values (key, stored bytes, last-modified time), and a cursor that continues the walk, null when it is complete. A page promises no order and reads no metadata; an object that exists for the whole walk is returned once. A `limit` below 1, or a cursor you did not make for that prefix, is an `ArgumentError`. A decorator that extends `ForwardingBackend` already forwards it; one that hides or renames keys overrides it beside `list`.

A minimal body for a small in-memory backend, whose cursor is the last key it returned:
```dart
@override
Future<ListPage> listPage(
  String prefix, {
  String? cursor,
  required int limit,
}) async {
  if (limit < 1) throw ArgumentError.value(limit, 'limit', 'must be at least 1');
  final keys = [
    for (final key in _data.keys)
      if (key.startsWith(prefix) && (cursor == null || key.compareTo(cursor) > 0))
        key,
  ]..sort();
  final page = keys.take(limit).toList();
  return ListPage(
    entries: [
      for (final key in page)
        ObjectEntry(
          key: key,
          storedBytes: _data[key]!.length,
          lastModified: _written[key]!,
        ),
    ],
    cursor: keys.length > page.length ? page.last : null,
  );
}
```
This one does not check that the cursor starts with `prefix`; a backend whose cursor is more than a key should refuse one it cannot read.

### Lifecycle

**`runLifecycleNow`** — The method that runs a lifecycle pass on demand is `runLifecycle`. With no argument it does what `runLifecycleNow` did: a pass for every bucket that has a `maxAge` or `maxBytes`, and nothing when none has. Its new `bucket:` argument runs the pass of one bucket, and throws an `ArgumentError` for a name that is not a bucket and for a bucket that has neither rule.

Before:
```dart
await cellar.runLifecycleNow();
```
After:
```dart
await cellar.runLifecycle();
await cellar.runLifecycle(bucket: 'image_cache');
```

**Keeping a limit as you write** — If you listed a bucket after every write to keep it under a size, set `enforceOnWrite` on its `Lifecycle` instead. A write that takes the bucket over `maxBytes` starts a pass at once and does not wait for it; a write under the limit makes no listing. A pass evicts down to `evictTo`, which is nine tenths of `maxBytes` unless you set it, so one walk makes room for many writes. Set `evictTo` equal to `maxBytes` to evict only down to the limit. `Cellar.open` throws `ArgumentError` for `enforceOnWrite` or `evictTo` without `maxBytes`, and `CapabilityMissingError` for `storedBytes` when the bucket's backend reports none (a backend of your own without `capabilities.storedBytes`).

Before:
```dart
await cellar.write(key, bytes);
if (await cellar.totalSize('') > limit) await cellar.shrinkTo(limit);
```
After:
```dart
// 'image_cache': BucketConfig(lifecycle: Lifecycle.cache(maxBytes: limit, enforceOnWrite: true))
await cellar.write(key, bytes);
```

**Keeping what is read** — A pass evicts the oldest written object first, read or not, unless you set `order: EvictionOrder.unreadFirst` on the `Lifecycle`. Then a `read`, `readStream`, `readRange` or `materialize` marks the key in memory, and a marked object is kept for two turnovers of the bucket while the oldest unread ones go. If you rewrote an object to keep it young, set the order instead. A bucket with `unreadFirst` or `enforceOnWrite` also keeps a small record beside its objects, under a name no key can use; no listing, size or report shows it, and `deletePrefix('')` removes it. A custom `StorageBackend` needs nothing, but must accept the key `.cellar-state` and store it as an object.

Before:
```dart
await cellar.write(key, bytes); // again, so the object counts as new
```
After:
```dart
// 'image_cache': BucketConfig(lifecycle: Lifecycle.cache(maxBytes: limit, order: EvictionOrder.unreadFirst))
await cellar.read(key);
```

**Reading the size of a bucket** — `cellar.storedBytes()` answers the stored bytes of a bucket, the quantity `maxBytes` limits. After the first call it needs no listing, since the backend reports every change, until another instance (a tab, a process) writes to the same store: the next call then lists again; `storedBytes(prefix: '')` walks the bucket's pages each time and keeps no total.

### Materialized files

**`MaterializedFile.localPath`** — One string held a filesystem path on native and a Blob URL on web. Now `materialize` returns a `MaterializedObject`, which is exactly one of two types: a `MaterializedFile` on native, whose `path` is the filesystem path and is never null, and a `MaterializedUri` on web. Both have `uri`, where the bytes are on every platform: a `file:` URI on native, a `blob:` URL on web. Give `path` to native code that opens a file, never a path built from `uri`, whose text is percent-encoded, and give `uri` to anything that takes a URL. The new `isSnapshot` says whether you hold a copy that stays as it is until `dispose`, or a file the store still owns, which a write of the key can change and a delete can remove. A second `dispose()` does nothing more.

Before:
```dart
final handle = await cellar.materialize('models/tiny');
nativeLib.load(handle.localPath);
```
After:
```dart
final handle = await cellar.materialize('models/tiny');
switch (handle) {
  case MaterializedFile(:final path):
    nativeLib.load(path);
  case MaterializedUri():
    throw StateError('no file on this platform');
}
```

**The path of a shared `materialize` on the filesystem** — In 1.0.0 `materialize(key)` returned the stored file's own path. Now it returns a hard link of that file under `.cellar/handles/` of the bucket, with `isSnapshot` true. A write, a delete or an eviction of the key no longer changes or removes what the handle names, and on Windows a program that holds the path open no longer makes a write or a delete of the key fail. `dispose()` now removes the link, so do not keep the path or use it after `dispose()`. Code that took the path as the key's own file, to compare it with a path it computed, to write to it or to read it after a delete, must read through the handle and `dispose` it. A handle's path may be under `/proc` and have no file name, so read `isSnapshot`, not the shape of the path. A filesystem that makes no hard links (FAT, exFAT) still answers the stored file's own path, with `isSnapshot` false and a dispose that does nothing; on Android and Linux it answers the path of an open descriptor instead.

On Windows the `path` of a `MaterializedFile` and of a `VolumeDirectory` now uses backslashes throughout, where it held `/` after the root: code that compared such a path with a string built with `/`, or split it at `/`, must compare with `Uri.file` or split with the system's separator.

A backend of your own builds the value with the constructor of one of the two types, `MaterializedFile(path:, key:, isSnapshot:, dispose:)` for a file of this device or `MaterializedUri(uri:, key:, isSnapshot:, dispose:)` for something only a URI names; the constructor that took `localPath` is gone. `ObjectMaterializer.materialize` returns a `MaterializedObject`, and a backend may declare the narrower type it makes.

### Behaviour that changes without a compile error

A `maxBytes` limit counts the bytes a bucket stores, where 1.0.0 counted the length a read returns. The two differ for an encrypted object, which stores a header and a check on each chunk beside its bytes, so an encrypted bucket now starts evicting at a smaller total of plain bytes. Nothing fails to compile.

`storedBytes(prefix: prefix)` counts the bytes the objects occupy in the store, where `totalSize(prefix)` in 1.0.0 added the length a read returns. The two differ for an encrypted object, which counts its stored size, so a total you compared with a plain size now reads larger. The plain sizes are the sum of `ObjectInfo.size` over `list(prefix)`. It walks the prefix a page at a time, so it holds no listing of the whole prefix.

The first open of a bucket on web upgrades its IndexedDB database to version 3 in place. A 1.0.0 build opening an upgraded database fails with a version error, so ship every tab and deployment on 2.0.0 together.

`replaceMetadata` on a filesystem key that holds no object now throws `ObjectNotFoundError`. In 1.0.0 it wrote a metadata file for an object that did not exist. Web already threw, so code that runs on both platforms needs no change. Write the object first, or catch `ObjectNotFoundError`.

With a `keyPrefix` on `Cellar` (or on a `StorageScope`), every `StorageError` now names the key you wrote. An error that came from the store used to name the stored key: `ObjectNotFoundError` from `read('x')` named `user/u1/x`, with the prefix. Code that compared `error.key` with the stored key, or cut the prefix off it, now gets the key without the prefix: remove the cutting.

The decrypted copy that `materialize` hands out for an encrypted object no longer goes into the bucket. In 1.0.0 it was written beside the ciphertext, under a hidden key, and stayed there until a later `materialize` swept it. Now `Cellar(name:, roots:)` writes it to `<cache>/<name>/.cellar-plaintext/<bucket>/` and `Cellar.atPath` to `<path>/.cellar-plaintext/<bucket>/`, removes it when the last handle of the object is disposed, and wipes that folder at every `open()`. A cellar opened on a 1.0.0 store removes the old leftovers in the bucket at the first `materialize`. An encrypted object is now decrypted again at the first `materialize` after its last handle was disposed, where 1.0.0 could reuse a copy. A file under the plaintext folder is a copy, never data: leave it out of your own backup and never read it after `dispose()`. On web the copy goes into the bucket's own database, but only for the length of the `materialize` call: the handle is a snapshot, so the entry is deleted before the call answers. `Cellar.withBackends` is unchanged: give your own `EncryptedBackend` a `decryptCache`.

A handle of `materialize` on web is now a Blob URL of a file in the browser's origin private file system, where in 1.0.0 it was a Blob built in memory that could not be read above a few hundred megabytes. The URL and what it reads are the same to your code. The file uses the origin's storage until you call `dispose()`, which revokes the URL and removes the file, so dispose every handle; a file that a closed tab left is removed by the next sweep of the bucket. A write or a delete of the key does not change it. A page that cannot make the file (it needs `createWritable`: Chrome 86, Firefox 111, Safari 26) gets a Blob in memory as before, and `onNotice` says so once.

### Other renames

Each name below has a new spelling and the same behaviour, unless the entry says otherwise. The analyzer finds every use.

**`FileNotFoundError`** — The stored thing is an object, so `FileNotFoundError` is `ObjectNotFoundError`, `CorruptedFileError` is `CorruptedObjectError` and `FileEncryptor` is `ObjectEncryptor`.

Before:
```dart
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
```dart
try {
  await cellar.read('photos/a');
} on ObjectNotFoundError {
  print('No such object.');
} on CorruptedObjectError {
  print('The object is damaged.');
}
abstract class MyEncryptor implements ObjectEncryptor {}
```

**`updateMetadata`** — It is `replaceMetadata`, on `Cellar`, `StorageScope` and `StorageBackend`. It replaces all metadata, and `patchMetadata` merges. Rename it in your calls and in every backend and wrapper you write.

Before:
```dart
await cellar.updateMetadata('docs/report', metadata: {'v': '2'});
```
After:
```dart
await cellar.replaceMetadata('docs/report', metadata: {'v': '2'});
```

**`totalSize`** — `Cellar.totalSize(prefix)` is `storedBytes(prefix: prefix)`, `StorageScope.totalSize(prefix)` is `storedBytesUnder(prefix)`, and `ChunkedManifest.totalSize` is `size`. The new calls walk the prefix a page at a time and count the bytes stored, which is more than the plain size for an encrypted object; see [Behaviour that changes without a compile error](#behaviour-that-changes-without-a-compile-error).

Before:
```dart
final scope = StorageScope(FileSystemBackend('/var/data/main'));
final total = await cellar.totalSize('docs/');
final scoped = await scope.totalSize('docs/');
```
After:
```dart
final scope = StorageScope(FileSystemBackend('/var/data/main'));
final total = await cellar.storedBytes(prefix: 'docs/');
final scoped = await scope.storedBytesUnder('docs/');
```

**`StorageScope.key`** — `key(path)` and `prefix(path)` of `StorageScope` are `backendKey` and `backendPrefix`. They return the key or prefix as the backend stores it, with the scope's `keyPrefix` in front.

Before:
```dart
final scope = StorageScope(FileSystemBackend('/var/data/main'), keyPrefix: 'user/u1');
final stored = scope.key('photos/a');
final storedPrefix = scope.prefix('photos/');
```
After:
```dart
final scope = StorageScope(FileSystemBackend('/var/data/main'), keyPrefix: 'user/u1');
final stored = scope.backendKey('photos/a');
final storedPrefix = scope.backendPrefix('photos/');
```

**`Lifecycle.osManaged`** — The argument is `inCacheRoot`. It says which folder holds the bucket: `StorageRoots.cache` when true, `StorageRoots.support` when false. What the system does with its cache folder is the platform's.

Before:
```dart
final rules = Lifecycle.cache(maxBytes: 100 * 1024 * 1024, osManaged: false);
```
After:
```dart
final rules = Lifecycle.cache(maxBytes: 100 * 1024 * 1024, inCacheRoot: false);
```

**`ChunkedBackend`** — The `backing:` argument and the `backing` getter of `ChunkedBackend` are `inner`, the word every other wrapper uses, and `dbName:` of `IndexedDbBackend` is `databaseName:`.

Before:
```dart
final chunked = ChunkedBackend(backing: FileSystemBackend('/var/data/main'));
final below = chunked.backing;
final web = IndexedDbBackend(dbName: 'my_app_main');
```
After:
```dart
final chunked = ChunkedBackend(inner: FileSystemBackend('/var/data/main'));
final below = chunked.inner;
final web = IndexedDbBackend(databaseName: 'my_app_main');
```

**`Cellar.close`** — `Cellar.close` and `MaterializedFile.release` are `dispose`, and the `release:` argument of a handle's constructor is `dispose:`. A second `dispose()` of either does nothing more.

Before:
```dart
final handle = MaterializedFile(
  localPath: '/var/data/main/photos/a',
  key: 'photos/a',
  release: () async {},
);
await handle.release();
await cellar.close();
```
After:
```dart
final handle = MaterializedFile(
  path: '/var/data/main/photos/a',
  key: 'photos/a',
  isSnapshot: false,
  dispose: () async {},
);
await handle.dispose();
await cellar.dispose();
```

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
| `fromPartition:` · `toPartition:` | `bucket:` · `toBucket:` | The vocabulary is the object store's, and the source is `bucket:` everywhere. |
| `wipePartition` · `movePartition` | `wipeBucket` · `moveBucket` | The vocabulary is the object store's. |
| `partitionNames` | `bucketNames` | The vocabulary is the object store's. |
| `Cellar.fileSize` · `StorageScope.fileSize` | `head(key)?.size` | It answered 0 for a missing key, which a size cannot be; `head` answers null. |
| `Cellar.totalSize(prefix)` · `StorageScope.totalSize` | `Cellar.storedBytes(prefix: prefix)` · `StorageScope.storedBytesUnder` | The sum over a prefix is the same quantity as the bucket's stored bytes, so it is one method; it walks pages, so nothing holds every object at once. |
| `ChunkedManifest.totalSize` | `size` | It is the size of the object, as `ObjectInfo.size` is; the stored metadata name `totalSize` is unchanged. |
| `StorageScope.key` · `StorageScope.prefix` | `backendKey` · `backendPrefix` | The name says what comes back: the key as the backend stores it, with the scope's `keyPrefix` in front. |
| `Cellar.runLifecycleNow` | `runLifecycle` | One verb for running a pass. |
| `MaterializedFile.localPath` | `MaterializedFile.path` after a `switch` · `uri` (every platform) | A Blob URL is no path. |
| `FileNotFoundError` | `ObjectNotFoundError` | One word for the stored thing: object. |
| `CorruptedFileError` | `CorruptedObjectError` | One word for the stored thing: object. |
| `FileEncryptor` | `ObjectEncryptor` | One word for the stored thing: object. |
| `updateMetadata` | `replaceMetadata` | It replaces all metadata; `patchMetadata` merges. |
| `Lifecycle.osManaged` | `Lifecycle.inCacheRoot` | It chooses the folder, `StorageRoots.cache` or `StorageRoots.support`; what the system does with its cache is the platform's. |
| `ChunkedBackend(backing:)` · `ChunkedBackend.backing` | `inner` | The same word as every other wrapper. |
| `IndexedDbBackend(dbName:)` | `databaseName:` | The same word as `VolumeIndexedDb.databaseName`. |
| `Cellar.close` | `Cellar.dispose` | `dispose` gives a resource back for good and may be called twice; `close` is for a stream. |
| `MaterializedFile.release` · `release:` of its constructors | `dispose` · `dispose:` | The same verb as the rest of the package. |
| `src/cellar/partition_config.dart` | `src/cellar/bucket_config.dart` | The vocabulary is the object store's. |
| `src/decorators/encrypted/file_encryptor.dart` | `src/decorators/encrypted/object_encryptor.dart` | One word for the stored thing: object. |
