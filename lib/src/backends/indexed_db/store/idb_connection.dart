import 'dart:async';
import 'dart:js_interop';

import 'package:cellar/src/backends/indexed_db/browser/web_locks_coordination.dart';
import 'package:cellar/src/backends/indexed_db/format/indexed_db_format.dart';
import 'package:cellar/src/backends/indexed_db/format/indexed_db_ladder.dart';
import 'package:cellar/src/backends/indexed_db/format/indexed_db_names.dart';
import 'package:cellar/src/backends/indexed_db/format/indexed_db_schema.dart';
import 'package:cellar/src/backends/indexed_db/indexed_db_connections.dart';
import 'package:cellar/src/backends/indexed_db/indexed_db_opening.dart';
import 'package:cellar/src/backends/indexed_db/store/idb_requests.dart';
import 'package:cellar/src/contract/dispose_guard.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/format/mark_law.dart'
    show gateRefusal, mayRead, mayWrite;
import 'package:cellar/src/format/record_check.dart';
import 'package:cellar/src/foundation/callbacks.dart';
import 'package:cellar/src/foundation/clock.dart';
import 'package:meta/meta.dart';
import 'package:web/web.dart' as web;

/// Test hook: awaited before a connection's format mark is read, the moment a
/// browser can close the connection under an open. Null outside tests.
@visibleForTesting
Future<void> Function()? debugBeforeFormatMark;

/// Test hook: awaited after the look that decided a repair, and before the
/// repair's versioned open. Null outside tests.
@visibleForTesting
Future<void> Function()? debugBeforeRepairOpen;

/// How many opens a backend makes before it gives up on a database that does
/// not hold every store of the current schema.
const int _openRounds = 5;

/// One open round's answer: the connection with the stores of the current
/// schema it lacks, a VersionError, or a versionless open that found no
/// database.
/// Whether the mark [raw] forbids this build to change the store. A mark that
/// does not read forbids nothing here: the read that follows refuses it.
bool _forbidsWrite(JSAny? raw) {
  if (raw == null) return false;
  try {
    final mark = readIndexedDbFormatMark(
      (raw as JSObject).dartify(),
      key: '$indexedDbReservedStore/$indexedDbFormatKey',
    );
    return !mayWrite('indexed_db', mark.writer);
  } on Object {
    return false;
  }
}

/// The yes to change the store of one connection. Only [IdbConnection] makes
/// one, after it has read the mark, and only the primitives of `idb_requests`
/// take one. It names the connection's database, so it cannot be paired with
/// another, and it holds a closed database once a `versionchange` closed the
/// connection: a call with it then fails by itself.
final class MayChange {
  const MayChange._(this.db);

  /// The connection's database, the one a primitive changes.
  final web.IDBDatabase db;
}

/// A token over [db] for a test of [commit] that opens its own database. Only
/// the browser tests call it, through this library's src path.
@visibleForTesting
MayChange mayChangeOverForTests(web.IDBDatabase db) => MayChange._(db);

final class _OpenAnswer {
  _OpenAnswer._(this.db, this.missing, this.versionError);

  factory _OpenAnswer.opened(web.IDBDatabase db, List<String> missing) =>
      _OpenAnswer._(db, missing, false);

  factory _OpenAnswer.versionError() => _OpenAnswer._(null, const [], true);

  factory _OpenAnswer.none() => _OpenAnswer._(null, const [], false);

  final web.IDBDatabase? db;
  final List<String> missing;
  final bool versionError;
}

/// The one connection of a backend to its database: how it is opened, repaired,
/// given up to a newer build, and marked with the format.
final class IdbConnection with DisposeGuard {
  /// Made once by the backend, after the parts it works with.
  IdbConnection({
    required this.databaseName,
    required this.clock,
    required this.onNotice,
    required this.heldStoreWait,
  });

  @override
  String get disposeLabel => 'IndexedDbBackend';

