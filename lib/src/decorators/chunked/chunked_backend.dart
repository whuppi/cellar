import 'dart:math';
import 'dart:typed_data';

import 'package:meta/meta.dart';

import 'package:cellar/src/core/error_keys.dart';
import 'package:cellar/src/decorators/chunked/chunk_coordination.dart';
import 'package:cellar/src/decorators/chunked/chunk_records.dart';
import 'package:cellar/src/core/backend_capabilities.dart';
import 'package:cellar/src/core/chunk_store_backing.dart';
import 'package:cellar/src/core/conditions.dart';
import 'package:cellar/src/core/crc32.dart';
import 'package:cellar/src/core/storage_backend.dart';
import 'package:cellar/src/core/dispose_guard.dart';
import 'package:cellar/src/core/key_queue.dart';
import 'package:cellar/src/core/stored_bytes.dart';
import 'package:cellar/src/core/key_validation.dart';
import 'package:cellar/src/core/list_page.dart';
import 'package:cellar/src/core/materialized_file.dart';
import 'package:cellar/src/core/metadata_validation.dart';
import 'package:cellar/src/core/object_info.dart';
import 'package:cellar/src/core/object_mover.dart';
import 'package:cellar/src/core/object_verifier.dart';
import 'package:cellar/src/core/reserved_metadata.dart';
import 'package:cellar/src/core/write_options.dart';
import 'package:cellar/src/core/errors.dart';

