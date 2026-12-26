import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/src/backends/part_store/part_store.dart';
import 'package:cellar/src/backends/part_store/spec_checked_part_store.dart';
import 'package:cellar/src/backends/part_store/store/generation_holds.dart';
import 'package:cellar/src/backends/part_store/store/part_changes.dart';
import 'package:cellar/src/backends/part_store/store/part_listing.dart';
import 'package:cellar/src/backends/part_store/store/part_reads.dart';
import 'package:cellar/src/backends/part_store/store/part_records.dart';
import 'package:cellar/src/backends/part_store/store/part_sweep.dart';
import 'package:cellar/src/backends/part_store/store/part_writes.dart';
import 'package:cellar/src/backends/part_store/store/store_mark.dart';
import 'package:cellar/src/contract/backend_capabilities.dart';
import 'package:cellar/src/contract/capabilities/age_stamper.dart';
import 'package:cellar/src/contract/capabilities/cellar_names_stamper.dart';
import 'package:cellar/src/contract/capabilities/leftover_sweeper.dart';
import 'package:cellar/src/contract/capabilities/object_mover.dart';
import 'package:cellar/src/contract/capabilities/object_verifier.dart';
import 'package:cellar/src/contract/capabilities/store_clearer.dart';
import 'package:cellar/src/contract/capabilities/stored_bytes.dart';
import 'package:cellar/src/contract/dispose_guard.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/list_page.dart';
import 'package:cellar/src/contract/object_info.dart';
import 'package:cellar/src/contract/storage_backend.dart';
import 'package:cellar/src/contract/write_options.dart';
import 'package:cellar/src/foundation/key_queue.dart';
import 'package:meta/meta.dart';

export 'format/part_store_format.dart';

