import 'dart:async';
import 'dart:js_interop';
import 'dart:typed_data';

import 'package:cellar/src/backends/indexed_db/browser/web_locks_coordination.dart';
import 'package:cellar/src/backends/indexed_db/format/indexed_db_names.dart';
import 'package:cellar/src/backends/indexed_db/format/old_objects.dart';
import 'package:cellar/src/backends/indexed_db/format/old_objects_engine.dart';
import 'package:cellar/src/backends/indexed_db/indexed_db_connections.dart';
import 'package:cellar/src/backends/indexed_db/format/indexed_db_sizes.dart'
    show bodyPartSize;
import 'package:cellar/src/backends/indexed_db/store/generation_leases.dart';
import 'package:cellar/src/backends/indexed_db/store/idb_connection.dart';
import 'package:cellar/src/backends/indexed_db/store/idb_requests.dart';
import 'package:cellar/src/backends/indexed_db/store/idb_transactions.dart';
import 'package:cellar/src/backends/indexed_db/store/object_rows.dart';
import 'package:cellar/src/backends/indexed_db/store/part_body.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/storage_notice.dart';
import 'package:cellar/src/foundation/bytes_in_turns.dart';
import 'package:cellar/src/foundation/callbacks.dart';
import 'package:cellar/src/foundation/crc32.dart';
import 'package:web/web.dart' as web;

/// What the engine of the older objects may ask of the store.
final class StoreHost implements OldObjectsHost {
  /// Made once by the backend, after the parts it works with.
  StoreHost({
    required this._connection,
    required this._leases,
    required this._rows,
    required this._transactions,
    required this.checksum,
  });
  final IdbConnection _connection;
  final GenerationLeases _leases;
  final ObjectRows _rows;
  final IdbTransactions _transactions;

  /// Whether every object is stored with the CRC-32 of its body.
  final bool checksum;

  @override
  bool get keepsChecksums => checksum;

  /// Whether a drain may move objects now: false, in silence, when the mark
  /// forbids a change.
  @override
  Future<bool> mayDrain() async =>
      await _connection.mayChangeOrNull('') != null;

  /// The connection count now, once the connection is open: a write notes it
  /// before its first part.
  @override
  Future<int> noteConnection(String key) async {
    await _connection.open(key);
    return _connection.connections;
  }

  /// Runs [proceed] inside a commit's transaction once that transaction has
  /// counted the parts of [generation]: fewer than [partCount] fails it, so no
  /// record names parts that are gone. A lock alone is no proof, since a
  /// browser may take it from a page that it stops. [noted] is the connection
  /// count at the first part and only chooses the error's words. The
  /// transaction holds the parts store.
  @override
  void partsKept(
    OldTx tx,
    String key,
    String generation,
    int partCount,
    int noted,
    void Function() proceed,
  ) {
    tx.read(
      tx
          .store(indexedDbPartsStore)
          .count(GenerationLeases.generationRange(key, generation)),
      (found) {
        if ((found! as JSNumber).toDartInt < partCount) {
          tx.fail(
            WriteError(
              key,
              cause: noted == _connection.connections
                  ? 'the parts of the object were removed before it was '
                        'committed'
                  : 'the store was deleted while the object was written',
            ),
          );
          return;
        }
        proceed();
      },
    );
  }

  @override
  Future<web.IDBDatabase> rungDatabase(String key) => _connection.open(key);

  @override
  Future<T> rungWrite<T>(
    List<String> stores,
    String key,
    T Function(OldTx tx) body, {
    bool counts = false,
  }) => _transactions.write(stores, key, (tx) => body(tx), counts: counts);

  @override
  String newToken() => newIncarnation();

  @override
  int get partSize => bodyPartSize;

  @override
  Future<Future<void> Function()?> lockGeneration(String token) async {
    final locks = globalLockManager();
    if (locks == null) return () async {};
    return holdLock(
      locks,
      generationLockName(_connection.databaseName, token),
      ifAvailable: true,
    );
  }

  @override
  Future<Future<void> Function()?> takeExclusive(
    String lease, {
    required bool wait,
  }) async {
    final locks = globalLockManager();
    if (locks == null) return _leases.takeInPage(lease, wait: wait);
    final name = generationLockName(_connection.databaseName, lease);
    if (!wait) {
      return holdLock(locks, name, ifAvailable: true);
    }
    final controller = web.AbortController();
    final timer = Timer(keyLockWait, () => controller.abort());
    try {
      return await holdLock(locks, name, signal: controller.signal);
    } catch (error, stack) {
      if (controller.signal.aborted) return null;
      Error.throwWithStackTrace(error, stack);
    } finally {
      timer.cancel();
    }
  }

  @override
  Future<Future<void> Function()> holdShared(String lease) async {
    final handle = await _leases.acquire(lease);
    return () => _leases.release(handle);
  }

  @override
  Future<void> putPart(
    String key,
    String token,
    int index,
    List<Uint8List> pieces,
    int size,
  ) => _leases.putPart(key, token, index, PartBody.of(pieces, size));

  @override
  Future<({int size, int crc})> readParts(
    String key,
    String token,
    int partCount,
    void Function(int length) onPart,
  ) async {
    final db = await _connection.open(key);
    final crc = Crc32();
    var size = 0;
    for (var i = 0; i < partCount; i++) {
      // A transaction for each part: the browser ends one that waits for the
      // bytes of a Blob.
      final store = transactionOn(
        db,
        indexedDbPartsStore.toJS,
        'readonly',
      ).objectStore(indexedDbPartsStore);
      final id = <JSAny>[key.toJS, token.toJS, i.toJS].toJS;
      final reply = await readRequest(store.get(id), key);
      if (reply == null) {
        final count = await readRequest(store.count(id), key);
        if ((count! as JSNumber).toDartInt > 0) {
          throw ReadError(key, cause: noValueCause);
        }
      }
      final part = PartBody.stored(reply);
      if (part == null) {
        throw CorruptedObjectError(
          key,
          cause: 'part $i missing after the move',
        );
      }
      final bytes = await part.read();
      onPart(bytes.length);
      await addInTurns(crc, bytes);
      size += bytes.length;
    }
    return (size: size, crc: crc.value);
  }

  @override
  Future<void> sweepGeneration(String key, String generation) =>
      _leases.sweep(key, generation);

  @override
  JSObject currentRecord({
    required int size,
    required String? contentType,
    required Map<String, String> metadata,
    required DateTime writtenAt,
    required DateTime? agedFrom,
    required String generation,
    required int partCount,
    required String? crc32,
    required String? rev,
  }) => _rows.build(
    size: size,
    rev: rev,
    contentType: contentType,
    metadata: metadata,
    writtenAt: writtenAt,
    agedFrom: agedFrom,
    generation: generation,
    lease: generation,
    partCount: partCount,
    crc32: crc32,
  );

  @override
  void notice(String message) =>
      tell(() => _connection.onNotice?.call(StorageNotice(message)));
}