/// Generic chunked storage layer.
///
/// Wraps a backing [StorageBackend] (any platform — local files,
/// IndexedDB, a remote store, in-memory) and stores each logical key as N+1
/// records, with the chunk records tagged by a write generation:
///
/// ```
/// {key}__manifest      → { generation, chunkCount, totalSize,
///                          contentType, metadata }
/// {key}__g{G}__c0      → { body: Uint8List (≤ chunkSize) }
/// {key}__g{G}__c1      → { body: Uint8List (≤ chunkSize) }
/// ...
/// {key}__g{G}__c{N-1}  → { body: Uint8List (≤ chunkSize) }
/// ```
///
/// The chunking algorithm lives here; the storage primitives live in
/// the backing backend. This separation keeps the algorithm
/// platform-independent (testable on any VM) and means individual
/// backends don't reinvent it.
///
/// ## What this layer guarantees
///
/// - `writeStream` is true streaming — buffers one [chunkSize]
///   chunk at a time, flushes, then writes the manifest LAST.
/// - `readStream` yields chunk-by-chunk — O(chunkSize) memory.
/// - `head`/`exists`/`list` use the manifest only — no body reads.
/// - `readRange` decodes only the chunks that overlap the requested
///   range.
/// - A crash mid-FIRST-write leaves the manifest absent →
///   `head`/`exists`/`list`/`read` all behave as if the key never
///   existed.
/// - A crash (or stream failure) mid-OVERWRITE leaves the previous
///   object fully intact: each write lands its chunks under a fresh
///   generation, swaps the manifest last, and only then reclaims the
///   previous generation's chunks. Without generations, an overwrite
///   would clobber the old chunk records in place and a mid-write
///   failure would serve a torn mix of old and new bytes.
/// - The layer never deletes by a string prefix built from a key: the
///   prefix `a__g` also begins the records of an object stored under
///   `a__gallery`. It deletes exact record keys, and takes a record for
///   an object's own only when it is exactly `<key>__g<generation>__c<index>`.
/// - A write that fails removes the chunks it put. Chunk records that the
///   manifest does not name (a write that died with its process, or a
///   failed removal) are garbage: every commit and delete of that key
///   removes them, except the chunks of a write that is still filling (in
///   this instance or another on the same store), so a shorter rewrite never
///   keeps a tail. While a read of the key is running (in any instance) the
///   chunks stay, and the next commit or delete of the key, or [sweep],
///   removes them.
///
/// ## Atomicity caveats
///
/// The backing backend is not assumed to provide multi-key
/// transactions. Over a backing that applies a whole change at once
/// (IndexedDB does), a buffered `write` puts every chunk and the manifest,
/// and removes the previous generation, in one step; a streamed `write` and
/// `copy` put their chunks as they fill and commit with one step; `delete`
/// and a metadata change are one step each. Nothing of a failed step is
/// visible, and what a dead process leaves is garbage that no manifest
/// names.
///
/// Over any other backing the layer does the same work as ordered
/// single-record steps: chunks, then the manifest that names them, then the
/// removal of the previous generation. A reader still sees the old object or
/// the new one, never a mix, and a failure between steps leaves garbage,
/// never a missing chunk under a manifest. A delete or a write that fails
/// midway leaves more garbage, removed by the next commit or delete of the
/// key.
///
/// ## Versions and conditions
///
/// The version of an object is the version of its manifest record, so the
/// layer answers `conditions` when its backing does. Every change of an
/// object reads the manifest, decides from it (the caller's condition, the
/// size before, the generation) and applies the change only if
/// the manifest is still the one that was read: as `unchanged` on the step
/// of a chunk store, or as the condition of the manifest's own write, delete
/// or metadata change over a backing with conditions and no chunk store.
/// When another instance on the same store changed the object in between,
/// the change reads and decides again, at most 32 times, then throws a
/// [WriteError].
///
/// The step removes the chunks of the manifest it replaces, which that
/// manifest names. Any other garbage of the key is looked for after the step
/// has landed, and removed without a condition on the manifest: a generation
/// that has chunk records, no writer and no manifest once the writers were
/// asked about is no object's again.
///
/// ## Operations on one key at the same time
///
/// Each write takes a random generation (from 10^9 to 10^15) that no other
/// write, in this instance or another, takes, and fills its chunks without
/// holding the key; only its commit (the manifest and the removal of garbage)
/// runs one at a time per key, and the last to commit wins whole. A read
/// holds its key while it runs: the chunks of the generation it started on
/// stay until it has finished, even when the key is overwritten or deleted
/// meanwhile, or it ends with [FileNotFoundError] when a `deletePrefix`
/// removed the object. A `deletePrefix` over a key that a streamed write is
/// filling makes that write fail with [WriteError]; the delete holds every key
/// under its prefix, so a commit of one lands before it starts or after it
/// ends. A move holds both keys from the read of its source to the end of its
/// commit, its fill included.
///
/// Who reads a key and who fills a generation of it is what a
/// [ChunkCoordination] says. Over IndexedDB in a secure context it is Web
/// Locks, so every operation is atomic against every other window and worker
/// of the origin on the same store. With a coordination that sees no other
/// instance (the default, and a page with no Web Locks), instances on one store
/// are held to the manifest they decided from, and a prefix delete still fails
/// a write it crossed, but a commit of one can remove the chunks another is
/// reading or filling. Old chunks kept for another instance's reader are
/// removed by the next commit or delete of the key, or by [sweep].
///
/// ## materialize
///
/// Not implemented at this layer because how to materialize an
/// arbitrarily-large object as a platform-local handle is
/// platform-specific (filesystem path on native, Blob URL on web).
/// Subclasses or wrapping decorators provide it.
class ChunkedBackend
    with DisposeGuard
    implements StorageBackend, ObjectVerifier {
  /// Wrap [backing], splitting every object into [chunkSize]-byte records.
  ///
  /// Throws [ArgumentError] for a [backing] that offers a chunk store and
  /// answers `conditions` false: the layer holds a commit to the manifest it
  /// decided from, and cannot without versions.
  ///
  /// [coordination] says who reads a key and who fills a generation of it
  /// across the instances on one store; instances given the same object see
  /// each other. By default this instance sees no other.
  ///
  /// With [checksum] every object is stored with the CRC-32 of its bytes, kept
  /// in its manifest; one stored without it has none, and neither is an error.
  /// With [verifyReads] a whole [read] and [readStream] is compared with the
  /// checksum of the object, when it has one.
  ChunkedBackend({
    required StorageBackend backing,
    this.chunkSize = defaultChunkSize,
    ChunkCoordination? coordination,
    this.checksum = false,
    this.verifyReads = false,
  }) : _backing = backing,
       _store = backing.capabilities.chunkStore,
       _conditional = backing.capabilities.conditions,
       _coordination = coordination ?? MemoryChunkCoordination() {
    if (_store != null && !_conditional) {
      throw ArgumentError.value(
        backing,
        'backing',
        'a chunk store must give every record a version and answer '
            'conditions: true',
      );
    }
  }

  /// Default chunk size — 64 KiB.
  ///
  /// Picked to balance three things on web (the most constrained
  /// backend): IndexedDB record overhead per write, JS heap pressure
  /// per chunk in flight, and the typical encryption chunk size used
  /// by streaming AEAD constructions (which lets a chunked-then-
  /// encrypted pipeline align without re-buffering). Override via the
  /// constructor for workloads with different trade-offs.
  static const int defaultChunkSize = 64 * 1024;

  /// Suffix for the per-key manifest record. Distinct from the chunk
  /// markers, short, obvious in any storage browser.
  static const String manifestSuffix = '__manifest';

  /// Generation marker in a chunk record's key. The write generation
  /// follows it; `__c{index}` follows the generation.
  static const String generationPrefix = '__g';

  /// Per-chunk record marker. The chunk index follows it.
  static const String chunkPrefix = '__c';

  final StorageBackend _backing;

  late final BackendCapabilities _capabilities = BackendCapabilities(
    // A volume is not chunked: the engine opens it where the backing put it,
    // so this layer offers the backing's host itself.
    volumes: _backing.capabilities.volumes,
    // A chunk layer is not a chunk store.
    chunkStore: null,
    // Every chunk record's name carries the object's key, so a move copies
    // every record under the destination's names. The layer offers it only
    // over a chunk store, whose one step puts the destination's manifest with
    // the source's written time and deletes the source: over any other
    // backing the time cannot be kept, so a move is the scope's copy and
    // delete.
    move: _store == null ? null : _ChunkedMover(this),
    // The reports are this layer's own: they speak of objects, and the
    // backing's speak of records.
    storedBytes: _reports,
    // The version of an object is its manifest record's, and every change is
    // held to the manifest it was decided from: over a backing with no
    // conditions a conditional call is refused.
    conditions: _conditional,
    // The commits of another instance are the backing's commits: this layer
    // adds none of its own to count.
    otherWriters: _backing.capabilities.otherWriters,
    // The checksum is in the manifest, whatever the backing is.
    verifier: this,
  );

  /// What this layer says about the stored bytes of its objects. Each report
  /// is made inside the queue of the key it names, at its commit point.
  final StoredBytesReports _reports = StoredBytesReports();

  @override
  BackendCapabilities get capabilities => _capabilities;

  /// The backing's atomic steps, when it offers them.
  final ChunkStoreBacking? _store;

  /// Whether the backing gives records versions and checks conditions.
  final bool _conditional;

  /// Plaintext bytes per chunk record.
  final int chunkSize;

  /// Whether every object is stored with the CRC-32 of its bytes.
  final bool checksum;

  /// Whether a whole read is checked against the checksum of the object.
  final bool verifyReads;

  /// Commits, deletes and metadata changes of one key, one at a time.
  final KeyQueue _queue = KeyQueue();

  /// Who reads a key, who fills a generation of it and who may remove its
  /// chunk records, across every instance the coordination reaches.
  final ChunkCoordination _coordination;

  /// What this layer holds for a key while a read, a streamed write or an
  /// owed cleanup of it is in progress; an entry is removed when it is idle.
  final Map<String, _KeyState> _states = {};

  /// Cleanups that readers left owed and that are queued or running now.
  final Set<Future<void>> _cleanups = {};

  bool _closing = false;

  /// Whether the layer holds nothing and owes nothing: no read, streamed
  /// write or owed cleanup is in progress.
  @visibleForTesting
  bool get keyStateIsEmpty => _states.isEmpty;

  /// How the instances of one store see each other.
  @internal
  ChunkCoordination get coordination => _coordination;

  /// Completes when every cleanup that readers left owed has finished.
  @visibleForTesting
  Future<void> settled() async {
    while (_cleanups.isNotEmpty) {
      await Future.wait(_cleanups.toList());
    }
  }

  /// The backing backend — exposed for subclasses that need to add
  /// platform-specific operations (e.g. [materialize]) on top.
  StorageBackend get backing => _backing;

  /// The manifest for [key], or null when the object doesn't exist.
  /// For subclasses whose [materialize] reads chunk records directly.
  Future<ChunkedManifest?> manifestFor(String key) =>
      _naming([key], () => _readManifest(key));

  /// The backing-record key of chunk [index] in [generation] of [key].
  /// For subclasses whose [materialize] reads chunk records directly —
  /// pair with [manifestFor] to get the current generation.
  String chunkKeyFor(String key, int generation, int index) =>
      '$key$generationPrefix$generation$chunkPrefix$index';

  // Internal record key builders.
  String _manifestKey(String key) => '$key$manifestSuffix';

  // ── Whose key an error names ──
  //
  // An error names the key the CALLER used. The records of an object
  // (`k__manifest`, `k__g3__c7`) are this layer's own, so a [StorageError]
  // from the backing that names one is rethrown, as the same kind, naming
  // the object. Every public method that takes a key runs its body in
  // [_naming] (or [_namingPrefix]), and nothing else converts.

  /// The key of the object that owns the record [recordKey], or null when
  /// it is not one of this layer's records.
  static String? recordOwner(String recordKey) {
    if (recordKey.endsWith(manifestSuffix)) {
      return recordKey.substring(0, recordKey.length - manifestSuffix.length);
    }
    return chunkRecordOwner(recordKey)?.key;
  }

  /// [error], or the same error naming the one of [keys] whose record it
  /// names. An error that names no record, or a key already among [keys],
  /// is left as it is.
  StorageError _named(StorageError error, List<String> keys) {
    final named = error.key;
    if (named == null || keys.contains(named)) return error;
    final owner = recordOwner(named);
    if (owner == null || !keys.contains(owner)) return error;
    // A conflict between two records names the other record too.
    if (error is KeyConflictError) {
      return KeyConflictError(
        owner,
        conflictsWith: recordOwner(error.conflictsWith) ?? error.conflictsWith,
      );
    }
    return rekeyed(error, owner);
  }

  /// Reads one chunk record of [key] exactly as [read] does: a chunk the
  /// manifest names and the backing lacks is a [CorruptedFileError], and any
  /// other failure names [key].
  ///
  /// For a subclass whose [materialize] reads chunk records itself.
  @protected
  Future<Uint8List> readChunk(String key, int generation, int index) =>
      _naming([key], () => _readChunk(key, generation, index));

  Future<T> _naming<T>(List<String> keys, Future<T> Function() body) async {
    try {
      return await body();
    } on StorageError catch (error, stack) {
      final named = _named(error, keys);
      if (identical(named, error)) rethrow;
      Error.throwWithStackTrace(named, stack);
    }
  }

  /// Runs [body], an operation on the key prefix [prefix]: a [StorageError]
  /// that names any record of this layer is rethrown naming [prefix], since
  /// the caller named no single key.
  Future<T> _namingPrefix<T>(String prefix, Future<T> Function() body) async {
    try {
      return await body();
    } on StorageError catch (error, stack) {
      final named = error.key;
      if (named == null || named == prefix || recordOwner(named) == null) {
        rethrow;
      }
      Error.throwWithStackTrace(rekeyed(error, prefix), stack);
    }
  }

  // ══════════════════════════════════════════════════════════════════════
  // WRITE
  // ══════════════════════════════════════════════════════════════════════

  @override
  Future<void> write(
    String key,
    Uint8List bytes, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    checkNotDisposed();
    _checkWriteConditions(key, options);
    _refuseOwnNames(key, options.metadata);
    await _naming([key], () => _write(key, bytes, options));
  }

  /// A backing with conditions checks them in the change; any other refuses a
  /// conditional call before anything is changed.
  void _checkWriteConditions(String key, WriteOptions options) {
    if (_conditional) {
      checkConditionsExclusive(options);
    } else {
      refuseWriteConditions(key, options);
    }
  }

  /// Refuses a name this layer keeps in the manifest: the manifest is
  /// written from the caller's map plus these names, so a caller's value
  /// could only replace the layer's own.
  void _refuseOwnNames(String key, Map<String, String> metadata) =>
      refuseOwnMetadataNames(
        metadata,
        chunkedMetadataNames,
        key: key,
        layer: 'ChunkedBackend',
      );

  /// Over a chunk store a buffered write is one commit of [key]: every chunk,
  /// the manifest and the removal of the chunks it replaces are one step, and
  /// what else the key holds as garbage goes after it. Over any other
  /// backing it has the shape of a streamed write: the chunks are put once,
  /// under a generation held as filling and outside the key's queue and
  /// hold, and only the commit rounds run on the key.
  Future<void> _write(String key, Uint8List bytes, WriteOptions options) {
    final store = _store;
    final crc32 = checksum ? Crc32.of(bytes) : null;
    if (store == null) {
      return _writeChunkedStream(
        key,
        contentType: options.contentType,
        metadata: options.metadata,
        ifAbsent: options.ifAbsent,
        ifMatch: options.ifMatch,
        fill: (generation, put) async {
          var chunkCount = 0;
          for (var offset = 0; offset < bytes.length; offset += chunkSize) {
            final end = offset + chunkSize > bytes.length
                ? bytes.length
                : offset + chunkSize;
            await put(chunkCount, Uint8List.sublistView(bytes, offset, end));
            chunkCount++;
          }
          return (
            chunkCount: chunkCount,
            totalSize: bytes.length,
            crc32: crc32,
          );
        },
      );
    }
    return _queue.run(
      key,
      () => _swap(
        key,
        ifAbsent: options.ifAbsent,
        ifMatch: options.ifMatch,
        apply: (round) async {
          final replaced = round.manifest;
          round.notice(before: replaced?.totalSize ?? 0);
          final generation = _newGeneration();
          final puts = <String, ({Uint8List bytes, WriteOptions options})>{};
          var chunkCount = 0;
          for (var offset = 0; offset < bytes.length; offset += chunkSize) {
            final end = offset + chunkSize > bytes.length
                ? bytes.length
                : offset + chunkSize;
            puts[chunkKeyFor(key, generation, chunkCount)] = (
              bytes: Uint8List.sublistView(bytes, offset, end),
              options: const WriteOptions(),
            );
            chunkCount++;
          }
          puts[_manifestKey(key)] = _manifestPut(
            generation: generation,
            chunkCount: chunkCount,
            totalSize: bytes.length,
            crc32: crc32,
            contentType: options.contentType,
            metadata: options.metadata,
          );
          await _applyCreating(
            store,
            key,
            puts: puts,
            deletes: _replacedBy(round, key, replaced),
            unchanged: _unchangedOf(key, replaced),
          );
          round.after = bytes.length;
          await _removeGarbageAfter(
            round,
            key,
            current: (generation: generation, chunkCount: chunkCount),
          );
        },
      ),
    );
  }

  /// The most times a change of one key reads the manifest, decides and
  /// applies again because another instance changed the object in between.
  static const int _swapRounds = 32;

  /// The moves of every change of an object: read the manifest, decide from
  /// it, apply the change only if the manifest is still the one that was
  /// read. [apply] gets the round, which holds the manifest as read (null
  /// when the key holds none) and what the round reports to the stored-bytes
  /// reporter; it throws what the apply throws.
  ///
  /// Before [apply] the caller's condition ([ifAbsent] or [ifMatch]) is
  /// checked against the manifest read: a condition that does not hold throws
  /// [PreconditionFailedError] naming [key] and changes nothing. A
  /// [PreconditionFailedError] that names the manifest record of [key] means
  /// another instance changed the object after the read: the round's report
  /// is closed as it stands (nothing changed) and the loop starts again, so
  /// the next round sees the true state. After [_swapRounds] rounds it throws
  /// [WriteError].
  ///
  /// The rounds run inside [ChunkCoordination.alone] for [key] (and for
  /// [source], the key a move removes, taken first), so no reader of either
  /// key starts while the step decides and applies, and the round says
  /// whether it got the hold: only then does it remove chunk records
  /// ([_Round.alone], [_Round.sourceAlone]). A change that removes none
  /// ([removesGarbage] false) takes no hold. The hold covers the step, never
  /// a fill: a streamed write fills before it asks for its commit.
  ///
  /// Between the read of the manifest and the step a round asks nothing of
  /// the other instances and lists nothing: the step removes only the chunks
  /// of the manifest it replaces, which that manifest names. A round that
  /// took longer the more garbage a key held would lose to the other
  /// instances more often the more there was to remove. The rest of the
  /// garbage is looked for once the step has landed ([_garbageOf]).
  ///
  /// Called inside the queue for [key].
  Future<void> _swap(
    String key, {
    bool ifAbsent = false,
    String? ifMatch,
    String? source,
    bool removesGarbage = true,
    required Future<void> Function(_Round round) apply,
  }) async {
    Future<void> rounds({required bool alone, required bool sourceAlone}) =>
        _rounds(
          key,
          ifAbsent: ifAbsent,
          ifMatch: ifMatch,
          alone: alone,
          sourceAlone: sourceAlone,
          apply: apply,
        );
    Future<void> holdingKey(bool sourceAlone) => _coordination.alone(
      key,
      (alone) => rounds(alone: alone, sourceAlone: sourceAlone),
    );
    try {
      if (!removesGarbage) {
        return await rounds(alone: false, sourceAlone: false);
      }
      if (source == null) return await holdingKey(false);
      return await _coordination.alone(source, holdingKey);
    } finally {
      _retryOwed();
    }
  }

  /// The keys whose cleanup the reader of another instance left owed, oldest
  /// first, and the most it holds: a key forgotten when it is full is found
  /// by the sweep at the next open.
  final Set<String> _owedElsewhere = {};
  static const int _owedLimit = 1024;

  /// Notes that the cleanup of [key] was refused because another instance
  /// reads it. The key goes to the end of the set.
  void _owedByOthers(String key) {
    _owedElsewhere
      ..remove(key)
      ..add(key);
    if (_owedElsewhere.length > _owedLimit) {
      _owedElsewhere.remove(_owedElsewhere.first);
    }
  }

  /// When a commit or delete of any key ends: tries the cleanup of the oldest
  /// key that another instance's reader left owed, in the background, as the
  /// sweep does. A refusal puts the key back at the end of the set. With the
  /// set empty a commit does nothing more than it did.
  void _retryOwed() {
    if (_closing || _owedElsewhere.isEmpty) return;
    final key = _owedElsewhere.first;
    _owedElsewhere.remove(key);
    _oweCleanUp(key);
  }

  Future<void> _rounds(
    String key, {
    required bool ifAbsent,
    required String? ifMatch,
    required bool alone,
    required bool sourceAlone,
    required Future<void> Function(_Round round) apply,
  }) async {
    final manifestKey = _manifestKey(key);
    for (var round = 0; round < _swapRounds; round++) {
      final manifest = await _readManifest(key);
      _checkCaller(key, manifest, ifAbsent: ifAbsent, ifMatch: ifMatch);
      final reported = _Round._(
        _reports,
        key,
        manifest,
        alone: alone,
        sourceAlone: sourceAlone,
      );
      try {
        await apply(reported);
        return;
      } on PreconditionFailedError catch (error) {
        if (error.key != manifestKey) rethrow;
      } finally {
        reported._close();
      }
    }
    throw WriteError(key, cause: 'the object kept changing');
  }

  /// Throws [PreconditionFailedError] naming [key] unless [manifest], the
  /// object as read, meets the caller's condition: no object for [ifAbsent],
  /// the version [ifMatch] for that. A call with neither does nothing.
  void _checkCaller(
    String key,
    ChunkedManifest? manifest, {
    required bool ifAbsent,
    required String? ifMatch,
  }) {
    if (!ifAbsent && ifMatch == null) return;
    if (ifAbsent ? manifest == null : manifest?.version == ifMatch) return;
    throw PreconditionFailedError(
      key,
      expected: ifMatch,
      actual: manifest?.version,
    );
  }

  /// The `unchanged` of a step that replaces the manifest of [key] as read:
  /// its version, or none.
  Map<String, String?> _unchangedOf(String key, ChunkedManifest? manifest) => {
    _manifestKey(key): manifest?.version,
  };

  /// Where generations come from; a test replaces it to make two writers
  /// draw the same one.
  @visibleForTesting
  static Random random = Random.secure();

  /// A generation no other write, in this instance or another, takes: a
  /// number from 10^9 up to 10^15, so it is exact on the web and never one
  /// a store written with small sequential generations holds. Two writers
  /// that pick one together have a chance of one in 10^15, and a streamed
  /// write that finds its pick held draws again ([_holdFill]).
  static int _newGeneration() =>
      (random.nextInt(999999) + 1) * 1000000000 + random.nextInt(1000000000);

  /// How many generations a write draws before it gives up.
  static const int _generationDraws = 8;

  @override
  Future<void> writeStream(
    String key,
    Stream<List<int>> byteStream, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    checkNotDisposed();
    _checkWriteConditions(key, options);
    _refuseOwnNames(key, options.metadata);
    await _naming([key], () => _writeStream(key, byteStream, options));
  }

  Future<void> _writeStream(
    String key,
    Stream<List<int>> byteStream,
    WriteOptions options,
  ) async {
    await _writeChunkedStream(
      key,
      contentType: options.contentType,
      metadata: options.metadata,
      ifAbsent: options.ifAbsent,
      ifMatch: options.ifMatch,
      fill: (generation, put) async {
        var index = 0;
        var totalSize = 0;
        final crc = checksum ? Crc32() : null;
        final buffer = BytesBuilder(copy: false);

        Future<void> flush() async {
          if (buffer.isEmpty) return;
          await put(index, buffer.takeBytes());
          index++;
        }

        await for (final chunk in byteStream) {
          crc?.add(chunk);
          var offset = 0;
          while (offset < chunk.length) {
            final remaining = chunkSize - buffer.length;
            final take = (chunk.length - offset) < remaining
                ? chunk.length - offset
                : remaining;
            buffer.add(chunk.sublist(offset, offset + take));
            offset += take;
            totalSize += take;
            if (buffer.length == chunkSize) await flush();
          }
          // Logical-bytes progress, once per source chunk. The chunk
          // records are written without options, so the backing never
          // double-reports.
          options.onProgress?.call(totalSize, null);
        }
        await flush(); // final partial chunk (may be empty for empty input)
        return (chunkCount: index, totalSize: totalSize, crc32: crc?.value);
      },
    );
  }

  /// Writes a new generation of [key] whose chunks [fill] puts one at a time
  /// (a stream cannot be held inside one step), then commits it with the
  /// manifest. A failure before the commit removes the chunks put so far and
  /// leaves the old object readable.
  ///
  /// A write that moves ([removeSource] set) is called by a [_move] that holds
  /// both keys from before the fill to after the commit, so it never asks the
  /// queue for them again. [sourceManifest] is the source's manifest as the
  /// move read it: the commit applies only if the source still has its
  /// version. [afterFill] runs when the fill has ended, before the commit: the
  /// move lets go of its read of the source there, since a commit that removes
  /// the source's records cannot hold off its own reader.
  ///
  /// The generation is held as filling from before its first chunk to the end
  /// of the commit or the discard, so no other instance removes its chunks as
  /// garbage.
  ///
  /// The caller's condition ([ifAbsent] or [ifMatch]) is checked once before
  /// the first chunk, so a refused write fails early and decides nothing, and
  /// again in the commit, where it counts.
  Future<void> _writeChunkedStream(
    String key, {
    required Future<({int chunkCount, int totalSize, int? crc32})> Function(
      int generation,
      Future<void> Function(int index, Uint8List bytes) put,
    )
    fill,
    required String? contentType,
    required Map<String, String> metadata,
    bool ifAbsent = false,
    String? ifMatch,
    DateTime? writtenAt,
    String? removeSource,
    ChunkedManifest? sourceManifest,
    void Function()? afterFill,
  }) async {
    if (ifAbsent || ifMatch != null) {
      _checkCaller(
        key,
        await _readManifest(key),
        ifAbsent: ifAbsent,
        ifMatch: ifMatch,
      );
    }
    // Checked before the first chunk, so a refused write fails early; over a
    // chunk store the commit checks again, and that check is the one that
    // counts.
    await _requireFreeKey(key);
    // The hold is taken inside the key's queue, so a write that starts while
    // a prefix delete holds the key starts after it; a move holds the key
    // already.
    final (:generation, :release) = removeSource != null
        ? await _holdFill(key)
        : await _queue.run(key, () => _holdFill(key));
    final put = <String>[];
    try {
      final ({int chunkCount, int totalSize, int? crc32}) written;
      try {
        written = await fill(generation, (index, bytes) {
          // Listed before the put: a put that failed may still have landed.
          put.add(chunkKeyFor(key, generation, index));
          return _putChunk(key, generation, index, bytes);
        });
        afterFill?.call();
      } on Object {
        await _discard(put);
        rethrow;
      }
      await _commitGeneration(
        key,
        generation,
        chunkCount: written.chunkCount,
        totalSize: written.totalSize,
        crc32: written.crc32,
        contentType: contentType,
        metadata: metadata,
        put: put,
        ifAbsent: ifAbsent,
        ifMatch: ifMatch,
        writtenAt: writtenAt,
        removeSource: removeSource,
        sourceManifest: sourceManifest,
      );
    } finally {
      release();
    }
  }

  /// Draws a generation of [key] and holds it as filling until `release` is
  /// called, and counts the hold in the key's state so the layer knows it
  /// holds something. A generation another writer holds is drawn again, up
  /// to [_generationDraws] times, then [WriteError]. The generation is drawn
  /// here so no caller pairs it with another's hold.
  Future<({int generation, void Function() release})> _holdFill(
    String key,
  ) async {
    final state = _states.putIfAbsent(key, _KeyState.new);
    state.fills++;
    try {
      for (var draw = 0; draw < _generationDraws; draw++) {
        final generation = _newGeneration();
        final release = await _coordination.holdFill(key, generation);
        if (release == null) continue;
        var released = false;
        return (
          generation: generation,
          release: () {
            if (released) return;
            released = true;
            release();
            state.fills--;
            _tidy(key);
          },
        );
      }
    } on Object {
      state.fills--;
      _tidy(key);
      rethrow;
    }
    state.fills--;
    _tidy(key);
    throw WriteError(key, cause: 'no free generation');
  }

  /// Puts the manifest of [generation], the last step of a streamed write,
  /// and removes every record of [key] that neither it nor another filling
  /// write names. Holds [key]; a move ([removeSource] set) holds both keys
  /// already, and gives the manifest of its source as it read it
  /// ([sourceManifest]).
  ///
  /// A write whose chunks a prefix delete removed fails with [WriteError]
  /// and removes what is left of them: the delete came after the first chunk,
  /// and an object made of the chunks that are left would be unreadable. The
  /// commit names its own chunk records, so the store itself refuses it.
  Future<void> _commitGeneration(
    String key,
    int generation, {
    required int chunkCount,
    required int totalSize,
    required int? crc32,
    required String? contentType,
    required Map<String, String> metadata,
    required List<String> put,
    bool ifAbsent = false,
    String? ifMatch,
    DateTime? writtenAt,
    String? removeSource,
    ChunkedManifest? sourceManifest,
  }) {
    Future<void> commit() async {
      final current = (generation: generation, chunkCount: chunkCount);
      final store = _store;
      // Whether the manifest of this generation is in place: from then on its
      // chunks are the object's and a later failure must not remove them.
      var landed = false;
      try {
        await _swap(
          key,
          ifAbsent: ifAbsent,
          ifMatch: ifMatch,
          source: removeSource,
          apply: (round) async {
            final replaced = round.manifest;
            round.notice(
              before: replaced?.totalSize ?? 0,
              source: removeSource,
              sourceSize: totalSize,
            );
            if (store != null) {
              await _applyCreating(
                store,
                key,
                puts: {
                  _manifestKey(key): _manifestPut(
                    generation: generation,
                    chunkCount: chunkCount,
                    totalSize: totalSize,
                    crc32: crc32,
                    contentType: contentType,
                    metadata: metadata,
                  ),
                },
                deletes: [
                  if (removeSource != null) ...[
                    _manifestKey(removeSource),
                    ..._replacedBy(
                      round,
                      removeSource,
                      sourceManifest,
                      source: true,
                    ),
                  ],
                  ..._replacedBy(round, key, replaced),
                ],
                // Every chunk this write put must still be there: a prefix
                // delete that removed one makes the object unreadable.
                present: put,
                writtenAt: writtenAt == null
                    ? const {}
                    : {_manifestKey(key): writtenAt},
                // The source first: when both changed, the move starts again.
                unchanged: {
                  if (removeSource != null)
                    _manifestKey(removeSource): sourceManifest?.version,
                  ..._unchangedOf(key, replaced),
                },
              );
              landed = true;
              round.after = totalSize;
              // The same step deleted the source's manifest.
              round.sourceGone = true;
              if (removeSource != null) {
                await _removeGarbageAfter(round, removeSource, source: true);
              }
              await _removeGarbageAfter(round, key, current: current);
              return;
            }
            // Without a chunk store no step can name the chunks: they are
            // looked up just before the manifest, and a prefix delete that
            // came after the first chunk shows as a chunk that is missing. A
            // backing may leave a record out of its listing (the filesystem
            // hides names it keeps for itself), so a record the listing lacks
            // is asked for by name before it counts as gone.
            if (put.isNotEmpty) {
              final listed = (await _listKeys('$key$generationPrefix')).toSet();
              for (final record in put) {
                if (!listed.contains(record) &&
                    !await _backing.exists(record)) {
                  throw _deletedByPrefix(key);
                }
              }
            }
            await _writeManifest(
              key,
              generation: generation,
              chunkCount: chunkCount,
              totalSize: totalSize,
              crc32: crc32,
              contentType: contentType,
              metadata: metadata,
              replaced: replaced,
            );
            landed = true;
            round.after = totalSize;
            await _removeRecords(
              await _garbageOf(round, key, current: current),
            );
          },
        );
      } on FileNotFoundError catch (error) {
        if (landed) rethrow;
        await _discard(put);
        if (put.contains(error.key)) throw _deletedByPrefix(key);
        rethrow;
      } on Object {
        if (!landed) await _discard(put);
        rethrow;
      }
    }

    return removeSource != null ? commit() : _queue.run(key, commit);
  }

  WriteError _deletedByPrefix(String key) => WriteError(
    key,
    cause: 'the key was deleted by prefix while it was being written',
  );

  // ══════════════════════════════════════════════════════════════════════
  // READ
  // ══════════════════════════════════════════════════════════════════════

  @override
  Future<Uint8List> read(String key) async {
    checkNotDisposed();
    return _naming([key], () async {
      return readingObject(key, (manifest) async {
        final builder = BytesBuilder(copy: false);
        for (var i = 0; i < manifest.chunkCount; i++) {
          builder.add(await _readChunk(key, manifest.generation, i));
        }
        final bytes = builder.takeBytes();
        final kept = manifest.crc32;
        if (verifyReads && kept != null) {
          _expectChecksum(key, kept, Crc32.of(bytes));
        }
        return bytes;
      });
    });
  }

  /// Throws [CorruptedFileError] naming both values unless [actual], the
  /// CRC-32 of the stored bytes read, is [kept], the one the manifest holds.
  void _expectChecksum(String key, int kept, int actual) {
    if (actual == kept) return;
    throw CorruptedFileError(
      key,
      cause:
          'the stored bytes have CRC-32 ${Crc32.text(actual)}, but the '
          'checksum kept with the object is ${Crc32.text(kept)}',
    );
  }

  @override
  Future<VerifyOutcome> verify(String key) async {
    checkNotDisposed();
    return _naming([key], () {
      return readingObject(key, (manifest) async {
        final kept = manifest.crc32;
        if (kept == null) return VerifyOutcome.noChecksum;
        final crc = Crc32();
        for (var i = 0; i < manifest.chunkCount; i++) {
          crc.add(await _readChunk(key, manifest.generation, i));
        }
        _expectChecksum(key, kept, crc.value);
        return VerifyOutcome.verified;
      });
    });
  }

  @override
  Stream<List<int>> readStream(String key) async* {
    checkNotDisposed();
    // Held before the manifest is read, and until the stream ends, fails or
    // is cancelled: while it is, the chunks of the generation it reads stay.
    final leave = await _holdRead(key);
    try {
      final manifest = await _readManifest(key);
      if (manifest == null) throw FileNotFoundError(key);
      final kept = verifyReads ? manifest.crc32 : null;
      final crc = kept == null ? null : Crc32();
      for (var i = 0; i < manifest.chunkCount; i++) {
        final chunk = await _readChunk(key, manifest.generation, i);
        crc?.add(chunk);
        yield chunk;
      }
      if (kept != null) _expectChecksum(key, kept, crc!.value);
    } on StorageError catch (error, stack) {
      final named = _named(error, [key]);
      if (identical(named, error)) rethrow;
      Error.throwWithStackTrace(named, stack);
    } finally {
      leave();
    }
  }

  @override
  Future<Uint8List> readRange(
    String key, {
    required int start,
    required int length,
  }) async {
    checkNotDisposed();
    return _naming([key], () => _readRange(key, start, length));
  }

  Future<Uint8List> _readRange(String key, int start, int length) =>
      readingObject(key, (manifest) async {
        final end = (start + length).clamp(0, manifest.totalSize);
        if (end <= start) return Uint8List(0);

        final firstChunk = start ~/ chunkSize;
        final lastChunk = (end - 1) ~/ chunkSize;

        final builder = BytesBuilder(copy: false);
        for (var i = firstChunk; i <= lastChunk; i++) {
          final chunk = await _readChunk(key, manifest.generation, i);
          final chunkStart = i * chunkSize;
          final sliceStart = (start > chunkStart) ? start - chunkStart : 0;
          final sliceEnd = (end < chunkStart + chunk.length)
              ? end - chunkStart
              : chunk.length;
          builder.add(chunk.sublist(sliceStart, sliceEnd));
        }
        return builder.takeBytes();
      });

  /// Reads [key] as one reader: [body] gets the manifest the read starts on,
  /// and the records of its generation stay until [body] has finished, even
  /// when the key is overwritten or deleted meanwhile. A key with no
  /// manifest is a [FileNotFoundError]. For a subclass whose [materialize]
  /// reads chunk records itself.
  @protected
  Future<T> readingObject<T>(
    String key,
    Future<T> Function(ChunkedManifest manifest) body,
  ) async {
    final leave = await _holdRead(key);
    try {
      final manifest = await _readManifest(key);
      if (manifest == null) throw FileNotFoundError(key);
      return await body(manifest);
    } finally {
      leave();
    }
  }

  /// Holds [key] as a reader, here and in the coordination, until the
  /// returned function is called (more than once is harmless). The hold waits
  /// only while a commit of the key removes its garbage.
  Future<void Function()> _holdRead(String key) async {
    final state = _states.putIfAbsent(key, _KeyState.new);
    state.readers++;
    final void Function() release;
    try {
      release = await _coordination.holdRead(key);
    } on Object {
      _leaveReader(key, state);
      rethrow;
    }
    var left = false;
    return () {
      if (left) return;
      left = true;
      release();
      _leaveReader(key, state);
    };
  }

  /// The last reader of this instance to leave runs the cleanup its key owes,
  /// if any; the reader does not wait for it, and a failure there leaves
  /// garbage for the next write of the key.
  void _leaveReader(String key, _KeyState state) {
    state.readers--;
    if (state.readers == 0 && state.cleanupOwed) _startCleanUp(key);
    _tidy(key);
  }

  /// Queues the cleanup [key] owes behind what runs on the key now.
  void _startCleanUp(String key) {
    if (_closing) return;
    late final Future<void> cleanup;
    cleanup = _queue
        .run(key, () => _cleanUp(key))
        .catchError((Object _) {})
        .whenComplete(() {
          _cleanups.remove(cleanup);
          _tidy(key);
        });
    _cleanups.add(cleanup);
  }

  /// Notes that [key] has chunk records a commit could not remove, because a
  /// reader held it. When this instance has no reader of the key, the cleanup
  /// is queued at once, since the reader that stopped the commit belongs to
  /// another instance or has left already.
  void _oweCleanUp(String key) {
    final state = _states.putIfAbsent(key, _KeyState.new);
    final alreadyOwed = state.cleanupOwed;
    state.cleanupOwed = true;
    if (state.readers == 0 && !alreadyOwed) _startCleanUp(key);
  }

  /// Removes the records of [key] the manifest does not name, now that no
  /// read of this instance is running, if no reader of any instance holds the
  /// key. A refusal because a reader of this instance arrived while the
  /// question was open is owed to that reader, which runs the cleanup when it
  /// leaves; any other refusal is another instance's reader, and the next
  /// commit or delete of any key, or the sweep, removes the records. Runs
  /// inside the queue for [key].
  Future<void> _cleanUp(String key) async {
    final state = _states[key];
    if (_closing || state == null || state.readers > 0) return;
    state.cleanupOwed = false;
    await _coordination.alone(key, (alone) async {
      if (!alone) {
        final here = _states[key];
        if (here != null && here.readers > 0) {
          here.cleanupOwed = true;
        } else {
          _owedByOthers(key);
        }
        return;
      }
      _owedElsewhere.remove(key);
      await _removeRecords(await _garbageAmong(key));
    });
  }

  /// Drops the entry of [key] when nothing is happening to it.
  void _tidy(String key) {
    final state = _states[key];
    if (state != null && state.isIdle) _states.remove(key);
  }

  // ══════════════════════════════════════════════════════════════════════
  // METADATA
  // ══════════════════════════════════════════════════════════════════════

  @override
  Future<ObjectInfo?> head(String key) async {
    checkNotDisposed();
    return _naming([key], () async {
      final manifest = await _readManifest(key);
      if (manifest == null) return null;
      return ObjectInfo(
        key: key,
        size: manifest.totalSize,
        contentType: manifest.contentType,
        metadata: manifest.metadata,
        lastModified: manifest.lastModified,
        encrypted: manifest.encrypted,
        version: manifest.version,
      );
    });
  }

  @override
  Future<bool> exists(String key) {
    checkNotDisposed();
    return _naming([key], () => _backing.exists(_manifestKey(key)));
  }

  // ══════════════════════════════════════════════════════════════════════
  // DELETE
  // ══════════════════════════════════════════════════════════════════════

  @override
  Future<void> delete(String key, {String? ifMatch}) async {
    checkNotDisposed();
    if (!_conditional) refuseMatchCondition(key, ifMatch);
    await _naming([key], () => _delete(key, ifMatch));
  }

  /// The manifest goes with the chunks it names, then every other chunk
  /// record of the key that no writer is filling: a deleted key leaves
  /// nothing behind. While a read of the key is in progress the chunks stay,
  /// and the cleanup that follows the last reader removes them.
  Future<void> _delete(String key, String? ifMatch) => _queue.run(
    key,
    () => _swap(
      key,
      ifMatch: ifMatch,
      apply: (round) async {
        final manifest = round.manifest;
        final store = _store;
        // Chunk records no manifest names are not objects: only a manifest is
        // noticed.
        if (manifest != null) {
          round.notice(before: manifest.totalSize);
          if (store != null) {
            await store.applyAtomically(
              puts: const {},
              deletes: [
                _manifestKey(key),
                ..._replacedBy(round, key, manifest),
              ],
              unchanged: _unchangedOf(key, manifest),
            );
          } else {
            // With the manifest gone the key reads as absent, and a failure
            // after it leaves garbage, never a manifest without its chunks.
            await _backing.delete(
              _manifestKey(key),
              ifMatch: _conditional ? manifest.version : null,
            );
          }
          round.after = 0;
        }
        if (store != null) {
          await _removeGarbageAfter(round, key);
        } else {
          await _removeRecords(await _garbageOf(round, key));
        }
      },
    ),
  );

  /// The chunk records [manifest] names, which the step that replaces or
  /// deletes that manifest removes with it: no question and no listing, since
  /// a manifest's chunks are no writer's any more, and the step holds only
  /// for that manifest. Empty when [manifest] is null, and when the round
  /// did not get the key alone ([source] says which key of a move the call is
  /// for): a reader may be on those chunks, and the cleanup [_garbageOf] owes
  /// removes them later.
  List<String> _replacedBy(
    _Round round,
    String key,
    ChunkedManifest? manifest, {
    bool source = false,
  }) {
    if (manifest == null || !(source ? round.sourceAlone : round.alone)) {
      return const [];
    }
    return [
      for (var index = 0; index < manifest.chunkCount; index++)
        chunkKeyFor(key, manifest.generation, index),
    ];
  }

  /// The chunk records of [key] that a round removes once its step has
  /// landed: those the manifest ([current], the one the round committed, or
  /// none) does not name and no writer is filling. Exact record keys only.
  /// Empty, and the cleanup owed, when the round did not get the key alone
  /// ([source] says which key of a move the call is for): nothing is removed
  /// now, and the cleanup does it later.
  Future<List<String>> _garbageOf(
    _Round round,
    String key, {
    ({int generation, int chunkCount})? current,
    bool source = false,
  }) async {
    if (!(source ? round.sourceAlone : round.alone)) {
      _oweCleanUp(key);
      return const [];
    }
    return _garbageAmong(key, current: current);
  }

  /// Removes what [_garbageOf] answers, over a chunk store, after a step that
  /// landed. The change is made by then, so a failure here is not the
  /// caller's: the cleanup is owed, and the sweep removes what it leaves.
  Future<void> _removeGarbageAfter(
    _Round round,
    String key, {
    ({int generation, int chunkCount})? current,
    bool source = false,
  }) async {
    try {
      await _removeRecords(
        await _garbageOf(round, key, current: current, source: source),
      );
    } on StorageError {
      _oweCleanUp(key);
    }
  }

  /// The chunk records of [key] that may be removed now, by a caller that
  /// holds the key alone: those among [records] or, when null, among the
  /// backing's, that [current] does not name, that no writer is filling, and
  /// that the manifest does not name when it is read after the writers were
  /// asked about.
  ///
  /// The order is what makes the answer hold without a condition on the
  /// manifest. A record was put by a writer holding its generation, or by a
  /// step that put its manifest with it. So a generation that has records and
  /// no writer is one whose write died or was discarded, or one that was
  /// committed; and one that was committed is the manifest's, or was replaced
  /// and is no manifest's again, since no write takes a generation twice
  /// (the one chance in 10^15 of [_newGeneration]). The manifest read last
  /// tells the two apart, and nothing that happens after it can make a record
  /// named here the object's.
  Future<List<String>> _garbageAmong(
    String key, {
    ({int generation, int chunkCount})? current,
    Iterable<String>? records,
  }) async {
    final listed = chunkRecordsOf(
      key,
      records ?? await _listKeys('$key$generationPrefix'),
    );
    bool named(
      ChunkRecord record,
      ({int generation, int chunkCount})? manifest,
    ) =>
        manifest != null &&
        record.generation == manifest.generation &&
        record.index < manifest.chunkCount;
    final candidates = [
      for (final record in listed)
        if (!named(record, current)) record,
    ];
    if (candidates.isEmpty) return const [];
    final filling = <int>{};
    for (final generation in {
      for (final record in candidates) record.generation,
    }) {
      if (generation != current?.generation &&
          await _coordination.isFilling(key, generation)) {
        filling.add(generation);
      }
    }
    final now = await _readManifest(key);
    final latest = now == null
        ? null
        : (generation: now.generation, chunkCount: now.chunkCount);
    return [
      for (final record in candidates)
        if (!filling.contains(record.generation) && !named(record, latest))
          record.recordKey,
    ];
  }

  /// Removes [recordKeys] by exact key: in one step over a chunk store, one
  /// at a time over any other backing.
  Future<void> _removeRecords(List<String> recordKeys) async {
    if (recordKeys.isEmpty) return;
    final store = _store;
    if (store != null) {
      await store.applyAtomically(puts: const {}, deletes: recordKeys);
      return;
    }
    for (final recordKey in recordKeys) {
      await _backing.delete(recordKey);
    }
  }

  /// Removes the chunk records [recordKeys] put by a write that failed. The
  /// failure being reported is the write's, so one that happens here is
  /// not reported: the records stay garbage for the next write of the key.
  Future<void> _discard(List<String> recordKeys) async {
    for (final recordKey in recordKeys) {
      try {
        await _backing.delete(recordKey);
      } on Object {
        // Garbage, removed by the next write of this key.
      }
    }
  }

  /// The keys of the backing records that begin with [prefix]. The prefix
  /// only narrows what is read: nothing is ever deleted by it.
  Future<List<String>> _listKeys(String prefix) async {
    final store = _store;
    if (store != null) return store.listKeys(prefix);
    return [for (final info in await _backing.list(prefix)) info.key];
  }

  /// The logical key of the manifest record [recordKey], or null when it is
  /// not a manifest record or its object's key does not begin with [prefix]:
  /// a raw prefix that ends inside the manifest suffix names no object.
  String? _manifestOwner(String recordKey, String prefix) {
    if (!recordKey.endsWith(manifestSuffix)) return null;
    final logicalKey = recordKey.substring(
      0,
      recordKey.length - manifestSuffix.length,
    );
    return logicalKey.startsWith(prefix) ? logicalKey : null;
  }

  @override
  Future<void> deletePrefix(String prefix) async {
    checkNotDisposed();
    // Holds every key under the prefix, so a commit of one lands before the
    // delete starts or after it ends.
    await _namingPrefix(
      prefix,
      () => _queue.runPrefix(prefix, () async {
        // Before the work and after it: a count that began in between is
        // spoiled by the second, also when the work fails part way.
        _reports.unknown(prefix);
        try {
          await _deletePrefix(prefix);
        } finally {
          _reports.unknown(prefix);
        }
      }),
    );
  }

  Future<void> _deletePrefix(String prefix) async {
    // A write that is filling a key under the prefix, in this instance or
    // another, loses its chunks to the delete below: its commit names its
    // chunk records as present, so it fails and never puts a manifest over
    // chunks that are gone.
    //
    // A prefix that is empty or ends in `/` is forwarded as it is. A record
    // is a key plus a suffix (`__manifest`, `__g<n>__c<m>`), a key cannot end
    // in `/`, and a suffix holds none, so every record that begins with such
    // a prefix belongs to an object whose key begins with it: the raw delete
    // is exact.
    if (prefix.isEmpty || prefix.endsWith('/')) {
      await _backing.deletePrefix(prefix);
      return;
    }
    // Any other prefix can end inside a record's suffix or inside another
    // key's `__g`: `a__g` begins the chunks of `a` and the records of
    // `a__gallery`. The objects whose KEY begins with it are removed whole,
    // by exact record keys, and so are the chunk records of keys that no
    // manifest names and whose key begins with it.
    final owned = <String, List<String>>{};
    for (final recordKey in await _listKeys(prefix)) {
      final isManifest = recordKey.endsWith(manifestSuffix);
      final owner = recordOwner(recordKey);
      if (owner == null || !owner.startsWith(prefix)) continue;
      final records = owned.putIfAbsent(owner, () => []);
      // The manifest goes first, as in [delete].
      if (isManifest) {
        records.insert(0, recordKey);
      } else {
        records.add(recordKey);
      }
    }

    final store = _store;
    if (store == null) {
      for (final records in owned.values) {
        for (final recordKey in records) {
          await _backing.delete(recordKey);
        }
      }
      return;
    }
    var batch = <String>[];
    for (final records in owned.values) {
      if (batch.isNotEmpty &&
          batch.length + records.length > _deletePrefixBatch) {
        await store.applyAtomically(puts: const {}, deletes: batch);
        batch = [];
      }
      batch.addAll(records);
    }
    if (batch.isNotEmpty) {
      await store.applyAtomically(puts: const {}, deletes: batch);
    }
  }

  /// The most records one atomic step of [deletePrefix] holds. An object's
  /// records are never split across steps, so each object goes whole or stays
  /// whole. A step holds one request per record, so the bound keeps a
  /// transaction from growing with the number of objects under the prefix.
  /// One object with more records than this (one over about 31 MiB at the
  /// default chunk size) is a step of its own, as large as the step `delete`
  /// takes for it.
  static const int _deletePrefixBatch = 500;

  // ══════════════════════════════════════════════════════════════════════
  // LIST
  // ══════════════════════════════════════════════════════════════════════

  @override
  Future<List<ObjectInfo>> list(String prefix) async {
    checkNotDisposed();
    return _namingPrefix(prefix, () => _list(prefix));
  }

  Future<List<ObjectInfo>> _list(String prefix) async {
    // Only manifest records contribute; chunks are skipped. The prefix is
    // raw, so it is matched against the logical key too: a prefix that ends
    // inside the manifest suffix names no object.
    final logicalKeys = [
      for (final recordKey in await _listKeys(prefix))
        if (recordKey.endsWith(manifestSuffix))
          recordKey.substring(0, recordKey.length - manifestSuffix.length),
    ].where((logicalKey) => logicalKey.startsWith(prefix)).toList();

    final results = <ObjectInfo>[];
    for (var i = 0; i < logicalKeys.length; i += _listBatch) {
      final batch = logicalKeys.sublist(
        i,
        i + _listBatch < logicalKeys.length
            ? i + _listBatch
            : logicalKeys.length,
      );
      final manifests = await Future.wait([
        for (final logicalKey in batch) _readManifest(logicalKey),
      ]);
      for (var j = 0; j < batch.length; j++) {
        final manifest = manifests[j];
        if (manifest == null) continue; // race with delete
        results.add(
          ObjectInfo(
            key: batch[j],
            size: manifest.totalSize,
            contentType: manifest.contentType,
            metadata: manifest.metadata,
            lastModified: manifest.lastModified,
            encrypted: manifest.encrypted,
            version: manifest.version,
          ),
        );
      }
    }
    return results;
  }

  /// Manifests read at once by [list] and [listPage]: bounded, so a large
  /// bucket never opens thousands of requests together.
  static const int _listBatch = 32;

  /// A page is a page of the backing's RECORDS, not of objects: an object's
  /// chunk records fill a page too. So a page may hold fewer than [limit]
  /// entries, or none, and its cursor is non-null until the records run out.
  ///
  /// Over a chunk store the cursor is `r` and the last record key examined,
  /// so a page of chunk records only still moves the walk on. Over any other
  /// backing the backing's own cursor is passed through unchanged. Each
  /// manifest of the page is read once; chunk records are never read.
  @override
  Future<ListPage> listPage(
    String prefix, {
    String? cursor,
    required int limit,
  }) async {
    checkNotDisposed();
    validatePageLimit(limit);
    return _namingPrefix(prefix, () => _listPage(prefix, cursor, limit));
  }

  Future<ListPage> _listPage(String prefix, String? cursor, int limit) async {
    final store = _store;
    final List<String> recordKeys;
    final String? next;
    if (store != null) {
      final after = cursorKey(cursor, _recordCursorTag, prefix);
      recordKeys = await store.listKeys(prefix, after: after, limit: limit);
      next = recordKeys.length < limit
          ? null
          : '$_recordCursorTag${recordKeys.last}';
    } else {
      final page = await _backing.listPage(
        prefix,
        cursor: cursor,
        limit: limit,
      );
      recordKeys = [for (final entry in page.entries) entry.key];
      next = page.cursor;
    }

    final logicalKeys = [
      for (final recordKey in recordKeys)
        if (_manifestOwner(recordKey, prefix) case final owner?) owner,
    ];
    final entries = <ObjectEntry>[];
    for (var i = 0; i < logicalKeys.length; i += _listBatch) {
      final batch = logicalKeys.sublist(
        i,
        i + _listBatch < logicalKeys.length
            ? i + _listBatch
            : logicalKeys.length,
      );
      final manifests = await Future.wait([
        for (final logicalKey in batch) _readManifest(logicalKey),
      ]);
      for (var j = 0; j < batch.length; j++) {
        final manifest = manifests[j];
        if (manifest == null) continue; // race with delete
        entries.add(
          ObjectEntry(
            key: batch[j],
            storedBytes: manifest.totalSize,
            lastModified: manifest.lastModified,
          ),
        );
      }
    }
    return ListPage(entries: entries, cursor: next);
  }

  /// Tag of a cursor over a chunk store: the key of the last record examined.
  static const String _recordCursorTag = 'r';

  // ══════════════════════════════════════════════════════════════════════
  // COPY
  // ══════════════════════════════════════════════════════════════════════

  @override
  Future<void> copy(String sourceKey, String destKey) async {
    checkNotDisposed();
    await _naming([sourceKey, destKey], () => _copy(sourceKey, destKey));
  }

  /// The source is read as one reader, so an overwrite of it meanwhile leaves
  /// the object the copy started on whole until the copy has read it.
  Future<void> _copy(String sourceKey, String destKey) =>
      readingObject(sourceKey, (manifest) async {
        await _writeChunkedStream(
          destKey,
          contentType: manifest.contentType,
          metadata: manifest.metadata,
          fill: (generation, put) async {
            for (var i = 0; i < manifest.chunkCount; i++) {
              await put(i, await _readChunk(sourceKey, manifest.generation, i));
            }
            return (
              chunkCount: manifest.chunkCount,
              totalSize: manifest.totalSize,
              crc32: manifest.crc32,
            );
          },
        );
      });

  // ══════════════════════════════════════════════════════════════════════
  // MOVE
  // ══════════════════════════════════════════════════════════════════════

  Future<void> _moveObject(String sourceKey, String destKey) async {
    checkNotDisposed();
    await _naming([sourceKey, destKey], () => _move(sourceKey, destKey));
  }

  /// Copies the chunk records under the destination's names one at a time,
  /// then commits in one step that puts the destination's manifest with the
  /// source manifest's written time and deletes every record of the source
  /// (and of a replaced destination's old generation): a crash leaves the
  /// source, or the destination, never both. The records a move that died
  /// before its step left under the destination's names are removed by the
  /// next write or delete of that key, as any dead write's are.
  ///
  /// A move changes its source, so it holds both keys from the read of the
  /// source's manifest to the end of the commit, the fill of the destination
  /// included: a write of either key asked for meanwhile commits after the
  /// move. The move reads its source as a reader while it copies, and lets go
  /// of that read when the copy is done, before the commit: the commit asks
  /// for both keys alone (source first, then destination, each without
  /// waiting) and removes the records of a key only when it got that key.
  /// A key it did not get keeps its records, and its cleanup is owed.
  ///
  /// The commit applies only if the source is still the manifest the move
  /// read. When another instance changed it meanwhile, the copy is discarded
  /// and the move starts again from the read of the source (a source that is
  /// gone by then is a [FileNotFoundError]), at most [_moveRounds] times.
  Future<void> _move(String sourceKey, String destKey) =>
      _queue.runAll([sourceKey, destKey], () async {
        for (var round = 0; round < _moveRounds; round++) {
          final leave = await _holdRead(sourceKey);
          try {
            final manifest = await _readManifest(sourceKey);
            if (manifest == null) throw FileNotFoundError(sourceKey);
            await _writeChunkedStream(
              destKey,
              contentType: manifest.contentType,
              metadata: manifest.metadata,
              writtenAt: manifest.lastModified,
              removeSource: sourceKey,
              sourceManifest: manifest,
              afterFill: leave,
              fill: (generation, put) async {
                for (var i = 0; i < manifest.chunkCount; i++) {
                  await put(
                    i,
                    await _readChunk(sourceKey, manifest.generation, i),
                  );
                }
                return (
                  chunkCount: manifest.chunkCount,
                  totalSize: manifest.totalSize,
                  crc32: manifest.crc32,
                );
              },
            );
            return;
          } on PreconditionFailedError catch (error) {
            if (error.key != _manifestKey(sourceKey)) rethrow;
          } finally {
            leave();
          }
        }
        throw WriteError(sourceKey, cause: 'the object kept changing');
      });

  /// The most times a move reads its source again because another instance
  /// changed it before the commit.
  static const int _moveRounds = 8;

  // ══════════════════════════════════════════════════════════════════════
  // METADATA UPDATE
  // ══════════════════════════════════════════════════════════════════════

  @override
  Future<void> updateMetadata(
    String key, {
    String? contentType,
    Map<String, String> metadata = const {},
    String? ifMatch,
  }) async {
    checkNotDisposed();
    if (!_conditional) refuseMatchCondition(key, ifMatch);
    _refuseOwnNames(key, metadata);
    await _naming([
      key,
    ], () => _updateMetadata(key, contentType, metadata, ifMatch));
  }

  Future<void> _updateMetadata(
    String key,
    String? contentType,
    Map<String, String> metadata,
    String? ifMatch,
  ) async {
    final store = _store;
    try {
      if (store != null) {
        // Read and written in one step: a write that commits a new
        // generation meanwhile keeps its pointer, and a version asked for is
        // checked in the same step.
        await store.changeMetadata(_manifestKey(key), (_, current) {
          final counts = _manifestCounts(current);
          return (
            contentType: contentType,
            metadata: _manifestMetadata(
              generation: counts.generation,
              chunkCount: counts.chunkCount,
              totalSize: counts.totalSize,
              crc32: counts.crc32,
              metadata: metadata,
            ),
          );
        }, ifMatch: ifMatch);
        return;
      }
      // The read and the write are one step of the key's queue, so a write
      // of this process cannot commit a new generation between them; over a
      // backing with conditions the write also holds only for the manifest
      // that was read, so a write of another instance is never overwritten.
      await _queue.run(
        key,
        () => _swap(
          key,
          ifMatch: ifMatch,
          removesGarbage: false,
          apply: (round) async {
            final manifest = round.manifest;
            if (manifest == null) throw FileNotFoundError(key);
            await _backing.updateMetadata(
              _manifestKey(key),
              contentType: contentType,
              metadata: _manifestMetadata(
                generation: manifest.generation,
                chunkCount: manifest.chunkCount,
                totalSize: manifest.totalSize,
                crc32: manifest.crc32,
                metadata: metadata,
              ),
              ifMatch: _conditional ? manifest.version : null,
            );
          },
        ),
      );
    } on FileNotFoundError {
      throw FileNotFoundError(key);
    }
  }

  // ══════════════════════════════════════════════════════════════════════
  // SWEEP
  // ══════════════════════════════════════════════════════════════════════

  /// Removes the chunk records no manifest names and no writer is filling,
  /// for every key of the store, including keys that are never written again
  /// (what a tab that died mid-stream left behind).
  ///
  /// Walks every record key of the backing in pages of [_sweepPage], and
  /// yields to the event loop between pages. For each key that owns chunk
  /// records on a page it asks for the key alone, without waiting, and skips
  /// it when a reader or a commit has it: the next sweep, commit or delete of
  /// the key removes them. It stops between pages when the layer is closing;
  /// [dispose] waits for the page in flight. It reports nothing to the
  /// stored-bytes reporter, since garbage is not an object. A failure ends
  /// the sweep and is thrown to the caller.
  ///
  /// Over a store several instances share, call it only through a
  /// coordination that reaches them all ([ChunkCoordination.acrossInstances]):
  /// with one that does not, it can remove what another instance is filling.
  Future<void> sweep() {
    checkNotDisposed();
    final run = _namingPrefix('', _sweep);
    late final Future<void> tracked;
    tracked = run.then((_) {}, onError: (Object _) {}).whenComplete(() {
      _cleanups.remove(tracked);
    });
    _cleanups.add(tracked);
    return run;
  }

  /// Record keys read at once by [sweep].
  static const int _sweepPage = 500;

  Future<void> _sweep() async {
    final store = _store;
    String? after;
    String? cursor;
    while (!_closing) {
      final List<String> recordKeys;
      final bool last;
      if (store != null) {
        recordKeys = await store.listKeys('', after: after, limit: _sweepPage);
        if (recordKeys.isNotEmpty) after = recordKeys.last;
        last = recordKeys.length < _sweepPage;
      } else {
        final page = await _backing.listPage(
          '',
          cursor: cursor,
          limit: _sweepPage,
        );
        recordKeys = [for (final entry in page.entries) entry.key];
        cursor = page.cursor;
        last = cursor == null;
      }
      final byOwner = <String, List<String>>{};
      for (final recordKey in recordKeys) {
        final owner = chunkRecordOwner(recordKey)?.key;
        if (owner != null) byOwner.putIfAbsent(owner, () => []).add(recordKey);
      }
      final owners = byOwner.entries.toList();
      for (var i = 0; i < owners.length; i += _listBatch) {
        if (_closing) return;
        final batch = owners.sublist(
          i,
          i + _listBatch < owners.length ? i + _listBatch : owners.length,
        );
        // Without a hold: a key whose chunk records the manifest names all
        // costs this one read.
        final manifests = await Future.wait([
          for (final MapEntry(key: owner) in batch) _readManifest(owner),
        ]);
        for (var j = 0; j < batch.length; j++) {
          if (_closing) return;
          final MapEntry(key: owner, value: records) = batch[j];
          final candidates = _notNamedBy(owner, records, manifests[j]);
          if (candidates.isNotEmpty) await _sweepKey(owner, candidates);
        }
      }
      if (last) return;
      await Future<void>.delayed(Duration.zero);
    }
  }

  /// The chunk records among [records] (record keys of [key] on one page)
  /// that [manifest], read without a hold, does not name.
  List<String> _notNamedBy(
    String key,
    List<String> records,
    ChunkedManifest? manifest,
  ) => [
    for (final record in chunkRecordsOf(key, records))
      if (!(manifest != null &&
          record.generation == manifest.generation &&
          record.index < manifest.chunkCount))
        record.recordKey,
  ];

  /// Removes, from the chunk [records] of [key] that a first, unheld read of
  /// the manifest did not name, those the manifest still does not name and no
  /// writer fills ([_garbageAmong]), if the key is held alone.
  Future<void> _sweepKey(String key, List<String> records) =>
      _coordination.alone(key, (alone) async {
        if (!alone) return;
        await _removeRecords(await _garbageAmong(key, records: records));
      });

  // ══════════════════════════════════════════════════════════════════════
  // MATERIALIZE — platform-specific, must be provided by subclass
  // ══════════════════════════════════════════════════════════════════════

  @override
  Future<MaterializedFile> materialize(
    String key, {
    bool decrypt = true,
    bool exclusive = false,
  }) {
    checkNotDisposed();
    throw UnimplementedError(
      'ChunkedBackend does not implement materialize directly. '
      'Subclass it with a platform-specific materialize (Blob URL on '
      'web, file path on native) or wrap it in a decorator.',
    );
  }

  // ══════════════════════════════════════════════════════════════════════
  // INTERNAL — chunk + manifest record I/O via the backing adapter
  // ══════════════════════════════════════════════════════════════════════

  // ── The key rule ──
  //
  // A key is an object or a folder of objects, never both: `a` and `a/x`
  // cannot both hold an object. A new object's key is refused when an ancestor
  // is an object (its manifest record exists) or when a manifest record lies
  // under `<key>/`.

  /// Throws a [KeyConflictError] when [key] cannot become an object, with
  /// separate calls to the backing. Over a chunk store this is only the early
  /// check of a streamed write; the commit's own check is the one that
  /// counts. Without a chunk store it is the whole check, and two writers can
  /// pass each other: the first to commit wins and the second leaves both
  /// keys in the store.
  ///
  /// A key that already holds an object is never refused: replacing it
  /// creates no conflict, and a store written by an earlier version may hold
  /// an object and one below it. Its own manifest is looked up only when a
  /// conflict is found.
  Future<void> _requireFreeKey(String key) async {
    final conflict = await _conflictOf(key);
    if (conflict == null) return;
    if (await _backing.exists(_manifestKey(key))) return;
    throw KeyConflictError(key, conflictsWith: conflict);
  }

  /// The key of an object that stands in the way of a new object at [key]:
  /// its nearest ancestor that is an object, else an object below it.
  Future<String?> _conflictOf(String key) async {
    for (final ancestor in keyAncestors(key)) {
      if (await _backing.exists(_manifestKey(ancestor))) return ancestor;
    }
    final prefix = '$key/';
    final store = _store;
    String? after;
    String? cursor;
    while (true) {
      final List<String> recordKeys;
      if (store != null) {
        recordKeys = await store.listKeys(
          prefix,
          after: after,
          limit: _keyRulePage,
        );
        if (recordKeys.isNotEmpty) after = recordKeys.last;
      } else {
        final page = await _backing.listPage(
          prefix,
          cursor: cursor,
          limit: _keyRulePage,
        );
        recordKeys = [for (final entry in page.entries) entry.key];
        cursor = page.cursor;
      }
      for (final recordKey in recordKeys) {
        if (recordKey.endsWith(manifestSuffix)) {
          return recordKey.substring(
            0,
            recordKey.length - manifestSuffix.length,
          );
        }
      }
      final last = store != null
          ? recordKeys.length < _keyRulePage
          : cursor == null;
      if (last) return null;
    }
  }

  /// Records read at once while looking for an object under a key.
  static const int _keyRulePage = 64;

  /// [ChunkStoreBacking.applyAtomically] for a write that creates [key]: the
  /// step also checks the key rule, and a conflict names the keys the caller
  /// used.
  Future<void> _applyCreating(
    ChunkStoreBacking store,
    String key, {
    required Map<String, ({Uint8List bytes, WriteOptions options})> puts,
    required List<String> deletes,
    required Map<String, String?> unchanged,
    List<String> present = const [],
    Map<String, DateTime> writtenAt = const {},
  }) async {
    try {
      await store.applyAtomically(
        puts: puts,
        deletes: deletes,
        writtenAt: writtenAt,
        unchanged: unchanged,
        present: present,
        absent: [
          for (final ancestor in keyAncestors(key)) _manifestKey(ancestor),
        ],
        noManifestUnder: '$key/',
        unlessExists: _manifestKey(key),
      );
    } on KeyConflictError catch (error, stack) {
      Error.throwWithStackTrace(
        KeyConflictError(key, conflictsWith: error.conflictsWith),
        stack,
      );
    }
  }

  Future<void> _putChunk(
    String key,
    int generation,
    int index,
    Uint8List bytes,
  ) => _backing.write(chunkKeyFor(key, generation, index), bytes);

  /// A chunk the backing lacks is [FileNotFoundError] for [key] when the key
  /// no longer holds that generation (another process, or a prefix delete,
  /// removed the object this read started on), and [CorruptedFileError] when
  /// it still does.
  Future<Uint8List> _readChunk(String key, int generation, int index) async {
    try {
      return await _backing.read(chunkKeyFor(key, generation, index));
    } on FileNotFoundError {
      final now = await _readManifest(key);
      if (now == null || now.generation != generation) {
        throw FileNotFoundError(key);
      }
      throw CorruptedFileError(
        key,
        cause: 'Missing chunk $index referenced by manifest',
      );
    }
  }

  /// Puts the manifest of [key] over a backing with no chunk store. Over a
  /// backing with conditions it holds only for the manifest [replaced], the
  /// one the change was decided from: none for `ifAbsent`, else its version.
  Future<void> _writeManifest(
    String key, {
    required int generation,
    required int chunkCount,
    required int totalSize,
    required int? crc32,
    required ChunkedManifest? replaced,
    String? contentType,
    Map<String, String> metadata = const {},
  }) async {
    // Manifest is encoded into the metadata of an empty backing record.
    // Backings store metadata via WriteOptions — same path everything else
    // already goes through. Reading is symmetric: head() returns the
    // metadata back out.
    final put = _manifestPut(
      generation: generation,
      chunkCount: chunkCount,
      totalSize: totalSize,
      crc32: crc32,
      contentType: contentType,
      metadata: metadata,
    );
    await _backing.write(
      _manifestKey(key),
      put.bytes,
      _conditional
          ? WriteOptions(
              contentType: put.options.contentType,
              metadata: put.options.metadata,
              ifAbsent: replaced == null,
              ifMatch: replaced?.version,
            )
          : put.options,
    );
  }

  ({Uint8List bytes, WriteOptions options}) _manifestPut({
    required int generation,
    required int chunkCount,
    required int totalSize,
    required int? crc32,
    String? contentType,
    Map<String, String> metadata = const {},
  }) => (
    bytes: Uint8List(0),
    options: WriteOptions(
      contentType: contentType,
      metadata: _manifestMetadata(
        generation: generation,
        chunkCount: chunkCount,
        totalSize: totalSize,
        crc32: crc32,
        metadata: metadata,
      ),
    ),
  );

  Map<String, String> _manifestMetadata({
    required int generation,
    required int chunkCount,
    required int totalSize,
    required int? crc32,
    required Map<String, String> metadata,
  }) => {
    ...metadata,
    metaGeneration: '$generation',
    metaChunkCount: '$chunkCount',
    metaTotalSize: '$totalSize',
    if (crc32 != null) metaCrc32: Crc32.text(crc32),
  };

  Future<ChunkedManifest?> _readManifest(String key) async {
    final info = await _backing.head(_manifestKey(key));
    if (info == null) return null;
    return _decodeManifest(info);
  }

  static final RegExp _crcText = RegExp(r'^[0-9a-f]{8}$');

  ({int generation, int chunkCount, int totalSize, int? crc32}) _manifestCounts(
    Map<String, String> raw,
  ) {
    final crc = raw[metaCrc32];
    return (
      generation: int.tryParse(raw[metaGeneration] ?? '') ?? 0,
      chunkCount: int.tryParse(raw[metaChunkCount] ?? '') ?? 0,
      totalSize: int.tryParse(raw[metaTotalSize] ?? '') ?? 0,
      crc32: crc != null && _crcText.hasMatch(crc)
          ? int.parse(crc, radix: 16)
          : null,
    );
  }

  ChunkedManifest _decodeManifest(ObjectInfo info) {
    final raw = info.metadata;
    final counts = _manifestCounts(raw);
    final userMeta = {
      for (final entry in raw.entries)
        if (!chunkedMetadataNames.contains(entry.key)) entry.key: entry.value,
    };
    return ChunkedManifest(
      generation: counts.generation,
      chunkCount: counts.chunkCount,
      totalSize: counts.totalSize,
      crc32: counts.crc32,
      contentType: info.contentType,
      metadata: userMeta,
      lastModified: info.lastModified,
      encrypted: info.encrypted,
      version: info.version,
    );
  }

  // ── Lifecycle ──

  @override
  String get disposeLabel => 'ChunkedBackend';

  @override
  Future<void> dispose() async {
    // Ownership rule: the backing backend is caller-provided, so its
    // creator disposes it — this layer only arms its own guard. A cleanup
    // that is running finishes first; one that has not started never does.
    _closing = true;
    await settled();
    markDisposed();
  }
}

