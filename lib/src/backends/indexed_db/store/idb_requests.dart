import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:cellar/src/backends/indexed_db/format/indexed_db_names.dart';
import 'package:cellar/src/backends/indexed_db/format/old_objects.dart';
import 'package:cellar/src/backends/indexed_db/indexed_db_connections.dart';
import 'package:cellar/src/backends/indexed_db/indexed_db_door.dart';
import 'package:cellar/src/backends/indexed_db/store/idb_connection.dart'
    show MayChange;
import 'package:cellar/src/contract/durability.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/format/record_check.dart';
import 'package:cellar/src/foundation/caller_stream.dart';
import 'package:web/web.dart' as web;

/// Deletes the database [name]. Only a [MayChange] of the store makes one.
web.IDBOpenDBRequest deleteDatabaseOf(MayChange leave, String name) =>
    indexedDb.deleteDatabase(name);

/// Opens the database [name] at [version]. A [MayChange] is the rule of its
/// store; null is for the connection alone, after it has read the mark and
/// found nothing that forbids the upgrade.
web.IDBOpenDBRequest openAtVersion(
  MayChange? leave,
  String name,
  int version,
) => indexedDb.open(name, version);

/// Runs [body] in one read-write transaction of [leave]'s database and completes
/// when it has committed.
Future<T> commit<T>(
  MayChange leave,
  List<String> stores,
  String key,
  T Function(WriteTx tx) body, {
  required Durability durability,
  required WriteError Function(String key, Object? failure) failed,
  void Function()? onCommitted,
}) {
  final web.IDBTransaction tx;
  try {
    tx = transactionOn(
      leave.db,
      [for (final store in stores) store.toJS].toJS,
      'readwrite',
      web.IDBTransactionOptions(durability: durability.name),
    );
  } catch (error) {
    return Future<T>.error(failed(key, error));
  }

  final handle = WriteTx._(tx);
  final completer = Completer<T>();
  T? result;
  StorageError failedWrite(Object? failure) => failed(key, failure);
  tx.oncomplete = guarded(completer, failedWrite, (web.Event event) {
    onCommitted?.call();
    completer.complete(result as T);
  }).toJS;
  tx.onerror = guarded(completer, failedWrite, (web.Event event) {
    handle._requestError ??= (event.target as web.IDBRequest?)?.error;
  }).toJS;
  tx.onabort = guarded(completer, failedWrite, (web.Event event) {
    final typed = handle._failure;
    completer.completeError(
      typed is StorageError || typed is StateError
          ? typed!
          : failed(
              key,
              typed ??
                  tx.error ??
                  handle._requestError ??
                  'the transaction was aborted',
            ),
    );
  }).toJS;
  try {
    result = body(handle);
    if ((result as Object?) is Future) {
      handle.fail(
        StateError(
          'The body of a write transaction must be synchronous: an await '
          'in it lets the transaction commit before its requests are placed.',
        ),
      );
    }
  } catch (error) {
    handle.fail(error);
  }
  return completer.future;
}

/// The one place a store is written: a transaction whose failure is kept until
/// it ends.
class WriteTx implements OldTx {
  WriteTx._(this._tx);

  final web.IDBTransaction _tx;

  Object? _failure;

  /// Whether the body gave the transaction a failure.
  bool get failed => _failure != null;

  web.DOMException? _requestError;

  /// The name of the database this transaction runs in.
  String get _database => _tx.db.name;

  @override
  web.IDBObjectStore store(String name) => _tx.objectStore(name);

  /// Writes [value] at [key] of [store], after the row's name passes the
  /// IndexedDB spec: the only raw put of a store write.
  @override
  void put(String store, JSAny? value, JSAny key) {
    checkIndexedDbWrite(_database, store, key.dartify(), call: 'put');
    _tx.objectStore(store).put(value, key);
  }

  /// Writes [value] to [store] at the key the value gives through the store's
  /// own key path, after that key's row name passes the spec. The key path must
  /// be one field name: cellar's stores have no key path, so only a copied
  /// database's store can reach this, and any other key path is refused.
  void putInline(String store, JSAny? value) {
    final objectStore = _tx.objectStore(store);
    final path = objectStore.keyPath;
    if (path == null ||
        !path.isA<JSString>() ||
        value == null ||
        !value.isA<JSObject>()) {
      throw FormatSpecViolation('indexed_db names', [
        '$store writes a value whose key path is not one field name: its row name cannot be checked',
      ]);
    }
    final row = (value as JSObject).dartify();
    final key = row is Map ? row[(path as JSString).toDart] : null;
    checkIndexedDbWrite(_database, store, key, call: 'put');
    objectStore.put(value);
  }