/// The engine that turns a [PartStore] into a whole [StorageBackend].
///
/// Each object is one record in the record space, naming a generation, a part
/// size and a part count, and its bytes are the parts of that generation in the
/// part space. A write puts its parts first, then commits with one write of the
/// record, conditional when the store checks conditions. A delete removes the
/// record alone. The parts of the generation that a replaced or deleted record
/// named are removed afterwards, or by the sweep. A move writes the
/// destination's record and deletes the source's, and copies no part.
final class PartStoreBackend
    with DisposeGuard
    implements
        StorageBackend,
        ObjectVerifier,
        ObjectMover,
        AgeStamper,
        StoreClearer {
  /// A backend over [store].
  ///
  /// [partSize] is the largest part a write makes; absent it is the store's
  /// [PartStore.maxValueBytes]. It may not exceed that limit. A copy keeps the
  /// part size of its source.
  ///
  /// With [checksum] every object is stored with the CRC-32 of its bytes in
  /// its record; with [verifyReads] a whole read and a streamed read are
  /// compared with it when the record has one.
  PartStoreBackend({
    required PartStore store,
    int? partSize,
    this.checksum = false,
    this.verifyReads = false,
  }) : _store = SpecCheckedPartStore(store),
       _conditional = store.capabilities.conditions,
       partSize = partSize ?? store.maxValueBytes {
    if (store.maxValueBytes < 1) {
      throw ArgumentError.value(
        store.maxValueBytes,
        'store.maxValueBytes',
        'must be at least 1',
      );
    }
    if (this.partSize < 1) {
      throw ArgumentError.value(
        this.partSize,
        'partSize',
        'must be at least 1',
      );
    }
    if (this.partSize > store.maxValueBytes) {
      throw ArgumentError.value(
        this.partSize,
        'partSize',
        'above the store limit of ${store.maxValueBytes} bytes',
      );
    }
  }

  late final PartRecords _records = PartRecords(
    store: _store,
    conditional: _conditional,
    partSize: partSize,
    checksum: checksum,
  );
  late final StoreMark _mark = StoreMark(
    store: _store,
    conditional: _conditional,
  );
  late final GenerationHolds _holds = GenerationHolds(
    records: _records,
    store: _store,
    queue: _queue,
    mark: _mark,
  );
  late final PartSweep _sweeper = PartSweep(
    holds: _holds,
    mark: _mark,
    records: _records,
    checkNotDisposed: checkNotDisposed,
    store: _store,
  );
  late final PartWrites _writes = PartWrites(
    holds: _holds,
    mark: _mark,
    records: _records,
    checkNotDisposed: checkNotDisposed,
    checksum: checksum,
    partSize: partSize,
    queue: _queue,
    store: _store,
    reports: _reports,
    conditional: _conditional,
  );
  late final PartReads _reader = PartReads(
    holds: _holds,
    mark: _mark,
    records: _records,
    store: _store,
    checkNotDisposed: checkNotDisposed,
    verifyReads: verifyReads,
  );
  late final PartChanges _changes = PartChanges(
    holds: _holds,
    mark: _mark,
    reader: _reader,
    records: _records,
    sweeper: _sweeper,
    writes: _writes,
    checkNotDisposed: checkNotDisposed,
    conditional: _conditional,
    queue: _queue,
    store: _store,
    reports: _reports,
  );
  late final PartListing _listing = PartListing(
    mark: _mark,
    records: _records,
    checkNotDisposed: checkNotDisposed,
    store: _store,
  );

  final SpecCheckedPartStore _store;

  /// Whether the store checks conditions in its own writes.
  final bool _conditional;

  /// The largest part a write makes; a copy keeps the part size of its source.
  final int partSize;

  /// Whether every record keeps the CRC-32 of its object's bytes.
  final bool checksum;

  /// Whether a whole read is checked against the record's checksum.
  final bool verifyReads;

  final KeyQueue _queue = KeyQueue();
  final StoredBytesEmitter _reports = StoredBytesEmitter();

  /// Where generations and revisions come from; a test replaces it to make
  /// two writers draw the same one.
  @visibleForTesting
  static Random get random => PartRecords.random;

  @visibleForTesting
  static set random(Random value) => PartRecords.random = value;

  /// The time a new generation is named for; a test replaces it.
  @visibleForTesting
  static DateTime Function() get generationTime => PartRecords.generationTime;

  @visibleForTesting
  static set generationTime(DateTime Function() value) =>
      PartRecords.generationTime = value;

  @override
  String get disposeLabel => 'PartStoreBackend';

  late final _PartLeftovers _leftovers = _PartLeftovers(this);

  @override
  late final BackendCapabilities capabilities = BackendCapabilities(
    volumes: null,
    mover: _PartMover(this),
    storedBytes: _reports,
    conditions: _conditional,
    encryption: false,
    otherWriters: null,
    verifier: this,
    materializer: null,
    persistence: null,
    leftovers: _leftovers,
    ageStamps: _conditional ? _PartStamper(this) : null,
    clearer: this,
    keyLocks: null,
    storeAccess: null,
  );

  @override
  Future<void> write(
    String key,
    Uint8List bytes, [
    WriteOptions options = const WriteOptions(),
  ]) => _keyed([key], () => _writes.write(key, bytes, options));

  @override
  Future<void> writeStream(
    String key,
    Stream<List<int>> byteStream, [
    WriteOptions options = const WriteOptions(),
  ]) => _keyed([key], () => _writes.writeStream(key, byteStream, options));

  @override
  Future<Uint8List> read(String key) => _keyed([key], () => _reader.read(key));

  @override
  Stream<List<int>> readStream(String key) =>
      _keyedStream(key, () => _reader.readStream(key));

  @override
  Future<Uint8List> readRange(
    String key, {
    required int start,
    required int length,
  }) =>
      _keyed([key], () => _reader.readRange(key, start: start, length: length));

  @override
  Future<VerifyOutcome> verify(String key) =>
      _keyed([key], () => _reader.verify(key));

  // ── Metadata and presence ───────────────────────────────────────────

  @override
  Future<ObjectInfo?> head(String key) =>
      _keyed([key], () => _reader.head(key));

  @override
  Future<bool> exists(String key) => _keyed([key], () => _reader.exists(key));

  @override
  Future<void> replaceMetadata(
    String key, {
    String? contentType,
    Map<String, String> metadata = const {},
    String? ifMatch,
  }) => _keyed(
    [key],
    () => _changes.replaceMetadata(
      key,
      contentType: contentType,
      metadata: metadata,
      ifMatch: ifMatch,
    ),
  );

  // ── Delete ──────────────────────────────────────────────────────────

  @override
  Future<void> delete(String key, {String? ifMatch}) =>
      _keyed([key], () => _changes.delete(key, ifMatch: ifMatch));

  @override
  Future<void> deletePrefix(String prefix) => _changes.deletePrefix(prefix);

  /// Removes every record and part; the format mark stays, unchanged. A store
  /// whose mark this build may not change is refused with
  /// [IncompatibleStoreError] before anything is removed.
  @override
  Future<void> clear() => _changes.clear();

  // ── List ────────────────────────────────────────────────────────────

  @override
  Future<ListPage> listPage(
    String prefix, {
    String? cursor,
    required int limit,
    bool withInfo = false,
  }) => _listing.listPage(
    prefix,
    cursor: cursor,
    limit: limit,
    withInfo: withInfo,
  );

  @override
  Stream<ObjectEntry> walk(String prefix, {bool withInfo = false}) =>
      _listing.walk(prefix, withInfo: withInfo);

  // ── Copy and move ───────────────────────────────────────────────────

  @override
  Future<void> copy(String sourceKey, String destKey) =>
      _keyed([sourceKey, destKey], () => _changes.copy(sourceKey, destKey));

  @override
  Future<void> move(String sourceKey, String destKey) =>
      _moveRewriting(sourceKey, destKey, (metadata) => metadata);

  Future<void> _moveRewriting(
    String sourceKey,
    String destKey,
    Map<String, String> Function(Map<String, String> sourceMetadata) rewrite,
  ) => _keyed([
    sourceKey,
    destKey,
  ], () => _changes.move(sourceKey, destKey, rewrite));

  // ── Age stamp ───────────────────────────────────────────────────────

  @override
  Future<void> stamp(
    String key, {
    required DateTime agedFrom,
    required String ifMatch,
  }) => _keyed([
    key,
  ], () => _changes.stamp(key, agedFrom: agedFrom, ifMatch: ifMatch));

  @override
  Future<void> dispose() async {
    _holds.closing = true;
    await _holds.settled();
    markDisposed();
  }
}