  /// Lets every open request and the connection go.
  void close() {
    markDisposed();
    if (!_disposing.isCompleted) _disposing.complete();
    for (final opening in _ownerOf) {
      opening.disown(this);
    }
    _ownerOf.clear();
    final open = _db;
    if (open != null) connectionClosed(open);
    _db = null;
  }

  /// The name of the bucket's database.
  final String databaseName;

  /// The clock of the waits.
  final Clock clock;

  /// Hears what the app should know and no operation fails for.
  final void Function(String message)? onNotice;

  /// The longest a call waits for a store an older build holds, counted from
  /// the moment the hold was proven, or null for no limit.
  final Duration? heldStoreWait;

  /// Called before the first operation of this store: the opening step of the
  /// backend that owns it.
  void Function()? onFirstOperation;

  bool _operationStarted = false;

  /// Whether this backend's open now is a repair, one that waits for a
  /// connection of this page's own build. It picks the words of the notice.
  bool _repairing = false;

  web.IDBDatabase? _db;

  /// The connections this backend has opened, counted where [_db] is set.
  int connections = 0;

  /// Completes when this backend is disposed: a call that waits for the store
  /// then ends with the disposed error.
  final Completer<void> _disposing = Completer<void>();

  /// The open requests this backend waits for or sent, while they are pending:
  /// it is an owner of each until it is disposed or stops waiting.
  final Set<IndexedDbOpening> _ownerOf = {};

  /// [future], or the disposed error once this backend is disposed. A call
  /// that waits for a request of its database ends at once with that error.
  Future<T> untilDisposed<T>(Future<T> future) {
    final result = Completer<T>();
    unawaited(
      future.then<void>(
        (value) {
          if (!result.isCompleted) result.complete(value);
        },
        onError: (Object error, StackTrace stack) {
          if (!result.isCompleted) result.completeError(error, stack);
        },
      ),
    );
    unawaited(
      _disposing.future.then<void>((_) {
        if (!result.isCompleted) result.completeError(disposedError());
      }),
    );
    return result.future;
  }

  /// Waits until [entry] ends, or until the bound of this backend runs out.
  /// This backend is an owner of [entry] while it waits.
  Future<void> _waitOn(IndexedDbOpening entry) {
    entry.own(this);
    _ownerOf.add(entry);
    final wait = heldStoreWait;
    final waiting = wait == null ? entry.settled : entry.waitFor(wait);
    return untilDisposed(waiting).whenComplete(() {
      entry.disown(this);
      _ownerOf.remove(entry);
    });
  }

  /// What `IndexedDbStore.readyForOpen` does.
  Future<void> readyForOpen() async {
    checkNotDisposed();
    try {
      await open('');
    } catch (error, stack) {
      // Any other failure is reported by the first operation, as before.
      if (error is StoreHeldError ||
          error is IncompatibleStoreError ||
          isDisposed) {
        Error.throwWithStackTrace(error, stack);
      }
    }
  }

  /// The open connection, opening it first when it is closed, for a call on
  /// [key]. A failure to open is what [openFailure] makes of it, for a read and
  /// a write alike.
  Future<web.IDBDatabase> open(String key) async {
    checkNotDisposed();
    final refusal = supersededOf(databaseName);
    if (refusal != null) throw refusal;
    if (_db != null) return _db!;
    // A request of this database that another backend holds is waited for:
    // it ends with the store open or refused, and this call then sends its
    // own, so each caller meets its own failure.
    for (
      var pending = pendingOpenOf(databaseName);
      pending != null;
      pending = pendingOpenOf(databaseName)
    ) {
      await _waitOn(pending);
      if (_db != null) return _db!;
    }
    final request = runOpenRequest(
      databaseName,
      (opening) => _requestDb(key, opening),
      // The browser's blocked event runs in the root zone, and so does what it
      // starts: the notice is bound to the zone of this open, where the
      // application hears a throw of its callback.
      notice: Zone.current.bindCallback(
        () => tell(
          () => onNotice?.call(
            _repairing
                ? 'another tab of this application holds the store '
                      '"$databaseName" open, so its repair waits; this open '
                      'continues when that tab closes or reloads.'
                : 'another tab of this application runs an older build and '
                      'holds the store "$databaseName"; this open continues '
                      'when that tab closes or reloads.',
          ),
        ),
      ),
      heldWait: heldStoreWait,
      clock: clock,
      locks: globalLockManager(),
    );
    // The request goes on after this call ends at dispose, so its own error
    // is not reported to the zone.
    request.ignore();
    return untilDisposed(request);
  }