  /// Writes a row copied from a store of a volume, whatever the store's key
  /// path: an out-of-line row at [key], an inline row at the key its own key
  /// path gives. In a volume the spec says only what the store is,
  /// `databases/<volume>/<store>`, so the check is at that level and the row is
  /// never named; the bucket's own database keeps the row check.
  void putCopied(String store, JSAny? value, JSAny? key) {
    if (isVolumeDatabase(_database)) {
      checkIndexedDbStore(_database, store, call: 'put');
      final objectStore = _tx.objectStore(store);
      if (key == null) {
        objectStore.put(value);
      } else {
        objectStore.put(value, key);
      }
      return;
    }
    if (key == null) {
      putInline(store, value);
    } else {
      put(store, value, key);
    }
  }

  /// Deletes the row at [key] of [store], after its name passes the spec.
  @override
  void delete(String store, JSAny key) {
    checkIndexedDbWrite(_database, store, key.dartify(), call: 'delete');
    _tx.objectStore(store).delete(key);
  }

  /// Deletes the rows of [store] in [range], under [prefix], after the prefix
  /// passes the spec.
  @override
  void deletePrefix(String store, String prefix, web.IDBKeyRange range) {
    checkIndexedDbPrefix(_database, store, prefix, call: 'deletePrefix');
    _tx.objectStore(store).delete(range);
  }

  /// Deletes every row of [store], after the store passes the spec.
  @override
  void clear(String store) {
    checkIndexedDbStore(_database, store, call: 'clear');
    _tx.objectStore(store).clear();
  }

  /// Deletes the row the cursor [cursor] stands on in [store], after its
  /// primary key's name passes the spec.
  @override
  void deleteAt(String store, web.IDBCursorWithValue cursor) {
    checkIndexedDbWrite(
      _database,
      store,
      cursor.primaryKey?.dartify(),
      call: 'deleteAt',
    );
    cursor.delete();
  }

  /// Deletes the parts of generation [generation] of [key] in [range] of the
  /// parts store. The name checked is the generation's first part, which every
  /// part of the generation shares the form of.
  void deleteGeneration(String key, String generation, web.IDBKeyRange range) {
    checkIndexedDbWrite(_database, indexedDbPartsStore, [
      key,
      generation,
      0,
    ], call: 'deleteGeneration');
    _tx.objectStore(indexedDbPartsStore).delete(range);
  }

  /// Deletes the rows of the parts store from [first] to [last], both keys as
  /// this transaction read them. The names of the two are checked; the caller
  /// has seen every row between them.
  void deletePartRun(JSArray<JSAny?> first, JSArray<JSAny?> last) {
    for (final end in [first, last]) {
      checkIndexedDbWrite(
        _database,
        indexedDbPartsStore,
        end.dartify(),
        call: 'deletePartRun',
      );
    }
    _tx
        .objectStore(indexedDbPartsStore)
        .delete(web.IDBKeyRange.bound(first, last));
  }

  @override
  void read(web.IDBRequest request, void Function(JSAny? value) then) {
    request.onsuccess = (web.Event event) {
      try {
        then(request.result);
      } catch (error) {
        fail(error);
      }
    }.toJS;
  }

  @override
  void fail(Object error) {
    if (_failure != null) return;
    _failure = error;
    try {
      abortTransaction(_tx);
    } on Object {
      // The transaction is already finishing; its own complete or abort
      // event settles the write.
    }
  }
}

/// The result of [request], a read of [key]; a failure is a [ReadError].
Future<JSAny?> readRequest(web.IDBRequest request, String key) {
  final completer = Completer<JSAny?>();
  StorageError failed(Object? failure) => mapReadFailure(key, failure);
  request.onsuccess = guarded(completer, failed, (web.Event event) {
    completer.complete(request.result);
  }).toJS;
  request.onerror = guarded(completer, failed, (web.Event event) {
    completer.completeError(failed(request.error ?? 'the request failed'));
  }).toJS;
  return completer.future;
}

