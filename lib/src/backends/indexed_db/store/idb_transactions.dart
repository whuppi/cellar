import 'dart:async';
import 'dart:js_interop';

import 'package:cellar/src/backends/indexed_db/format/indexed_db_names.dart';
import 'package:cellar/src/backends/indexed_db/indexed_db_opening.dart';
import 'package:cellar/src/backends/indexed_db/store/idb_connection.dart';
import 'package:cellar/src/backends/indexed_db/store/idb_requests.dart';
import 'package:cellar/src/backends/indexed_db/whole_number.dart';
import 'package:cellar/src/contract/durability.dart';
import 'package:cellar/src/contract/errors.dart';

/// Runs reads and writes in transactions, and counts the commits another
/// instance reads to see that something changed.
final class IdbTransactions {
  /// Made once by the backend, after the parts it works with.
  IdbTransactions({required this._connection, required this.durability});
  final IdbConnection _connection;

  /// What a power cut may take back from a write.
  final Durability durability;

  /// The commits of this instance that have completed and were counted.
  int own = 0;

  /// The first failure a write reported since a write last committed, kept as
  /// text. A browser may close every connection of the origin after a
  /// backing-store error (Chrome was observed to), and the writes that follow
  /// then fail with an `InvalidStateError` that says nothing about why. The
  /// failure is forgotten when a write commits: the connection works.
  String? _firstWriteFailure;

  /// The typed error of a write of [key] that failed with [failure]. The
  /// browser gives only the first failure of a full disk its name, so it is
  /// remembered.
  WriteError writeFailed(String key, Object? failure) {
    final mapped = mapWriteFailure(key, failure);
    final earlier = _firstWriteFailure;
    if (earlier != null && jsErrorName(failure) == 'InvalidStateError') {
      return WriteError(
        key,
        cause:
            'an earlier write failed ($earlier), and this failure might '
            'follow from it: ${mapped.cause}',
      );
    }
    _firstWriteFailure ??= '${mapped.cause}';
    return mapped;
  }

  /// Runs [run], a read or a change of this database. A newer build's upgrade
  /// closes the connection at any moment, and what fails then fails with the
  /// browser's words for a closed connection. So a failure that is no refusal
  /// of the operation's own waits for what became of the database, for the
  /// wait of a held store at most, and is the newer build's refusal when that
  /// is the answer.
  Future<T> unlessSuperseded<T>(Future<T> Function() run) async {
    try {
      return await run();
    } catch (error, stack) {
      final unclear =
          error is! StorageError ||
          error is ReadError ||
          (error is WriteError && error is! StorageFullError);
      if (unclear) {
        final probing = probingOf(_connection.databaseName);
        final wait = _connection.heldStoreWait;
        if (probing != null) {
          await _connection.untilDisposed(
            wait == null ? probing : probing.timeout(wait, onTimeout: () {}),
          );
        }
        final refusal = supersededOf(_connection.databaseName);
        if (refusal != null) Error.throwWithStackTrace(refusal, stack);
      }
      Error.throwWithStackTrace(error, stack);
    }
  }

  /// `readTyped` of this database (see [unlessSuperseded]).
  Future<T> read<T>(String key, Future<T> Function() body) =>
      unlessSuperseded(() => readTyped(key, body));

  /// Runs [body] in one read-write transaction over [stores] of this
  /// bucket's database and completes when the transaction has committed.
  /// [key] names the object the write is for, in the errors.
  ///
  /// A write that [counts] reads the number of commits of the objects store
  /// first and puts it back raised by one, in the same transaction, so a
  /// change that commits is counted and one that does not is not.
  ///
  /// [durability] is this write's own, in place of the bucket's.
  Future<T> write<T>(
    List<String> stores,
    String key,
    T Function(WriteTx tx) body, {
    bool counts = true,
    bool marks = true,
    Durability? durability,
    void Function()? onCommitted,
  }) => unlessSuperseded(
    () => _writeOnce(
      stores,
      key,
      body,
      counts: counts,
      marks: marks,
      durability: durability ?? this.durability,
      onCommitted: onCommitted,
    ),
  );

  Future<T> _writeOnce<T>(
    List<String> stores,
    String key,
    T Function(WriteTx tx) body, {
    required bool counts,
    required bool marks,
    required Durability durability,
    required void Function()? onCommitted,
  }) async {
    final leave = await _connection.mayChange(key);
    final writeMark = marks && !_connection.formatMarked;
    final txStores = <String>{
      ...stores,
      if (counts) indexedDbReservedStore,
      if (writeMark) indexedDbReservedStore,
    }.toList();
    final result = await commit(
      leave,
      txStores,
      key,
      (tx) {
        if (counts) {
          final reserved = tx.store(indexedDbReservedStore);
          tx.read(reserved.get(indexedDbCommitsKey.toJS), (current) {
            final count = commitsOf(current);
            tx.put(
              indexedDbReservedStore,
              (count + 1).toJS,
              indexedDbCommitsKey.toJS,
            );
          });
        }
        if (writeMark) {
          tx.read(
            tx.store(indexedDbReservedStore).get(indexedDbFormatKey.toJS),
            (row) {
              tx.put(
                indexedDbReservedStore,
                _connection.formatMarkOver(row),
                indexedDbFormatKey.toJS,
              );
            },
          );
        }
        return body(tx);
      },
      durability: durability,
      failed: writeFailed,
      onCommitted: () {
        if (counts) own++;
        if (writeMark) _connection.formatMarked = true;
        onCommitted?.call();
      },
    );
    _firstWriteFailure = null;
    return result;
  }

  /// The commits a counter row holds, read in a transaction that changes it. A
  /// value that is no whole number of 0 or more counts as 0, so a damaged
  /// counter never stops a write, a count or a clear.
  static int commitsOf(JSAny? row) {
    if (row == null) return 0;
    final count = wholeNumberOf(row.dartify());
    return count == null || count < 0 ? 0 : count;
  }

  /// What `IndexedDbStore.commitToken` does.
  Future<int> commitToken() async {
    _connection.checkNotDisposed();
    int? count;
    int? others;
    await write<void>(
      [indexedDbReservedStore],
      '',
      (tx) {
        tx.read(
          tx.store(indexedDbReservedStore).get(indexedDbCommitsKey.toJS),
          (current) {
            count = commitsOf(current);
          },
        );
      },
      counts: false,
      marks: false,
      onCommitted: () => others = count! - own,
    );
    return others!;
  }

  /// What `IndexedDbStore.settle` does.
  Future<void> settle() async {
    _connection.checkNotDisposed();
  }
}