/// What [ChunkedBackend] holds for one key while something is going on.
final class _KeyState {
  /// Reads of the key in progress in this instance.
  int readers = 0;

  /// Streamed or unqueued writes of the key filling a generation in this
  /// instance.
  int fills = 0;

  /// Chunk records of the key wait for the readers to be gone.
  bool cleanupOwed = false;

  bool get isIdle => readers == 0 && fills == 0 && !cleanupOwed;
}

/// The mover a [ChunkedBackend] over a chunk store offers.
final class _ChunkedMover implements ObjectMover {
  _ChunkedMover(this._backend);

  final ChunkedBackend _backend;

  @override
  Future<void> move(String sourceKey, String destKey) =>
      _backend._moveObject(sourceKey, destKey);
}

/// What one round of a change of an object reports to the stored-bytes
/// reporter: the object is noticed once the manifest it replaces is read, and
/// closed when the round ends, with what is true by then.
final class _Round {
  _Round._(
    this._reports,
    this._key,
    this.manifest, {
    required this.alone,
    required this.sourceAlone,
  });

  final StoredBytesReports _reports;
  final String _key;

  /// Whether the round holds the key alone: only then does it remove chunk
  /// records the manifest does not name.
  final bool alone;

  /// The same for the source a move removes.
  final bool sourceAlone;

