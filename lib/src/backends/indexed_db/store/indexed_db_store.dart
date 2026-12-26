import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/src/backends/indexed_db/indexed_db_opening.dart';
import 'package:cellar/src/backends/indexed_db/store/generation_leases.dart';
import 'package:cellar/src/backends/indexed_db/store/idb_connection.dart';
import 'package:cellar/src/backends/indexed_db/store/idb_transactions.dart';
import 'package:cellar/src/backends/indexed_db/store/object_changes.dart';
import 'package:cellar/src/backends/indexed_db/store/object_listing.dart';
import 'package:cellar/src/backends/indexed_db/store/object_reads.dart';
import 'package:cellar/src/backends/indexed_db/store/object_records.dart';
import 'package:cellar/src/backends/indexed_db/store/object_rows.dart';
import 'package:cellar/src/backends/indexed_db/store/object_transfers.dart';
import 'package:cellar/src/backends/indexed_db/store/object_writes.dart';
import 'package:cellar/src/contract/storage_notice.dart';
import 'package:web/web.dart' as web;
import 'package:cellar/src/backends/indexed_db/store/old_objects_host.dart';
import 'package:cellar/src/backends/indexed_db/store/older_objects.dart';
import 'package:cellar/src/backends/indexed_db/store/volume_registry.dart';
import 'package:cellar/src/contract/capabilities/age_stamper.dart';
import 'package:cellar/src/contract/capabilities/cellar_names_stamper.dart';
import 'package:cellar/src/contract/capabilities/object_mover.dart';
import 'package:cellar/src/contract/capabilities/object_verifier.dart';
import 'package:cellar/src/contract/capabilities/other_writers.dart';
import 'package:cellar/src/contract/capabilities/stored_bytes.dart';
import 'package:cellar/src/contract/dispose_guard.dart';
import 'package:cellar/src/contract/durability.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/list_page.dart';
import 'package:cellar/src/contract/materialized_object.dart';
import 'package:cellar/src/contract/object_info.dart';
import 'package:cellar/src/contract/store_access.dart';
import 'package:cellar/src/contract/volume.dart';
import 'package:cellar/src/contract/write_options.dart';
import 'package:cellar/src/format/record_check.dart';
import 'package:cellar/src/foundation/background_work.dart';
import 'package:cellar/src/foundation/clock.dart';