final RegExp _partShapedKey = RegExp(r'^part-space/[0-9a-f]{32}/');

/// The call on [keys] once none of them is a key the part space owns; such a
/// key is refused before the store is called.
Future<T> _keyed<T>(Iterable<String> keys, Future<T> Function() call) {
  for (final key in keys) {
    if (_partShapedKey.hasMatch(key)) {
      return Future<T>.error(_partShapeError(key));
    }
  }
  return call();
}

/// The stream of [call] once [key] is not a key the part space owns.
Stream<T> _keyedStream<T>(String key, Stream<T> Function() call) {
  if (_partShapedKey.hasMatch(key)) {
    return Stream<T>.error(_partShapeError(key));
  }
  return call();
}

InvalidKeyError _partShapeError(String key) => InvalidKeyError(
  key,
  'a key may not begin with part-space/, 32 hex digits and /',
);

/// Completes when every cleanup [backend] left owed has finished. Only the
/// VM tests call it, through this library's src path.
@visibleForTesting
Future<void> partStoreSettled(PartStoreBackend backend) =>
    backend._holds.settled();

/// The mover the engine offers as `capabilities.mover`.
final class _PartMover implements MetadataRewritingMover {
  _PartMover(this._backend);

  final PartStoreBackend _backend;

  @override
  Future<void> move(String sourceKey, String destKey) =>
      _backend.move(sourceKey, destKey);

  @override
  Future<void> moveRewritingMetadata(
    String sourceKey,
    String destKey,
    Map<String, String> Function(Map<String, String> sourceMetadata) rewrite,
  ) => _backend._moveRewriting(sourceKey, destKey, rewrite);
}

/// The stamper the engine offers as `capabilities.ageStamps`.
final class _PartStamper implements AgeStamper, CellarNamesStamper {
  _PartStamper(this._backend);

  final PartStoreBackend _backend;

  @override
  Future<void> stamp(
    String key, {
    required DateTime agedFrom,
    required String ifMatch,
  }) => _backend.stamp(key, agedFrom: agedFrom, ifMatch: ifMatch);

  /// A part store has no durability levels, so [durable] changes nothing here.
  @override
  Future<void> stampCellarNames(
    String key,
    Map<String, String> Function(Map<String, String> metadata) rewrite, {
    String? ifMatch,
    bool durable = true,
  }) => _keyed([
    key,
  ], () => _backend._changes.stampCellarNames(key, rewrite, ifMatch: ifMatch));
}

/// The sweeper the engine offers as `capabilities.leftovers`.
final class _PartLeftovers implements LeftoverSweeper {
  _PartLeftovers(this._backend);

  final PartStoreBackend _backend;

  @override
  Future<void> sweep({DateTime? deletionNow}) =>
      _backend._sweeper.run(deletionNow: deletionNow);
}