  /// Sends this backend's open request and returns its connection.
  /// Opens the database until it holds every store of the current schema, in
  /// at most [_openRounds] rounds. An open at the current schema's version
  /// answers the connection; a store missing from it is repaired by one open
  /// at the next version, which creates the stores. A browser VersionError
  /// means the database is at a higher version, and its versionless open
  /// answers the connection instead. A database of a newer schema supersedes
  /// the name. A repair never crosses into the next schema.
  Future<web.IDBDatabase> _requestDb(
    String key,
    IndexedDbOpening opening,
  ) async {
    opening.own(this);
    _ownerOf.add(opening);
    var version = databaseVersionOf(indexedDbSchemaVersion);
    for (var round = 1; round <= _openRounds; round++) {
      final refusal = supersededOf(databaseName);
      if (refusal != null) throw refusal;
      await awaitClosedConnections(databaseName);
      _repairing = version != databaseVersionOf(indexedDbSchemaVersion);
      var answer = await _openRound(version, key, opening);
      if (answer.versionError) {
        answer = await _openRound(null, key, opening);
      }
      final db = answer.db;
      if (db == null) {
        version = databaseVersionOf(indexedDbSchemaVersion);
        continue;
      }
      final found = db.version;
      if (schemaOf(found) > indexedDbSchemaVersion) {
        connectionClosed(db);
        final error = newerIndexedDbSchemaError(
          found: schemaOf(found),
          opensNewest: indexedDbSchemaVersion,
        );
        supersede(databaseName, error);
        throw error;
      }
      if (answer.missing.isEmpty) {
        final kept = await _keep(db, key, opening);
        if (kept != null) return kept;
        version = databaseVersionOf(indexedDbSchemaVersion);
        continue;
      }
      // A repair writes the stores and the mark: it waits for the mark's
      // yes. A forbidding mark keeps this versionless connection for reads.
      if (await _markForbidsRepair(db, key)) {
        final kept = await _keep(db, key, opening);
        if (kept != null) return kept;
      }
      connectionClosed(db);
      if (isLastRepairOf(found)) {
        throw StoreOpenError(
          key: key,
          causeMessage:
              'the database is at its last repair (version $found) and still '
              'lacks ${answer.missing.join(', ')}',
        );
      }
      version = nextRepairOf(found);
    }
    throw StoreOpenError(
      key: key,
      causeMessage:
          'the database did not hold every store after $_openRounds opens',
    );
  }