  /// The manifest of the object as this round read it, null when the key
  /// holds none.
  final ChunkedManifest? manifest;

  /// The size the object has after this round: its size before until the
  /// round sets it, once the change has landed.
  int after = 0;

  /// Whether the step also removed the source of a move.
  bool sourceGone = false;

  bool _noticed = false;
  int _before = 0;
  String? _source;
  int _sourceSize = 0;

  /// Announces the change of the object, with [before] its size now, and of
  /// the move's [source] of [sourceSize] bytes when there is one.
  void notice({required int before, String? source, int sourceSize = 0}) {
    _noticed = true;
    _before = before;
    after = before;
    _source = source;
    _sourceSize = sourceSize;
    _reports.changing(_key, before: before);
    if (source != null) _reports.changing(source, before: sourceSize);
  }

  void _close() {
    if (!_noticed) return;
    _reports.changed(_key, before: _before, after: after);
    final source = _source;
    if (source != null) {
      _reports.changed(
        source,
        before: _sourceSize,
        after: sourceGone ? 0 : _sourceSize,
      );
    }
  }
}

/// In-memory representation of a manifest record.
class ChunkedManifest {
  /// In-memory decode of one manifest record.
  const ChunkedManifest({
    required this.generation,
    required this.chunkCount,
    required this.totalSize,
    required this.contentType,
    required this.metadata,
    required this.lastModified,
    required this.encrypted,
    this.crc32,
    this.version,
  });

  /// CRC-32 of the object's bytes as the layer stored them; null when the
  /// object was written without a checksum.
  final int? crc32;

  /// The version of the manifest record, which is the version of the object:
  /// null over a backing that keeps none.
  final String? version;

  /// Write generation whose chunk records this manifest points at. Each
  /// overwrite bumps it, so an in-flight write never touches the records
  /// a reader may be following.
  final int generation;

  /// Number of chunk records in [generation].
  final int chunkCount;

  /// Logical object size in bytes (the sum of all chunks).
  final int totalSize;

  /// Stored content type, if any.
  final String? contentType;

  /// User metadata (the manifest's own bookkeeping keys stripped).
  final Map<String, String> metadata;

  /// The manifest record's own timestamp — when the object last changed.
  final DateTime lastModified;

  /// Whether the store below reports the manifest record as encrypted.
  final bool encrypted;
}