/// The cause of a [ReadError] for a row that counts as present and whose read
/// answered no value.
const String noValueCause = 'the browser returned no value for a stored row';

/// Runs [body], a read of [key], with an error of the browser typed as a
/// [ReadError].
Future<T> readTyped<T>(String key, Future<T> Function() body) async {
  try {
    return await body();
  } on StorageError catch (error, stack) {
    Error.throwWithStackTrace(error, stack);
  } on StateError catch (error, stack) {
    Error.throwWithStackTrace(error, stack);
  } on ArgumentError catch (error, stack) {
    Error.throwWithStackTrace(error, stack);
  } catch (error, stack) {
    Error.throwWithStackTrace(mapReadFailure(key, error), stack);
  }
}

/// Runs [body], a write for [key], with an error of the browser typed as a
/// [StorageFullError] or a [WriteError]. An error of the caller's own stream
/// passes as it is.
Future<T> writeTyped<T>(String key, Future<T> Function() body) async {
  try {
    return await body();
  } catch (error, stack) {
    Error.throwWithStackTrace(
      error is StorageError || error is StateError || isOfCaller(error)
          ? error
          : mapWriteFailure(key, error),
      stack,
    );
  }
}

/// An event handler whose own error fails [completer] instead of the page.
void Function(E) guarded<E>(
  Completer<Object?> completer,
  StorageError Function(Object? failure) failed,
  void Function(E event) body, {
  void Function()? onFailure,
}) => (E event) {
  try {
    body(event);
  } catch (error, stack) {
    try {
      onFailure?.call();
    } catch (_) {
      // Already finishing; the error being reported is the handler's.
    }
    if (completer.isCompleted) return;
    completer.completeError(
      error is StorageError || error is StateError ? error : failed(error),
      stack,
    );
  }
};

@JS()
extension type _NamedJsError._(JSObject _) implements JSObject {
  external JSAny? get name;
  external JSAny? get message;
}

/// The name of a browser error, or null when it has none.
String? jsErrorName(Object? error) {
  if (!error.isA<JSObject>()) return null;
  final name = ((error as JSObject) as _NamedJsError).name;
  return name.isA<JSString>() ? (name! as JSString).toDart : null;
}

/// The message of a browser error, or null when it has none.
String? jsErrorMessage(Object error) {
  final message = ((error as JSObject) as _NamedJsError).message;
  return message.isA<JSString>() ? (message! as JSString).toDart : null;
}

/// Maps a failed write to [key]: a full store when the browser refused for
/// lack of quota, a [WriteError] otherwise.
WriteError mapWriteFailure(String key, Object? failure) {
  final name = jsErrorName(failure);
  final cause = name == null
      ? failure
      : '$name: ${jsErrorMessage(failure!) ?? ''}';
  return name == 'QuotaExceededError'
      ? StorageFullError(key, cause: cause)
      : WriteError(key, cause: cause);
}

/// Maps a failed open for a call on [key], reads and writes alike: a full store
/// when the browser refused for lack of quota, else a [StoreOpenError] with the
/// browser's own name and message. A failed read of the format mark is a failed
/// open too. A refusal that is typed already passes as it is.
StorageError mapOpenFailure(String key, Object? failure) {
  if (failure is StorageError && failure is! ReadError) return failure;
  final cause = failure is ReadError ? failure.cause : failure;
  final mapped = mapWriteFailure(key, cause);
  if (mapped is StorageFullError) return mapped;
  final name = jsErrorName(cause);
  final message = cause != null && cause.isA<JSObject>()
      ? jsErrorMessage(cause)
      : null;
  return StoreOpenError(
    key: key,
    causeName: name,
    causeMessage: name == null && message == null ? cause?.toString() : message,
    cause: mapped.cause,
  );
}

/// Maps a failed read to [key] as a [ReadError] carrying what failed.
ReadError mapReadFailure(String key, Object? failure) {
  final name = jsErrorName(failure);
  return ReadError(
    key,
    cause: name == null ? failure : '$name: ${jsErrorMessage(failure!) ?? ''}',
  );
}

/// The IndexedDB of this page or worker.
web.IDBFactory get indexedDb =>
    globalContext.getProperty<web.IDBFactory>('indexedDB'.toJS);