  /// One open of the database at [version], or versionless when null. The
  /// answer is the connection with the stores it lacks, the VersionError, or
  /// a versionless open that found no database.
  Future<_OpenAnswer> _openRound(
    int? version,
    String key,
    IndexedDbOpening opening,
  ) async {
    final completer = Completer<Object?>();
    var forbiddenInUpgrade = false;
    StorageError failed(Object? failure) => openFailure(failure, key);
    final web.IDBOpenDBRequest request;
    if (_repairing && version != null) await debugBeforeRepairOpen?.call();
    try {
      request = version == null
          ? indexedDb.open(databaseName)
          : openAtVersion(null, databaseName, version);
    } catch (error) {
      throw failed(error);
    }

    request.onupgradeneeded = guarded(
      completer,
      failed,
      (web.IDBVersionChangeEvent event) {
        // Without an owner nothing is left to open the store for, so a
        // database that did not exist is not made. An upgrade of an existing
        // one commits all the same, and its success closes the connection:
        // the steps only add to the schema, and Chrome 158 loses the page's
        // IndexedDB when such an upgrade is aborted while another open of the
        // database waits.
        if (event.oldVersion == 0 && !opening.hasOwner) {
          request.transaction?.abort();
          return;
        }
        opening.upgrading();
        final db = request.result as web.IDBDatabase;
        if (!db.objectStoreNames.contains(indexedDbFrom1FilesStore)) {
          born = indexedDbFormatVersion;
        }
        // The mark is read again inside the upgrade, before any step: a mark
        // that has come to forbid the change aborts it, and the open falls
        // back to the versionless connection.
        if (db.objectStoreNames.contains(indexedDbReservedStore)) {
          final transaction = request.transaction!;
          final mark = transaction
              .objectStore(indexedDbReservedStore)
              .get(indexedDbFormatKey.toJS);
          mark.onsuccess = ((web.Event _) {
            if (!_forbidsWrite(mark.result)) return;
            forbiddenInUpgrade = true;
            transaction.abort();
          }).toJS;
        }
        upgradeIndexedDbSchema(db);
        // A database made here holds no mark yet: the mark is written by the
        // upgrade itself, so no later instance has to guess its `born`.
        if (event.oldVersion == 0) {
          request.transaction!
              .objectStore(indexedDbReservedStore)
              .put(
                encodeIndexedDbFormatMark(
                      born: indexedDbFormatVersion,
                      minor: indexedDbMarkMinor(0),
                    ).jsify()!
                    as JSObject,
                indexedDbFormatKey.toJS,
              );
        }
      },
      // A step that failed leaves the schema half built: the upgrade must not
      // commit.
      onFailure: () => request.transaction?.abort(),
    ).toJS;

    // A blocked open is not a failure: another connection still has the
    // database open, and the open proceeds the moment that connection closes.
    request.onblocked = ((web.Event event) {
      opening.blocked();
    }).toJS;

    request.onsuccess = guarded(completer, failed, (web.Event event) {
      final db = request.result as web.IDBDatabase;
      connectionOpened(databaseName, db, onVersionChange: _afterVersionChange);
      final names = db.objectStoreNames;
      completer.complete(
        _OpenAnswer.opened(db, [
          for (final store in indexedDbStoresOfCurrentSchema())
            if (!names.contains(store)) store,
        ]),
      );
    }).toJS;

    request.onerror = guarded(completer, failed, (web.Event event) {
      final failure = request.error;
      // An upgrade that the mark forbade is answered as a version refusal: the
      // caller opens the versionless connection and keeps it for reads.
      if (version != null && forbiddenInUpgrade) {
        completer.complete(_OpenAnswer.versionError());
        return;
      }
      if (jsErrorName(failure) == 'VersionError') {
        completer.complete(_OpenAnswer.versionError());
        return;
      }
      if (version == null && jsErrorName(failure) == 'AbortError') {
        completer.complete(_OpenAnswer.none());
        return;
      }
      completer.completeError(failed(failure));
    }).toJS;

    return (await completer.future) as _OpenAnswer;
  }

  /// Whether the database [db] holds a mark that forbids this build to change
  /// it, read now. A database with no `reserved` store has no mark, so a
  /// repair may create one.
  Future<bool> _markForbidsRepair(web.IDBDatabase db, String key) async {
    if (!db.objectStoreNames.contains(indexedDbReservedStore)) return false;
    try {
      await _checkFormatMark(db, key);
    } catch (error, stack) {
      connectionClosed(db);
      Error.throwWithStackTrace(error, stack);
    }
    return _writeForbidden;
  }

  /// Keeps [db], a connection with every store of the current schema, as this
  /// backend's connection, once its format mark is read. Answers null when the
  /// page or the browser closed [db] meanwhile: the open then goes round again.
  Future<web.IDBDatabase?> _keep(
    web.IDBDatabase db,
    String key,
    IndexedDbOpening opening,
  ) async {
    try {
      await _checkFormatMark(db, key);
    } catch (error, stack) {
      final closed = !isOpenConnection(db);
      connectionClosed(db);
      if (closed) return null;
      Error.throwWithStackTrace(error, stack);
    }
    if (!isOpenConnection(db)) return null;
    // A backend disposed while its request ran keeps no connection.
    if (isDisposed) {
      connectionClosed(db);
      throw disposedError();
    }
    _db = db;
    connections++;
    if (!_operationStarted) {
      _operationStarted = true;
      onFirstOperation?.call();
    }
    return db;
  }