/// The IndexedDB store behind `IndexedDbBackend`: one `objects` record per
/// object and its body in parts in `parts`, keyed `[key, generation, n]`.
/// Each call goes to the part that does it.
class IndexedDbStore
    with DisposeGuard
    implements
        MetadataRewritingMover,
        StoredBytesReporter,
        OtherWriters,
        ObjectVerifier,
        AgeStamper,
        CellarNamesStamper {
  /// The store of one bucket's database. Nothing is opened yet.
  IndexedDbStore({
    required String databaseName,
    required Durability durability,
    required Clock clock,
    required bool checksum,
    required bool verifyReads,
    required Duration? heldStoreWait,
    void Function(StorageNotice notice)? onNotice,
  }) {
    final connection = _connection = IdbConnection(
      databaseName: databaseName,
      clock: clock,
      onNotice: onNotice,
      heldStoreWait: heldStoreWait,
    );
    final transactions = _transactions = IdbTransactions(
      connection: connection,
      durability: durability,
    );
    final rows = ObjectRows();
    final leases = _leases = GenerationLeases(
      connection: connection,
      rows: rows,
      transactions: transactions,
    );
    final host = StoreHost(
      connection: connection,
      leases: leases,
      rows: rows,
      transactions: transactions,
      checksum: checksum,
    );
    final older = _older = OlderObjects(connection: connection, host: host);
    _listing = ObjectListing(
      connection: connection,
      older: older,
      rows: rows,
      transactions: transactions,
    );
    final records = _records = ObjectRecords(
      connection: connection,
      older: older,
      rows: rows,
      transactions: transactions,
    );
    _changes = ObjectChanges(
      connection: connection,
      leases: leases,
      older: older,
      records: records,
      rows: rows,
      transactions: transactions,
    );
    final reads = _reads = ObjectReads(
      connection: connection,
      leases: leases,
      older: older,
      records: records,
      rows: rows,
      transactions: transactions,
      verifyReads: verifyReads,
    );
    _transfers = ObjectTransfers(
      connection: connection,
      host: host,
      leases: leases,
      older: older,
      reads: reads,
      records: records,
      rows: rows,
      transactions: transactions,
    );
    _writes = ObjectWrites(
      connection: connection,
      host: host,
      leases: leases,
      older: older,
      records: records,
      rows: rows,
      transactions: transactions,
    );
    _registry = VolumeRegistry(
      connection: connection,
      transactions: transactions,
    );
  }

  late final IdbConnection _connection;
  late final IdbTransactions _transactions;
  late final GenerationLeases _leases;
  late final OlderObjects _older;
  late final ObjectListing _listing;
  late final ObjectRecords _records;
  late final ObjectChanges _changes;
  late final ObjectReads _reads;
  late final ObjectTransfers _transfers;
  late final ObjectWrites _writes;
  late final VolumeRegistry _registry;

  /// The yes to change this bucket's store for a call on [key], or its mark's
  /// refusal.
  Future<MayChange> mayChange(String key) => _connection.mayChange(key);

  /// [mayChange] for background work: null, in silence, when the mark forbids.
  Future<MayChange?> mayChangeOrNull(String key) =>
      _connection.mayChangeOrNull(key);

  /// The yes to change one volume database of this bucket.
  Future<MayChange> mayChangeOfVolume(web.IDBDatabase volume, String key) =>
      _connection.mayChangeOfVolume(volume, key);

  /// The bucket's database name — the stem every volume this bucket owns is
  /// named from.
  String get databaseName => _connection.databaseName;

  @override
  String get disposeLabel => 'IndexedDbBackend';

  /// Completes when the store is open for this backend, sending the open when
  /// nothing is pending and none is connected, as the first call does; throws
  /// its [StoreHeldError], its [IncompatibleStoreError] or the disposed error
  /// (see [StoreAccessReporter]).
  /// Runs once, at the first operation that opens the store.
  set onFirstOperation(void Function() run) =>
      _connection.onFirstOperation = run;

  /// The work of the store no operation waits for.
  BackgroundWork get background => _older.background;

  /// What a power cut may take back from a write.
  Durability get durability => _transactions.durability;

  /// Lets the database go and waits for the work that still runs on it.
  Future<void> dispose() async {
    markDisposed();
    _connection.close();
    await _older.background.idle;
  }

  /// See [IdbConnection.readyForOpen].
  Future<void> readyForOpen() => _connection.readyForOpen();

  /// Asks once whether the store holds objects an older layout still holds,
  /// and starts serving and draining them when it does.
  Future<void> ensureOlder() => _older.ensure('');

  /// Whether an older layout still holds objects, for the tests of the rung.
  bool get holdsOlderObjects => _older.engine != null;

  @override
  /// See [IdbTransactions.commitToken].
  Future<int> commitToken() => _transactions.commitToken();

  @override
  /// See [IdbTransactions.settle].
  Future<void> settle() => _transactions.settle();

  @override
  /// See [ObjectRecords.reports].
  void Function() listen(void Function(StoredBytesReport report) onReport) =>
      _records.reports.listen(onReport);

  /// See [ObjectWrites.write].
  Future<void> write(
    String key,
    Uint8List bytes, [
    WriteOptions options = const WriteOptions(),
  ]) => _writes.write(key, bytes, options);

  /// See [ObjectWrites.writeStream].
  Future<void> writeStream(
    String key,
    Stream<List<int>> byteStream, [
    WriteOptions options = const WriteOptions(),
  ]) => _writes.writeStream(key, byteStream, options);

  /// Removes the parts of every generation no record names, each under its
  /// exclusive lock taken with `ifAvailable`. With no Web Locks it does
  /// nothing: no instance can prove another is gone. What a change of this page
  /// un-names there goes with that change
  /// ([GenerationLeases.removeUnnamedIn]).
  Future<void> sweepGenerations() => _leases.sweepGenerations();

  /// See [ObjectReads.pin].
  Future<ObjectVersion> pin(String key) => _reads.pin(key);

  /// See [ObjectReads.read].
  Future<Uint8List> read(String key) => _reads.read(key);

  /// See [ObjectReads.readStream].
  Stream<List<int>> readStream(String key) => _reads.readStream(key);

  /// See [ObjectReads.readRange].
  Future<Uint8List> readRange(
    String key, {
    required int start,
    required int length,
  }) => _reads.readRange(key, start: start, length: length);

  /// See [ObjectReads.head].
  Future<ObjectInfo?> head(String key) => _reads.head(key);

  /// See [ObjectReads.exists].
  Future<bool> exists(String key) => _reads.exists(key);

  @override
  /// See [ObjectReads.verify].
  Future<VerifyOutcome> verify(String key) => _reads.verify(key);

  /// See [ObjectReads.materializeKey].
  Future<MaterializedUri> materializeKey(String key) =>
      _reads.materializeKey(key);

  /// Removes the object at [key] in one transaction over the current store and
  /// the old spaces. The lookup before it only opens the report; the
  /// transaction decides which record it removes, so an object that moved
  /// between the two is removed where it is then, and the report closes with
  /// the size the transaction saw.
  Future<void> delete(String key, {String? ifMatch}) =>
      _changes.delete(key, ifMatch: ifMatch);

  /// See [ObjectChanges.deletePrefix].
  Future<void> deletePrefix(String prefix) => _changes.deletePrefix(prefix);

  /// Removes every row of every store except the commit counter, which the
  /// clear raises; writes the current format mark and sweeps the parts no
  /// record names. A held generation's parts stay for its
  /// reader and go when it lets go.
  Future<void> clearStore() => _changes.clearStore();

  /// See [ObjectChanges.replaceMetadata].
  Future<void> replaceMetadata(
    String key, {
    String? contentType,
    Map<String, String> metadata = const {},
    String? ifMatch,
  }) => _changes.replaceMetadata(
    key,
    contentType: contentType,
    metadata: metadata,
    ifMatch: ifMatch,
  );

  @override
  Future<void> stamp(
    String key, {
    required DateTime agedFrom,
    required String ifMatch,
  }) => _changes.stamp(key, agedFrom: agedFrom, ifMatch: ifMatch);

  @override
  Future<void> stampCellarNames(
    String key,
    Map<String, String> Function(Map<String, String> metadata) rewrite, {
    String? ifMatch,
    bool durable = true,
  }) => _changes.stampCellarNames(
    key,
    rewrite,
    ifMatch: ifMatch,
    durable: durable,
  );

  /// One page of the listing, in key order, from the cursor after [cursor]. The
  /// current store and every old space are read in one read-only transaction,
  /// so an object moved between the two stores while the page is read is met
  /// once, and a key that a page returns is never returned again by the next
  /// page. A cursor is the last key of its page.
  ///
  /// A page holds the first [limit] keys after the cursor. Its old objects are
  /// found by the scan of `OldObjectReader.scanIn` in record order, with the
  /// probes that `mergePageKeys` needs; see `OldObjectsEngine.pageIn`.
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

  /// See [ObjectListing.walk].
  Stream<ObjectEntry> walk(String prefix, {bool withInfo = false}) =>
      _listing.walk(prefix, withInfo: withInfo);

  /// See [ObjectTransfers.copy].
  Future<void> copy(String sourceKey, String destKey) =>
      _transfers.copy(sourceKey, destKey);

  @override
  Future<void> move(String sourceKey, String destKey) =>
      moveRewritingMetadata(sourceKey, destKey, (metadata) => metadata);

  @override
  /// See [ObjectTransfers.move].
  Future<void> moveRewritingMetadata(
    String sourceKey,
    String destKey,
    Map<String, String> Function(Map<String, String> sourceMetadata) rewrite,
  ) => _transfers.move(sourceKey, destKey, rewrite);

  /// See [VolumeRegistry.volumeCreate].
  Future<VolumeRecord> volumeCreate(
    String key,
    String Function() newName,
    VolumeForm form,
  ) => _registry.volumeCreate(key, newName, form);

  /// See [VolumeRegistry.volumeName].
  Future<VolumeRecord?> volumeName(String key) => _registry.volumeName(key);

  /// See [VolumeRegistry.volumeKeys].
  Future<List<String>> volumeKeys(String prefix) =>
      _registry.volumeKeys(prefix);

  /// See [VolumeRegistry.deleteVolume].
  Future<VolumeRecord?> deleteVolume(String key) => _registry.deleteVolume(key);

  /// See [VolumeRegistry.moveVolume].
  Future<void> moveVolume(String key, String destKey) =>
      _registry.moveVolume(key, destKey);

  /// See [VolumeRegistry.putTombstone].
  Future<void> putTombstone(String name, String key, VolumeForm form) =>
      _registry.putTombstone(name, key, form);

  /// See [VolumeRegistry.removeTombstone].
  Future<void> removeTombstone(String name) => _registry.removeTombstone(name);

  /// See [VolumeRegistry.commitVolumeCopy].
  Future<void> commitVolumeCopy(
    String key,
    String name,
    VolumeForm form, {
    Carried carried = Carried.none,
  }) => _registry.commitVolumeCopy(key, name, form, carried: carried);

  /// See [VolumeRegistry.tombstones].
  Future<List<({String name, bool copy, DateTime putAt, VolumeForm form})>>
  tombstones() => _registry.tombstones();

  /// See [VolumeRegistry.hasTombstone].
  Future<bool> hasTombstone(String name) => _registry.hasTombstone(name);
}

/// The access of the database one backend opens: the state of its open
/// request while that is pending, free otherwise. Its changes are those of
/// the database name, so they outlive this backend while a listener remains.
final class IndexedDbStoreAccess implements StoreAccessReporter {
  /// What another page does with the database of the given store.
  IndexedDbStoreAccess(this._raw);

  final IndexedDbStore _raw;

  @override
  StoreAccess get access => accessOfName(_raw.databaseName);

  @override
  Stream<StoreAccess> get changes => accessChangesOf(_raw.databaseName);

  @override
  Future<void> ready() => _raw.readyForOpen();
}