  /// A newer build's upgrade closed this connection. Asks what became of the
  /// database, unless this backend is disposed and no listener is left.
  void _afterVersionChange() {
    _db = null;
    if (isDisposed && !hasListenersOf(databaseName)) return;
    unawaited(probeName(databaseName, _probeAfterClose));
  }

  /// Opens the database without a version, which queues behind the upgrade. A
  /// version above this build's supersedes the name. A deleted database opens
  /// at version 0 and that open is aborted, so the probe never makes it.
  Future<void> _probeAfterClose() async {
    if (supersededOf(databaseName) != null) return;
    final found = await _openedVersion();
    if (found == null || schemaOf(found) <= indexedDbSchemaVersion) return;
    supersede(
      databaseName,
      newerIndexedDbSchemaError(
        found: schemaOf(found),
        opensNewest: indexedDbSchemaVersion,
      ),
    );
  }

  Future<int?> _openedVersion() async {
    await awaitClosedConnections(databaseName);
    final completer = Completer<int?>();
    final web.IDBOpenDBRequest request;
    try {
      request = indexedDb.open(databaseName);
    } catch (_) {
      return null;
    }
    request.onupgradeneeded = ((web.IDBVersionChangeEvent event) {
      if (event.oldVersion != 0) return;
      request.transaction?.abort();
    }).toJS;
    request.onsuccess = guarded(completer, (f) => openFailure(f, ''), (
      web.Event _,
    ) {
      final db = request.result as web.IDBDatabase;
      connectionOpened(databaseName, db, onVersionChange: () {});
      final version = db.version;
      connectionClosed(db);
      if (!completer.isCompleted) completer.complete(version);
    }).toJS;
    request.onerror = ((web.Event _) {
      if (!completer.isCompleted) completer.complete(null);
    }).toJS;
    return completer.future;
  }

  /// The error of an open for a call on [key] that the browser refused with
  /// [failure]: a [StorageFullError] when it refused for lack of quota, else a
  /// [StoreOpenError] carrying the browser's own name and message.
  static StorageError openFailure(Object? failure, String key) {
    final mapped = mapWriteFailure(key, failure);
    if (mapped is StorageFullError) return mapped;
    final name = jsErrorName(failure);
    final message = failure != null && failure.isA<JSObject>()
        ? jsErrorMessage(failure)
        : null;
    return StoreOpenError(
      key: key,
      causeName: name,
      causeMessage: name == null && message == null
          ? failure?.toString()
          : message,
      cause: mapped.cause,
    );
  }

  /// Whether the mark forbids this build to change the store: its `writer` is
  /// above this build's minor. Set at every open by [_checkFormatMark].
  bool _writeForbidden = false;

  /// The store's format major and the `writer` its mark named, as read by the
  /// last open: the refusal of [_grant] names them.
  int _markVersion = indexedDbFormatVersion;
  int _markWriter = 0;

  /// The yes to change the store for a call on [key], opening the connection
  /// first. Throws
  /// `IncompatibleStoreError` with `readable` true when the mark forbids it.
  Future<MayChange> mayChange(String key) async => _grant(await open(key));

  /// The yes to change the volume database [volume] of this bucket: the
  /// bucket's mark rules it, so the same refusal applies.
  Future<MayChange> mayChangeOfVolume(
    web.IDBDatabase volume,
    String key,
  ) async {
    await mayChange(key);
    return _grant(volume);
  }

  /// [mayChange] for background work: null, in silence, when the mark forbids.
  Future<MayChange?> mayChangeOrNull(String key) async {
    try {
      return await mayChange(key);
    } on IncompatibleStoreError catch (error, stack) {
      if (error.readable) return null;
      Error.throwWithStackTrace(error, stack);
    }
  }

  MayChange _grant(web.IDBDatabase db) {
    if (_writeForbidden) {
      throw gateRefusal(
        owner: 'indexed_db',
        key: '$indexedDbReservedStore/$indexedDbFormatKey',
        major: _markVersion,
        oldestMajor: 1,
        requiredMinor: _markWriter,
        readable: true,
      );
    }
    return MayChange._(db);
  }

  /// Whether this instance has read or written the current format mark.
  bool formatMarked = false;

  /// The format the store was born at; the mark carries it once written.
  int born = 1;

  /// Fields of the format mark this build does not know, kept on a rewrite.
  Carried markCarried = Carried.none;

  /// The minor the format mark read at open records; 0 when it has none.
  int _markMinor = 0;

  /// The format mark's row in the reserved store: a map with the layout
  /// version this code writes, the format the store was born at, the minor
  /// this build writes and the fields of the mark this build does not know.
  JSObject _formatMark() =>
      encodeIndexedDbFormatMark(
            born: born,
            minor: indexedDbMarkMinor(_markMinor),
            carried: markCarried,
          ).jsify()
          as JSObject;

  /// The format mark a transaction puts over the row it read, so a newer minor
  /// and the fields of a newer mark that another instance wrote since this one
  /// opened survive. A row that is gone gets this build's mark.
  JSObject formatMarkOver(JSAny? row) {
    if (row == null) return _formatMark();
    const key = '$indexedDbReservedStore/$indexedDbFormatKey';
    final mark = readIndexedDbFormatMark((row as JSObject).dartify(), key: key);
    return encodeIndexedDbFormatMark(
          born: mark.born,
          minor: indexedDbMarkMinor(mark.minor),
          carried: mark.carried,
        ).jsify()
        as JSObject;
  }

  /// Reads the format mark for an open of a call on [key], as [_readMark] does.
  /// A read of it that the browser fails is a failure of the open.
  Future<void> _checkFormatMark(web.IDBDatabase db, String key) async {
    try {
      await _readMark(db);
    } on ReadError catch (error, stack) {
      Error.throwWithStackTrace(
        StoreOpenError(
          key: key,
          causeMessage: '${error.cause}',
          cause: error.cause,
        ),
        stack,
      );
    } catch (error, stack) {
      Error.throwWithStackTrace(
        error is StorageError || error is StateError
            ? error
            : openFailure(error, key),
        stack,
      );
    }
  }

  /// Reads the format mark and refuses a store newer than this build. A
  /// missing mark reads as version 1, as on the file system; a present row
  /// that cannot be read throws CorruptedMetadataError.
  Future<void> _readMark(web.IDBDatabase db) async {
    await debugBeforeFormatMark?.call();
    final tx = transactionOn(db, indexedDbReservedStore.toJS, 'readonly');
    final raw = await readRequest(
      tx.objectStore(indexedDbReservedStore).get(indexedDbFormatKey.toJS),
      '',
    );
    if (raw == null) {
      // No mark: nothing this instance remembered of one still holds.
      formatMarked = false;
      _markMinor = 0;
      markCarried = Carried.none;
      born = 1;
      return;
    }
    const key = '$indexedDbReservedStore/$indexedDbFormatKey';
    if (!raw.isA<JSObject>()) {
      throw const CorruptedMetadataError(
        key,
        cause: 'the row is not an object',
      );
    }
    final mark = readIndexedDbFormatMark((raw as JSObject).dartify(), key: key);
    born = mark.born;
    _markMinor = mark.minor;
    markCarried = mark.carried;
    _markVersion = mark.version;
    _markWriter = mark.writer;
    if (mark.version >= indexedDbFormatVersion) formatMarked = true;
    _writeForbidden = !mayWrite('indexed_db', mark.writer);
    setReadOnly(databaseName, forbidden: _writeForbidden);
    if (!mayRead('indexed_db', mark.reader)) {
      final error = gateRefusal(
        owner: 'indexed_db',
        key: key,
        major: mark.version,
        oldestMajor: 1,
        requiredMinor: mark.reader,
        readable: false,
      );
      supersede(databaseName, error);
      throw error;
    }
  }
}
