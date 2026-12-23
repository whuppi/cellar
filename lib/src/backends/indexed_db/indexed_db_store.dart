part of 'indexed_db_backend_web.dart';

// The IndexedDB store behind [IndexedDbBackend]: one `objects` record per
// object and its body as Blob parts in `parts`, keyed `[key, generation, n]`.
//
// A write fills the parts of a fresh generation, one part per transaction,
// under an exclusive Web Lock on that generation's random lease id; its last
// transaction puts the record that names it. The parts of a generation no
// record names are swept only under that generation's exclusive lock taken
// with `ifAvailable`, so a reader, a handle or a writer still holding it is
// never touched.

/// Test hook: awaited by a delete after its lookup and before its transaction.
/// Null outside tests.
@visibleForTesting
Future<void> Function(String key)? debugAfterDeleteLookup;

/// Test hook: awaited before a connection's format mark is read, the moment a
/// browser can close the connection under an open. Null outside tests.
@visibleForTesting
Future<void> Function()? debugBeforeFormatMark;

/// The access of the database one backend opens: the state of its open
/// request while that is pending, free otherwise. Its changes are those of
/// the database name, so they outlive this backend while a listener remains.
final class _IndexedDbStoreAccess implements StoreAccessReporter {
  _IndexedDbStoreAccess(this._raw);

  final _RawIndexedDbBackend _raw;

  @override
  StoreAccess get access => accessOfName(_raw.databaseName);

  @override
  Stream<StoreAccess> get changes => accessChangesOf(_raw.databaseName);

  @override
  Future<void> ready() => _raw.readyForOpen();
}

/// The fixed size of one stored part: 4 MiB. Measured on the web bench:
/// 16 MiB wrote small objects three times slower in the first prototype, and
/// 4 MiB is the default the design was proven at.
const int _partSize = 4 * 1024 * 1024;

/// How many opens a backend makes before it gives up on a database that does
/// not hold every store of the current schema.
const int _openRounds = 5;

/// One open round's answer: the connection with the stores of the current
/// schema it lacks, a VersionError, or a versionless open that found no
/// database.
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

/// One object's record, parsed from the `objects` store.
typedef _ParsedRecord = IndexedDbObjectRecord;

/// One pinned version of an object: its record, its part Blobs and the shared
/// lease on its generation, which [release] lets go of.
final class _ObjectVersion {
  _ObjectVersion(this.record, this.parts, this.release);

  final _ParsedRecord record;
  final List<web.Blob> parts;
  final Future<void> Function() release;
}

/// One generation's shared Web Lock, counted across the handles and reads of
/// this backend object that hold it.
final class _Lease {
  _Lease(this.lease);

  final String lease;
  int count = 0;
  final Completer<void> ready = Completer<void>();
  Future<void> Function()? release;

  /// What a take that waits for this lease is woken by, when the count falls
  /// to zero.
  final List<void Function()> onIdle = [];
}

final class _LeaseHandle {
  _LeaseHandle(this.lease);

  final String lease;
  bool released = false;
}

class _RawIndexedDbBackend
    with DisposeGuard
    implements
        ObjectMover,
        StoredBytesReporter,
        OtherWriters,
        ObjectVerifier,
        AgeStamper,
        OldObjectsHost {
  _RawIndexedDbBackend({
    required this._databaseName,
    required this._durability,
    required this._clock,
    required this._checksum,
    required this._verifyReads,
    required this.heldStoreWait,
    this.onNotice,
  });

  final String _databaseName;
  final Durability _durability;
  final Clock _clock;
  final bool _checksum;
  final bool _verifyReads;
  final void Function(String message)? onNotice;

  /// The longest a call waits for a store an older build holds, counted from
  /// the moment the hold was proven, or null for no limit.
  final Duration? heldStoreWait;

  /// The bucket's database name — the stem every volume this bucket owns is
  /// named from.
  String get databaseName => _databaseName;

  /// Called before the first operation of this store: the opening step of the
  /// backend that owns it.
  void Function()? onFirstOperation;

  bool _operationStarted = false;

  /// Whether this backend's open now is a repair, one that waits for a
  /// connection of this page's own build. It picks the words of the notice.
  bool _repairing = false;

  web.IDBDatabase? _db;

  /// The commits of this instance that have completed and were counted.
  int _own = 0;

  /// The connections this backend has opened, counted where [_db] is set.
  int _connections = 0;

  final StoredBytesEmitter _reports = StoredBytesEmitter();
  final KeyQueue _queue = KeyQueue();
  final Map<String, _Lease> _leases = {};
  final BackgroundWork background = BackgroundWork();

  /// The engine that serves objects an older layout still holds, or null
  /// when the store holds none. It is built once, at the opening step.
  OldObjectsEngine? _older;
  Future<void>? _olderInit;

  @override
  String get disposeLabel => 'IndexedDbBackend';

  /// Completes when this backend is disposed: a call that waits for the store
  /// then ends with the disposed error.
  final Completer<void> _disposing = Completer<void>();

  /// The open requests this backend waits for or sent, while they are pending:
  /// it is an owner of each until it is disposed or stops waiting.
  final Set<IndexedDbOpening> _ownerOf = {};

  Future<void> dispose() async {
    markDisposed();
    if (!_disposing.isCompleted) _disposing.complete();
    for (final opening in _ownerOf) {
      opening.disown(this);
    }
    _ownerOf.clear();
    final open = _db;
    if (open != null) connectionClosed(open);
    _db = null;
    await background.idle;
  }

  /// [future], or the disposed error once this backend is disposed. A call
  /// that waits for a request of its database ends at once with that error.
  Future<T> _untilDisposed<T>(Future<T> future) {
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
    return _untilDisposed(waiting).whenComplete(() {
      entry.disown(this);
      _ownerOf.remove(entry);
    });
  }

  /// Completes when the store is open for this backend, sending the open when
  /// nothing is pending and none is connected, as the first call does; throws
  /// its [StoreHeldError], its [IncompatibleStoreError] or the disposed error
  /// (see [StoreAccessReporter]).
  Future<void> readyForOpen() async {
    checkNotDisposed();
    try {
      await _getDb(_openFailure);
    } catch (error, stack) {
      // Any other failure is reported by the first operation, as before.
      if (error is StoreHeldError ||
          error is IncompatibleStoreError ||
          isDisposed) {
        Error.throwWithStackTrace(error, stack);
      }
    }
  }

  /// Asks once whether the store holds objects an older layout still holds,
  /// and starts serving and draining them when it does.
  Future<void> ensureOlder() {
    if (isDisposed) return Future<void>.value();
    return _olderInit ??= _openOlder();
  }

  Future<void> _openOlder() async {
    try {
      await rungDatabase('');
      _older = await openOldObjects(this, born: _born);
      final rung = _older;
      if (rung != null) {
        background.add(rung.drain());
      }
    } catch (error, stack) {
      // A store that cannot be asked now is asked at the next operation.
      _olderInit = null;
      Error.throwWithStackTrace(error, stack);
    }
  }

  /// Whether an older layout still holds objects, for the tests of the rung.
  bool get holdsOlderObjects => _older != null;

  @override
  bool get keepsChecksums => _checksum;

  // ── Open and upgrade ────────────────────────────────────────────────

  /// The open connection, opening it first when it is closed. A failure to
  /// open is what [failed] makes of it: the caller says whether the operation
  /// is a read or a write of its key.
  Future<web.IDBDatabase> _getDb(
    StorageError Function(Object? failure) failed,
  ) async {
    checkNotDisposed();
    final refusal = supersededOf(_databaseName);
    if (refusal != null) throw refusal;
    if (_db != null) return _db!;
    // A request of this database that another backend holds is waited for:
    // it ends with the store open or refused, and this call then sends its
    // own, so each caller meets its own failure.
    for (
      var pending = pendingOpenOf(_databaseName);
      pending != null;
      pending = pendingOpenOf(_databaseName)
    ) {
      await _waitOn(pending);
      if (_db != null) return _db!;
    }
    final request = runOpenRequest(
      _databaseName,
      (opening) => _requestDb(failed, opening),
      notice: () => onNotice?.call(
        _repairing
            ? 'another tab of this application holds the store '
                  '"$_databaseName" open, so its repair waits; this open '
                  'continues when that tab closes or reloads.'
            : 'another tab of this application runs an older build and holds '
                  'the store "$_databaseName"; this open continues when that '
                  'tab closes or reloads.',
      ),
      heldWait: heldStoreWait,
      clock: _clock,
      locks: globalLockManager(),
    );
    // The request goes on after this call ends at dispose, so its own error
    // is not reported to the zone.
    request.ignore();
    return _untilDisposed(request);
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
    StorageError Function(Object? failure) failed,
    IndexedDbOpening opening,
  ) async {
    opening.own(this);
    _ownerOf.add(opening);
    var version = databaseVersionOf(indexedDbSchemaVersion);
    for (var round = 1; round <= _openRounds; round++) {
      final refusal = supersededOf(_databaseName);
      if (refusal != null) throw refusal;
      await awaitClosedConnections(_databaseName);
      _repairing = version != databaseVersionOf(indexedDbSchemaVersion);
      var answer = await _openRound(version, failed, opening);
      if (answer.versionError) {
        answer = await _openRound(null, failed, opening);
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
        supersede(_databaseName, error);
        throw error;
      }
      if (answer.missing.isEmpty) {
        final kept = await _keep(db, failed, opening);
        if (kept != null) return kept;
        version = databaseVersionOf(indexedDbSchemaVersion);
        continue;
      }
      connectionClosed(db);
      if (isLastRepairOf(found)) {
        throw StoreOpenError(
          causeMessage:
              'the database is at its last repair (version $found) and still '
              'lacks ${answer.missing.join(', ')}',
        );
      }
      version = nextRepairOf(found);
    }
    throw StoreOpenError(
      causeMessage:
          'the database did not hold every store after $_openRounds opens',
    );
  }

  /// One open of the database at [version], or versionless when null. The
  /// answer is the connection with the stores it lacks, the VersionError, or
  /// a versionless open that found no database.
  Future<_OpenAnswer> _openRound(
    int? version,
    StorageError Function(Object? failure) failed,
    IndexedDbOpening opening,
  ) async {
    final completer = Completer<Object?>();
    final web.IDBOpenDBRequest request;
    try {
      request = version == null
          ? _indexedDb.open(_databaseName)
          : _indexedDb.open(_databaseName, version);
    } catch (error) {
      throw _openFailure(error);
    }

    request.onupgradeneeded = _guarded(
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
          _born = indexedDbFormatVersion;
        }
        upgradeIndexedDbSchema(db);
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

    request.onsuccess = _guarded(completer, failed, (web.Event event) {
      final db = request.result as web.IDBDatabase;
      connectionOpened(_databaseName, db, onVersionChange: _afterVersionChange);
      final names = db.objectStoreNames;
      completer.complete(
        _OpenAnswer.opened(db, [
          for (final store in indexedDbStoresOfCurrentSchema())
            if (!names.contains(store)) store,
        ]),
      );
    }).toJS;

    request.onerror = _guarded(completer, failed, (web.Event event) {
      final failure = request.error;
      if (_jsErrorName(failure) == 'VersionError') {
        completer.complete(_OpenAnswer.versionError());
        return;
      }
      if (version == null && _jsErrorName(failure) == 'AbortError') {
        completer.complete(_OpenAnswer.none());
        return;
      }
      completer.completeError(_openFailure(failure));
    }).toJS;

    return (await completer.future) as _OpenAnswer;
  }

  /// Keeps [db], a connection with every store of the current schema, as this
  /// backend's connection, once its format mark is read. Answers null when the
  /// page or the browser closed [db] meanwhile: the open then goes round again.
  Future<web.IDBDatabase?> _keep(
    web.IDBDatabase db,
    StorageError Function(Object? failure) failed,
    IndexedDbOpening opening,
  ) async {
    try {
      await _checkFormatMark(db);
    } catch (error) {
      final closed = !isOpenConnection(db);
      connectionClosed(db);
      if (closed) return null;
      throw error is StorageError || error is StateError
          ? error
          : failed(error);
    }
    if (!isOpenConnection(db)) return null;
    // A backend disposed while its request ran keeps no connection.
    if (isDisposed) {
      connectionClosed(db);
      throw disposedError();
    }
    _db = db;
    _connections++;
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
    if (isDisposed && !hasListenersOf(_databaseName)) return;
    unawaited(probeName(_databaseName, _probeAfterClose));
  }

  /// Opens the database without a version, which queues behind the upgrade. A
  /// version above this build's supersedes the name. A deleted database opens
  /// at version 0 and that open is aborted, so the probe never makes it.
  Future<void> _probeAfterClose() async {
    if (supersededOf(_databaseName) != null) return;
    final found = await _openedVersion();
    if (found == null || schemaOf(found) <= indexedDbSchemaVersion) return;
    supersede(
      _databaseName,
      newerIndexedDbSchemaError(
        found: schemaOf(found),
        opensNewest: indexedDbSchemaVersion,
      ),
    );
  }

  Future<int?> _openedVersion() async {
    await awaitClosedConnections(_databaseName);
    final completer = Completer<int?>();
    final web.IDBOpenDBRequest request;
    try {
      request = _indexedDb.open(_databaseName);
    } catch (_) {
      return null;
    }
    request.onupgradeneeded = ((web.IDBVersionChangeEvent event) {
      if (event.oldVersion != 0) return;
      request.transaction?.abort();
    }).toJS;
    request.onsuccess = ((web.Event _) {
      final db = request.result as web.IDBDatabase;
      connectionOpened(_databaseName, db, onVersionChange: () {});
      final version = db.version;
      connectionClosed(db);
      if (!completer.isCompleted) completer.complete(version);
    }).toJS;
    request.onerror = ((web.Event _) {
      if (!completer.isCompleted) completer.complete(null);
    }).toJS;
    return completer.future;
  }

  /// The error an open that the browser refused is reported as: a
  /// [StoreOpenError] carrying the browser's own name and message.
  static StoreOpenError _openFailure(Object? failure) {
    if (failure != null && failure.isA<JSObject>()) {
      final name = _jsErrorName(failure);
      final message = _jsErrorMessage(failure);
      if (name != null || message != null) {
        return StoreOpenError(causeName: name, causeMessage: message);
      }
    }
    return StoreOpenError(causeMessage: failure?.toString());
  }

  Future<web.IDBDatabase> _getDbToRead(String key) =>
      _getDb((failure) => mapReadFailure(key, failure));

  // ── Write failures and transactions ─────────────────────────────────

  /// The first failure a write reported since a write last committed, kept as
  /// text. A browser may close every connection of the origin after a
  /// backing-store error (Chrome was observed to), and the writes that follow
  /// then fail with an `InvalidStateError` that says nothing about why. The
  /// failure is forgotten when a write commits: the connection works.
  String? _firstWriteFailure;

  WriteError _writeFailed(String key, Object? failure) {
    final mapped = mapWriteFailure(key, failure);
    final earlier = _firstWriteFailure;
    if (earlier != null && _jsErrorName(failure) == 'InvalidStateError') {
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
  Future<T> _unlessSuperseded<T>(Future<T> Function() run) async {
    try {
      return await run();
    } catch (error, stack) {
      final unclear =
          error is! StorageError ||
          error is ReadError ||
          (error is WriteError && error is! StorageFullError);
      if (unclear) {
        final probing = probingOf(_databaseName);
        final wait = heldStoreWait;
        if (probing != null) {
          await _untilDisposed(
            wait == null ? probing : probing.timeout(wait, onTimeout: () {}),
          );
        }
        final refusal = supersededOf(_databaseName);
        if (refusal != null) Error.throwWithStackTrace(refusal, stack);
      }
      Error.throwWithStackTrace(error, stack);
    }
  }

  /// [_readTyped] of this database (see [_unlessSuperseded]).
  Future<T> _reading<T>(String key, Future<T> Function() body) =>
      _unlessSuperseded(() => _readTyped(key, body));

  /// Runs [body] in one read-write transaction over [stores] of this
  /// bucket's database and completes when the transaction has committed.
  /// [key] names the object the write is for, in the errors.
  ///
  /// A write that [counts] reads the number of commits of the objects store
  /// first and puts it back raised by one, in the same transaction, so a
  /// change that commits is counted and one that does not is not.
  Future<T> _write<T>(
    List<String> stores,
    String key,
    T Function(_WriteTx tx) body, {
    bool counts = true,
    bool marks = true,
    void Function()? onCommitted,
  }) => _unlessSuperseded(
    () => _writeOnce(
      stores,
      key,
      body,
      counts: counts,
      marks: marks,
      onCommitted: onCommitted,
    ),
  );

  Future<T> _writeOnce<T>(
    List<String> stores,
    String key,
    T Function(_WriteTx tx) body, {
    required bool counts,
    required bool marks,
    required void Function()? onCommitted,
  }) async {
    final db = await _getDb((failure) => _writeFailed(key, failure));
    final writeMark = marks && !_formatMarked;
    final txStores = <String>{
      ...stores,
      if (counts) indexedDbReservedStore,
      if (writeMark) indexedDbReservedStore,
    }.toList();
    final result = await _commit(
      db,
      txStores,
      key,
      (tx) {
        if (counts) {
          final reserved = tx.store(indexedDbReservedStore);
          tx.read(reserved.get(indexedDbCommitsKey.toJS), (current) {
            final count = _commitsOf(current);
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
                _formatMarkOver(row),
                indexedDbFormatKey.toJS,
              );
            },
          );
        }
        return body(tx);
      },
      durability: _durability,
      failed: _writeFailed,
      onCommitted: () {
        if (counts) _own++;
        if (writeMark) _formatMarked = true;
        onCommitted?.call();
      },
    );
    _firstWriteFailure = null;
    return result;
  }

  /// The connection count now, once the connection is open: a write notes it
  /// before its first part.
  @override
  Future<int> noteConnection(String key) async {
    await _getDb((failure) => _writeFailed(key, failure));
    return _connections;
  }

  /// Runs [proceed] inside a commit's transaction. A commit on a connection
  /// other than the one [noted] names first counts the parts of [generation]:
  /// the store may have been deleted under the write, so fewer than [partCount]
  /// fails the transaction and no record names parts that are gone.
  @override
  void partsKept(
    OldTx tx,
    String key,
    String generation,
    int partCount,
    int noted,
    void Function() proceed,
  ) {
    if (noted == _connections) {
      proceed();
      return;
    }
    tx.read(
      tx.store(indexedDbPartsStore).count(_generationRange(key, generation)),
      (found) {
        if ((found! as JSNumber).toDartInt < partCount) {
          tx.fail(
            WriteError(
              key,
              cause: 'the store was deleted while the object was written',
            ),
          );
          return;
        }
        proceed();
      },
    );
  }

  /// Whether this instance has read or written the current format mark.
  bool _formatMarked = false;

  /// The format the store was born at; the mark carries it once written.
  int _born = 1;

  /// Fields of the format mark this build does not know, kept on a rewrite.
  Carried _markCarried = Carried.none;

  /// The minor the format mark read at open records; 0 when it has none.
  int _markMinor = 0;

  /// The format mark's row in the reserved store: a map with the layout
  /// version this code writes, the format the store was born at, the minor
  /// this build writes and the fields of the mark this build does not know.
  JSObject _formatMark() =>
      encodeIndexedDbFormatMark(
            born: _born,
            minor: indexedDbMarkMinor(_markMinor),
            carried: _markCarried,
          ).jsify()
          as JSObject;

  /// The commits a counter row holds, read in a transaction that changes it. A
  /// value that is no whole number of 0 or more counts as 0, so a damaged
  /// counter never stops a write, a count or a clear.
  static int _commitsOf(JSAny? row) {
    if (row == null) return 0;
    final count = wholeNumberOf(row.dartify());
    return count == null || count < 0 ? 0 : count;
  }

  /// The format mark a transaction puts over the row it read, so a newer minor
  /// and the fields of a newer mark that another instance wrote since this one
  /// opened survive. A row that is gone gets this build's mark.
  JSObject _formatMarkOver(JSAny? row) {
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

  /// Reads the format mark and refuses a store newer than this build. A
  /// missing mark reads as version 1, as on the file system; a present row
  /// that cannot be read throws CorruptedMetadataError.
  Future<void> _checkFormatMark(web.IDBDatabase db) async {
    await debugBeforeFormatMark?.call();
    final tx = transactionOn(db, indexedDbReservedStore.toJS, 'readonly');
    final raw = await _readRequest(
      tx.objectStore(indexedDbReservedStore).get(indexedDbFormatKey.toJS),
      '',
    );
    if (raw == null) return;
    const key = '$indexedDbReservedStore/$indexedDbFormatKey';
    if (!raw.isA<JSObject>()) {
      throw const CorruptedMetadataError(
        key,
        cause: 'the row is not an object',
      );
    }
    final mark = readIndexedDbFormatMark((raw as JSObject).dartify(), key: key);
    _born = mark.born;
    _markMinor = mark.minor;
    _markCarried = mark.carried;
    if (mark.version >= indexedDbFormatVersion) _formatMarked = true;
  }

  // ── Other writers ───────────────────────────────────────────────────

  @override
  Future<int> mark() async {
    checkNotDisposed();
    int? count;
    int? others;
    await _write<void>(
      [indexedDbReservedStore],
      '',
      (tx) {
        tx.read(
          tx.store(indexedDbReservedStore).get(indexedDbCommitsKey.toJS),
          (current) {
            count = _commitsOf(current);
          },
        );
      },
      counts: false,
      marks: false,
      onCommitted: () => others = count! - _own,
    );
    return others!;
  }

  @override
  Future<void> settle() async {
    checkNotDisposed();
  }

  @override
  void Function() listen(void Function(StoredBytesReport report) onReport) =>
      _reports.listen(onReport);

  // ── Records ─────────────────────────────────────────────────────────

  JSObject _buildRecord({
    required int size,
    required String? rev,
    required String? contentType,
    required Map<String, String> metadata,
    required DateTime writtenAt,
    required DateTime? agedFrom,
    required String generation,
    required String lease,
    required int partCount,
    required String? crc32,
    Carried carried = Carried.none,
  }) =>
      encodeIndexedDbObjectRecord(
            size: size,
            rev: rev,
            contentType: contentType,
            metadata: metadata,
            writtenAt: writtenAt,
            agedFrom: agedFrom,
            generation: generation,
            lease: lease,
            partCount: partCount,
            crc32: crc32,
            carried: carried,
          ).jsify()
          as JSObject;

  _ParsedRecord _parseRecord(String key, JSAny raw) =>
      parseIndexedDbObjectRecord(key, raw.dartify());

  ObjectInfo _infoOf(_ParsedRecord record) => ObjectInfo(
    key: record.key,
    size: record.size,
    storedBytes: record.size,
    contentType: record.contentType,
    metadata: record.metadata,
    lastModified: record.writtenAt,
    encrypted: false,
    etag: record.etag,
    agedFrom: record.agedFrom,
  );

  Future<_ParsedRecord?> _readRecord(String key) => _reading(key, () async {
    final db = await _getDbToRead(key);
    final store = transactionOn(
      db,
      indexedDbObjectsStore.toJS,
      'readonly',
    ).objectStore(indexedDbObjectsStore);
    final raw = await _readRequest(store.get(key.toJS), key);
    return raw == null ? null : _parseRecord(key, raw);
  });

  /// Looks [key] up in the current store, then in the rung, asking the
  /// current store once more when the rung has nothing: a move between the
  /// two reads leaves the object in the current store and not yet out of the
  /// rung's view of what it holds.
  Future<({_ParsedRecord? current, ObjectInfo? old})> _lookup(
    String key,
  ) async {
    final current = await _readRecord(key);
    if (current != null) return (current: current, old: null);
    final rung = _older;
    if (rung == null) return (current: null, old: null);
    final old = await rung.recordOf(key);
    if (old != null) return (current: null, old: old);
    final again = await _readRecord(key);
    return (current: again, old: null);
  }

  void _checkCondition(
    String key,
    _ParsedRecord? current, {
    required bool ifAbsent,
    required String? ifMatch,
  }) {
    if (!ifAbsent && ifMatch == null) return;
    final actual = current?.etag;
    if (ifAbsent ? actual == null : actual == ifMatch) return;
    throw PreconditionFailedError(key, expected: ifMatch, actual: actual);
  }

  static web.IDBKeyRange _generationRange(String key, String generation) =>
      web.IDBKeyRange.bound(
        <JSAny>[key.toJS, generation.toJS].toJS,
        <JSAny>[key.toJS, generation.toJS, <JSAny>[].toJS].toJS,
      );

  // ── Write ───────────────────────────────────────────────────────────

  Future<void> write(
    String key,
    Uint8List bytes, [
    WriteOptions options = const WriteOptions(),
  ]) => writeStream(key, Stream<List<int>>.value(bytes), options);

  Future<void> writeStream(
    String key,
    Stream<List<int>> byteStream, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    checkNotDisposed();
    checkConditionsExclusive(options);
    await ensureOlder();
    await _writeStream(key, byteStream, options);
  }

  Future<void> _writeStream(
    String key,
    Stream<List<int>> byteStream,
    WriteOptions options,
  ) async {
    await _precheckWrite(key, options);
    final token = _newIncarnation();
    final letGo = await _holdWriter(token);
    var released = false;
    Future<void> releaseWriter() async {
      if (released) return;
      released = true;
      await letGo?.call();
    }

    final put = <int>[];
    var partCount = 0;
    var size = 0;
    final crc = _checksum ? Crc32() : null;
    var pieces = <Uint8List>[];
    var fill = 0;

    Future<void> flushPart() async {
      final blob = web.Blob(
        <web.BlobPart>[for (final piece in pieces) piece.toJS].toJS,
      );
      final index = partCount++;
      put.add(index);
      await _putPartBlob(key, token, index, blob);
      pieces = <Uint8List>[];
      fill = 0;
    }

    try {
      final noted = await noteConnection(key);
      await for (final chunk in byteStream) {
        if (chunk.isEmpty) continue;
        var offset = 0;
        while (offset < chunk.length) {
          final take = min(_partSize - fill, chunk.length - offset);
          final piece = chunk is Uint8List
              ? Uint8List.sublistView(chunk, offset, offset + take)
              : Uint8List.fromList(chunk.sublist(offset, offset + take));
          pieces.add(piece);
          crc?.add(piece);
          fill += take;
          size += take;
          offset += take;
          if (fill == _partSize) await flushPart();
        }
        options.onProgress?.call(size, null);
      }
      if (fill > 0) await flushPart();
      final crc32 = crc == null ? null : Crc32.text(crc.value);
      await _queue.run(key, () async {
        final found = await _lookup(key);
        final beforeSize = found.current?.size ?? found.old?.size ?? 0;
        _reports.changing(key, before: beforeSize);
        _ParsedRecord? replaced;
        var committedBefore = beforeSize;
        try {
          final committed = await _commitRecord(
            key: key,
            token: token,
            size: size,
            partCount: partCount,
            crc32: crc32,
            contentType: options.contentType,
            metadata: options.metadata,
            agedFrom: options.agedFrom,
            options: options,
            noted: noted,
          );
          replaced = committed.replaced;
          committedBefore = committed.before;
          _reports.changed(key, before: committedBefore, after: size);
        } catch (error, stack) {
          _reports.changed(key, before: beforeSize, after: beforeSize);
          Error.throwWithStackTrace(error, stack);
        }
        if (replaced != null) {
          await _sweepGeneration(key, replaced.generation);
        }
      });
    } catch (error, stack) {
      for (final index in put) {
        try {
          await _deletePart(key, token, index);
        } catch (_) {
          // The sweep removes what could not be deleted now.
        }
      }
      Error.throwWithStackTrace(error, stack);
    } finally {
      await releaseWriter();
    }
  }

  Future<_ParsedRecord?> _precheckWrite(String key, WriteOptions options) =>
      _reading(key, () async {
        final found = await _lookup(key);
        final current = found.current;
        if (current != null) {
          _checkCondition(
            key,
            current,
            ifAbsent: options.ifAbsent,
            ifMatch: options.ifMatch,
          );
          return current;
        }
        final old = found.old;
        if (old != null) {
          final actual = old.etag;
          if (options.ifAbsent ||
              (options.ifMatch != null && actual != options.ifMatch)) {
            throw PreconditionFailedError(
              key,
              expected: options.ifMatch,
              actual: actual,
            );
          }
          return null;
        }
        _checkCondition(
          key,
          null,
          ifAbsent: options.ifAbsent,
          ifMatch: options.ifMatch,
        );
        final conflict = await _conflictOf(key);
        if (conflict != null) {
          throw KeyConflictError(key, conflictsWith: conflict);
        }
        return null;
      });

  /// The key of an object that stands in the way of a new object at [key]:
  /// its nearest ancestor that is an object, else an object below it.
  Future<String?> _conflictOf(String key) => _reading(key, () async {
    final conflict = await _conflictOfObjects(key);
    if (conflict != null) return conflict;
    final rung = _older;
    if (rung == null) return null;
    for (final ancestor in keyAncestors(key)) {
      if (await rung.recordOf(ancestor) != null) return ancestor;
    }
    final page = await rung.recordsUnder('$key/', limit: 1);
    if (page.records.isNotEmpty) return page.records.first.key;
    // A move between the objects and rung views could have carried a
    // conflicting object into the current store.
    return _conflictOfObjects(key);
  });

  Future<String?> _conflictOfObjects(String key) async {
    final db = await _getDbToRead(key);
    final ancestors = keyAncestors(key);
    final prefix = '$key/';
    final tx = transactionOn(db, indexedDbObjectsStore.toJS, 'readonly');
    final objects = tx.objectStore(indexedDbObjectsStore);
    final counts = [for (final a in ancestors) objects.count(a.toJS)];
    final cursorReq = objects.openKeyCursor(keysUnder(prefix));
    final results = await Future.wait([
      for (final request in counts) _readRequest(request, key),
    ]);
    for (var i = 0; i < ancestors.length; i++) {
      final count = results[i];
      if (count != null && count.isA<JSNumber>()) {
        final under =
            wholeNumberOf(count.dartify()) ?? (count as JSNumber).toDartInt;
        if (under > 0) return ancestors[i];
      }
    }
    final cursor = await _readRequest(cursorReq, key);
    if (cursor != null) {
      return ((cursor as web.IDBCursor).key! as JSString).toDart;
    }
    return null;
  }

  void _checkKeyRuleInTx(_WriteTx tx, String key, void Function() proceed) {
    final ancestors = keyAncestors(key);
    var index = 0;
    final objects = tx.store(indexedDbObjectsStore);
    final rung = _older;
    void checkOldUnder() {
      if (rung == null) {
        proceed();
        return;
      }
      rung.firstUnderIn(tx, '$key/', (found) {
        if (found != null) {
          tx.fail(KeyConflictError(key, conflictsWith: found));
          return;
        }
        proceed();
      });
    }

    void checkUnder() {
      final prefix = '$key/';
      tx.read(objects.openKeyCursor(keysUnder(prefix)), (cursor) {
        if (cursor != null) {
          final first = ((cursor as web.IDBCursor).key! as JSString).toDart;
          tx.fail(KeyConflictError(key, conflictsWith: first));
          return;
        }
        checkOldUnder();
      });
    }

    void next() {
      if (index >= ancestors.length) {
        checkUnder();
        return;
      }
      final ancestor = ancestors[index++];
      tx.read(objects.count(ancestor.toJS), (count) {
        final under =
            wholeNumberOf(count?.dartify()) ?? (count! as JSNumber).toDartInt;
        if (under > 0) {
          tx.fail(KeyConflictError(key, conflictsWith: ancestor));
          return;
        }
        if (rung == null) {
          next();
          return;
        }
        rung.recordIn(tx, ancestor, (info) {
          if (info != null) {
            tx.fail(KeyConflictError(key, conflictsWith: ancestor));
            return;
          }
          next();
        });
      });
    }

    next();
  }

  /// Commits the record of [key] and answers what it replaced, with the size
  /// the transaction saw there (0 for no object), which the report closes with.
  Future<({_ParsedRecord? replaced, int before})> _commitRecord({
    required String key,
    required String token,
    required int size,
    required int partCount,
    required String? crc32,
    required String? contentType,
    required Map<String, String> metadata,
    required DateTime? agedFrom,
    required WriteOptions options,
    required int noted,
  }) async {
    _ParsedRecord? replaced;
    var before = 0;
    final rung = _older;
    await _write(
      [indexedDbObjectsStore, if (rung != null) ...rung.spaces],
      key,
      (tx) => partsKept(tx, key, token, partCount, noted, () {
        final objects = tx.store(indexedDbObjectsStore);
        tx.read(objects.get(key.toJS), (currentRaw) {
          final current = currentRaw == null
              ? null
              : _parseRecord(key, currentRaw);
          void place() {
            replaced = current;
            tx.put(
              indexedDbObjectsStore,
              _buildRecord(
                size: size,
                rev: newRev(),
                contentType: contentType,
                metadata: metadata,
                writtenAt: _clock.now(), // clock-ok: stamps a date
                agedFrom: agedFrom,
                generation: token,
                lease: token,
                partCount: partCount,
                crc32: crc32,
                carried: Carried.none,
              ),
              key.toJS,
            );
          }

          if (current != null) {
            _checkCondition(
              key,
              current,
              ifAbsent: options.ifAbsent,
              ifMatch: options.ifMatch,
            );
            before = current.size;
            place();
            if (rung != null) rung.reapIn(tx, key);
            return;
          }
          void whenOld(ObjectInfo? old) {
            if (old != null) {
              final actual = old.etag;
              if (options.ifAbsent ||
                  (options.ifMatch != null && actual != options.ifMatch)) {
                tx.fail(
                  PreconditionFailedError(
                    key,
                    expected: options.ifMatch,
                    actual: actual,
                  ),
                );
                return;
              }
              before = old.size;
              place();
              rung!.removeIn(tx, key);
              return;
            }
            _checkCondition(
              key,
              null,
              ifAbsent: options.ifAbsent,
              ifMatch: options.ifMatch,
            );
            _checkKeyRuleInTx(tx, key, () {
              place();
              if (rung != null) rung.reapIn(tx, key);
            });
          }

          if (rung == null) {
            whenOld(null);
          } else {
            rung.recordIn(tx, key, whenOld);
          }
        });
      }),
      counts: !isStateKey(key),
    );
    return (replaced: replaced, before: before);
  }

  /// A part Blob with its own copy of [blob]'s bytes: a stored Blob put
  /// into another record shares the first record's on-disk data on Safari,
  /// which deleting the first record's rows then takes away.
  Future<web.Blob> _ownedPart(web.Blob blob) async =>
      web.Blob(<web.BlobPart>[(await _blobBytes(blob)).toJS].toJS);

  Future<void> _putPartBlob(
    String key,
    String token,
    int index,
    web.Blob blob,
  ) => _write([indexedDbPartsStore], key, (tx) {
    tx.put(
      indexedDbPartsStore,
      blob,
      <JSAny>[key.toJS, token.toJS, index.toJS].toJS,
    );
  }, counts: false);

  Future<void> _deletePart(String key, String token, int index) =>
      _write([indexedDbPartsStore], key, (tx) {
        tx.delete(
          indexedDbPartsStore,
          <JSAny>[key.toJS, token.toJS, index.toJS].toJS,
        );
      }, counts: false);

  /// Deletes the parts of [generation] of [key] when no object record names
  /// it. The record is read and the parts deleted in one read-write
  /// transaction, so a commit cannot land between the two. A sweep that cannot
  /// delete now leaves the generation for the next.
  Future<void> _deletePartsIfDead(String key, String generation) async {
    try {
      await _write([indexedDbObjectsStore, indexedDbPartsStore], key, (tx) {
        tx.read(tx.store(indexedDbObjectsStore).get(key.toJS), (raw) {
          if (raw != null) {
            final record = _parseRecord(key, raw);
            if (record.generation == generation) return;
          }
          tx.deleteGeneration(
            key,
            generation,
            _generationRange(key, generation),
          );
        });
      }, counts: false);
    } catch (_) {
      // A sweep that cannot delete now leaves the generation for the next.
    }
  }

  // ── The generation lease and the sweep ──────────────────────────────

  Future<Future<void> Function()?> _holdWriter(String token) async {
    final locks = globalLockManager();
    if (locks == null) return null;
    return holdLock(locks, generationLockName(_databaseName, token));
  }

  Future<_LeaseHandle> _acquireLease(String lease) async {
    var entry = _leases[lease];
    if (entry == null) {
      entry = _Lease(lease);
      _leases[lease] = entry;
      final locks = globalLockManager();
      if (locks == null) {
        entry.ready.complete();
      } else {
        final acquired = entry;
        unawaited(
          holdLock(
            locks,
            generationLockName(_databaseName, lease),
            shared: true,
          ).then(
            (release) {
              acquired.release = release;
              if (!acquired.ready.isCompleted) acquired.ready.complete();
            },
            onError: (Object error, StackTrace stack) {
              if (!acquired.ready.isCompleted) {
                acquired.ready.completeError(error, stack);
              }
            },
          ),
        );
      }
    }
    try {
      await entry.ready.future;
    } catch (error, stack) {
      if (identical(_leases[lease], entry) && entry.count == 0) {
        _leases.remove(lease);
      }
      Error.throwWithStackTrace(error, stack);
    }
    entry.count++;
    return _LeaseHandle(lease);
  }

  Future<void> _releaseLease(_LeaseHandle handle) async {
    if (handle.released) return;
    handle.released = true;
    final entry = _leases[handle.lease];
    if (entry == null) return;
    entry.count--;
    if (entry.count > 0) return;
    if (identical(_leases[handle.lease], entry)) _leases.remove(handle.lease);
    for (final wake in List.of(entry.onIdle)) {
      wake();
    }
    await entry.release?.call();
  }

  /// Deletes the parts of [generation] of [key] when no reader or writer holds
  /// that generation's exclusive lock and no record names it. A generation
  /// token is new for every write and never reused, and its writer holds the
  /// lock from before its first part until after its record commits; a sweep
  /// that holds the lock therefore sees either no writer or a committed
  /// record, and the recheck under the lock sees that commit. With no Web
  /// Locks, a generation this instance holds no lease on is rechecked and
  /// deleted; across instances nothing is proven and the notice already told
  /// that tabs are not coordinated.
  Future<void> _sweepGeneration(String key, String generation) async {
    if (isDisposed) return;
    final locks = globalLockManager();
    if (locks == null) {
      final entry = _leases[generation];
      if (entry != null && entry.count > 0) return;
      await _deletePartsIfDead(key, generation);
      return;
    }
    final release = await holdLock(
      locks,
      generationLockName(_databaseName, generation),
      ifAvailable: true,
    );
    if (release == null) return;
    try {
      await _deletePartsIfDead(key, generation);
    } finally {
      await release();
    }
  }

  /// Removes the parts of every generation no record names, each under its
  /// exclusive lock taken with `ifAvailable`. With no Web Locks it does
  /// nothing: no instance can prove another is gone.
  Future<void> sweepGenerations() async {
    if (isDisposed) return;
    final locks = globalLockManager();
    if (locks == null) return;
    final orphans = await _reading('', () async {
      final db = await _getDbToRead('');
      final tx = transactionOn(
        db,
        [indexedDbObjectsStore.toJS, indexedDbPartsStore.toJS].toJS,
        'readonly',
      );
      final objects = tx.objectStore(indexedDbObjectsStore);
      final parts = tx.objectStore(indexedDbPartsStore);
      final recKeysReq = objects.getAllKeys();
      final recValsReq = objects.getAll();
      final partKeysReq = parts.getAllKeys();
      final recKeys = (await _readRequest(recKeysReq, ''))! as JSArray<JSAny?>;
      final recVals = (await _readRequest(recValsReq, ''))! as JSArray<JSAny?>;
      final partKeys =
          (await _readRequest(partKeysReq, ''))! as JSArray<JSAny?>;
      final live = <String, String>{};
      final rk = recKeys.toDart;
      final rv = recVals.toDart;
      for (var i = 0; i < rk.length; i++) {
        final key = (rk[i]! as JSString).toDart;
        if (key.isEmpty) continue;
        final value = rv[i];
        if (value == null) continue;
        final gen = indexedDbObjectRecordGeneration(value.dartify());
        if (gen != null) live[key] = gen;
      }
      final seen = <String>{};
      final found = <({String key, String generation})>[];
      for (final pk in partKeys.toDart) {
        final cells = (pk!.dartify()! as List).cast<Object?>();
        final key = cells[0]! as String;
        final generation = cells[1]! as String;
        if (live[key] == generation) continue;
        if (seen.add('$key\u0000$generation')) {
          found.add((key: key, generation: generation));
        }
      }
      return found;
    });
    for (final orphan in orphans) {
      if (isDisposed) return;
      await _sweepGeneration(orphan.key, orphan.generation);
    }
  }

  // ── Read ────────────────────────────────────────────────────────────

  Future<Uint8List> _blobBytes(web.Blob blob) async =>
      (await blob.arrayBuffer().toDart).toDart.asUint8List();

  Future<_ObjectVersion> pin(String key) => _reading(key, () async {
    await ensureOlder();
    while (true) {
      final first = await _readRecord(key);
      if (first == null) throw ObjectNotFoundError(key);
      final lease = await _acquireLease(first.lease);
      var keep = false;
      try {
        final snapshot = await _readUnderLease(key, first);
        final still = snapshot.record;
        final same =
            still != null &&
            still.lease == first.lease &&
            still.generation == first.generation;
        if (same) {
          if (!snapshot.complete) {
            throw CorruptedObjectError(
              key,
              cause: 'missing part of generation ${first.generation}',
            );
          }
          keep = true;
          return _ObjectVersion(
            still,
            snapshot.parts,
            () => _releaseLease(lease),
          );
        }
        if (snapshot.complete) {
          keep = true;
          return _ObjectVersion(
            first,
            snapshot.parts,
            () => _releaseLease(lease),
          );
        }
      } finally {
        if (!keep) await _releaseLease(lease);
      }
    }
  });

  Future<({_ParsedRecord? record, List<web.Blob> parts, bool complete})>
  _readUnderLease(String key, _ParsedRecord first) => _reading(key, () async {
    final db = await _getDbToRead(key);
    final tx = transactionOn(
      db,
      [indexedDbObjectsStore.toJS, indexedDbPartsStore.toJS].toJS,
      'readonly',
    );
    final objects = tx.objectStore(indexedDbObjectsStore);
    final parts = tx.objectStore(indexedDbPartsStore);
    final range = _generationRange(key, first.generation);
    final recReq = objects.get(key.toJS);
    final valsReq = parts.getAll(range);
    final keysReq = parts.getAllKeys(range);
    final recRaw = await _readRequest(recReq, key);
    final vals = (await _readRequest(valsReq, key))! as JSArray<JSAny?>;
    final keys = (await _readRequest(keysReq, key))! as JSArray<JSAny?>;
    final record = recRaw == null ? null : _parseRecord(key, recRaw);
    final indexed = <int, web.Blob>{};
    final dartKeys = keys.toDart;
    final dartVals = vals.toDart;
    for (var i = 0; i < dartKeys.length; i++) {
      final cells = (dartKeys[i]!.dartify()! as List).cast<Object?>();
      final index = wholeNumberOf(cells[2]) ?? (cells[2]! as num).toInt();
      final value = dartVals[i];
      if (value == null || !value.isA<JSObject>()) {
        throw CorruptedObjectError(key, cause: 'part $index is not a Blob');
      }
      indexed[index] = value as web.Blob;
    }
    final list = <web.Blob>[];
    var complete = indexed.length == first.partCount;
    for (var i = 0; i < first.partCount; i++) {
      final blob = indexed[i];
      if (blob == null) {
        complete = false;
        break;
      }
      list.add(blob);
    }
    return (record: record, parts: list, complete: complete);
  });

  void _expectChecksum(String key, String kept, int actual) {
    if (Crc32.text(actual) == kept) return;
    throw CorruptedObjectError(key, cause: crcMismatchCause(actual, kept));
  }

  Future<Uint8List> read(String key) async {
    checkNotDisposed();
    await ensureOlder();
    return _reading(key, () async {
      for (var attempt = 0; attempt < 4; attempt++) {
        final found = await _lookup(key);
        final rec = found.current;
        final rung = _older;
        if (rec == null) {
          final info = found.old;
          if (rung != null && info != null) {
            try {
              return await rung.readRange(key, start: 0, length: info.size);
            } on ObjectNotFoundError {
              continue;
            }
          }
          throw ObjectNotFoundError(key);
        }
        final v = await pin(key);
        try {
          final builder = BytesBuilder(copy: false);
          for (final blob in v.parts) {
            builder.add(await _blobBytes(blob));
          }
          final bytes = builder.takeBytes();
          if (_verifyReads && v.record.crc32 != null) {
            _expectChecksum(key, v.record.crc32!, Crc32.of(bytes));
          }
          return bytes;
        } finally {
          await v.release();
        }
      }
      throw ObjectNotFoundError(key);
    });
  }

  Stream<List<int>> readStream(String key) async* {
    checkNotDisposed();
    await ensureOlder();
    for (var attempt = 0; attempt < 4; attempt++) {
      final found = await _reading(key, () => _lookup(key));
      final rec = found.current;
      final rung = _older;
      if (rec == null) {
        final info = found.old;
        if (rung != null && info != null) {
          Uint8List bytes;
          try {
            bytes = info.size == 0
                ? Uint8List(0)
                : await _reading(
                    key,
                    () => rung.readRange(key, start: 0, length: info.size),
                  );
          } on ObjectNotFoundError {
            continue;
          }
          for (var offset = 0; offset < bytes.length; offset += _partSize) {
            final end = min(offset + _partSize, bytes.length);
            yield bytes.sublist(offset, end);
          }
          return;
        }
        throw ObjectNotFoundError(key);
      }
      final v = await pin(key);
      try {
        final crc = _verifyReads && v.record.crc32 != null ? Crc32() : null;
        for (final blob in v.parts) {
          final JSObject reader = blob.stream().getReader();
          while (true) {
            // A part's bytes may go with its database while the stream reads.
            final result = await _reading(
              key,
              () => reader.callMethod<JSPromise<JSObject>>('read'.toJS).toDart,
            );
            if (result.getProperty<JSBoolean>('done'.toJS).toDart) break;
            final bytes =
                (result.getProperty<JSAny?>('value'.toJS)! as JSUint8Array)
                    .toDart;
            crc?.add(bytes);
            yield bytes;
          }
        }
        if (crc != null) {
          _expectChecksum(key, v.record.crc32!, crc.value);
        }
      } finally {
        await v.release();
      }
      return;
    }
    throw ObjectNotFoundError(key);
  }

  Future<Uint8List> readRange(
    String key, {
    required int start,
    required int length,
  }) async {
    checkNotDisposed();
    await ensureOlder();
    return _reading(key, () async {
      for (var attempt = 0; attempt < 4; attempt++) {
        final found = await _lookup(key);
        final rec = found.current;
        final rung = _older;
        if (rec == null) {
          final info = found.old;
          if (rung != null && info != null) {
            final end = min(start + length, info.size);
            if (start >= info.size || end <= start) return Uint8List(0);
            try {
              return await rung.readRange(
                key,
                start: start,
                length: end - start,
              );
            } on ObjectNotFoundError {
              continue;
            }
          }
          throw ObjectNotFoundError(key);
        }
        final v = await pin(key);
        try {
          final size = v.record.size;
          final end = min(start + length, size);
          if (start >= size || end <= start) return Uint8List(0);
          final builder = BytesBuilder(copy: false);
          for (var n = start ~/ _partSize; n * _partSize < end; n++) {
            final partStart = n * _partSize;
            final partEnd = min(partStart + _partSize, size);
            final lo = max(start, partStart) - partStart;
            final hi = min(end, partEnd) - partStart;
            if (n >= v.parts.length) {
              throw CorruptedObjectError(
                key,
                cause: 'missing part $n of generation ${v.record.generation}',
              );
            }
            final buffer = await v.parts[n].slice(lo, hi).arrayBuffer().toDart;
            builder.add(buffer.toDart.asUint8List());
          }
          return builder.takeBytes();
        } finally {
          await v.release();
        }
      }
      throw ObjectNotFoundError(key);
    });
  }

  Future<ObjectInfo?> head(String key) async {
    checkNotDisposed();
    await ensureOlder();
    return _reading(key, () async {
      final found = await _lookup(key);
      if (found.current != null) return _infoOf(found.current!);
      return found.old;
    });
  }

  Future<bool> exists(String key) async {
    checkNotDisposed();
    await ensureOlder();
    return _reading(key, () async {
      final db = await _getDbToRead(key);
      final store = transactionOn(
        db,
        indexedDbObjectsStore.toJS,
        'readonly',
      ).objectStore(indexedDbObjectsStore);
      final result = await _readRequest(store.count(key.toJS), key);
      final found =
          wholeNumberOf(result?.dartify()) ?? (result! as JSNumber).toDartInt;
      if (found > 0) return true;
      final rung = _older;
      if (rung == null) return false;
      if (await rung.recordOf(key) != null) return true;
      return await _readRecord(key) != null;
    });
  }

  @override
  Future<VerifyOutcome> verify(String key) async {
    checkNotDisposed();
    await ensureOlder();
    return _reading(key, () async {
      final found = await _lookup(key);
      final rec = found.current;
      if (rec == null) {
        if (found.old != null) return VerifyOutcome.noChecksum;
        throw ObjectNotFoundError(key);
      }
      if (rec.crc32 == null) return VerifyOutcome.noChecksum;
      final v = await pin(key);
      try {
        final crc = Crc32();
        for (final blob in v.parts) {
          crc.add(await _blobBytes(blob));
        }
        _expectChecksum(key, rec.crc32!, crc.value);
        return VerifyOutcome.verified;
      } finally {
        await v.release();
      }
    });
  }

  /// Makes the old object at [key] current for a user's change: moved here, by
  /// another instance or tab, or gone. A move that finds the record changed
  /// looks the key up again, at most a few times; a lease held past the wait
  /// throws a [WriteError], since a change cannot wait for ever.
  Future<void> _makeCurrent(String key, OldObjectsEngine rung) async {
    for (var attempt = 0; attempt < 4; attempt++) {
      final found = await _lookup(key);
      if (found.current != null || found.old == null) return;
      final answer = await rung.moveNow(key, waitForLease: true);
      if (answer == OldMove.moved) return;
      if (answer == OldMove.held) {
        throw WriteError(key, cause: 'the object is held by a reader');
      }
    }
    throw WriteError(key, cause: 'the object kept changing');
  }

  Future<bool> _tryMoveNow(String key, OldObjectsEngine rung) async {
    try {
      return (await rung.moveNow(key, waitForLease: true)) == OldMove.moved;
    } on StorageFullError {
      return false;
    } on PreconditionFailedError {
      return false;
    }
  }

  Future<MaterializedUri> materializeKey(String key) async {
    checkNotDisposed();
    await ensureOlder();
    return _reading(key, () async {
      final rung = _older;
      final rec = await _readRecord(key);
      if (rec == null && rung != null) {
        final info = await rung.recordOf(key);
        if (info != null) {
          final moved = await _tryMoveNow(key, rung);
          if (!moved) {
            final Uint8List bytes;
            try {
              bytes = info.size == 0
                  ? Uint8List(0)
                  : await rung.readRange(key, start: 0, length: info.size);
            } on ObjectNotFoundError {
              // Moved under the read: a new lookup finds it in the current store.
              return materializeKey(key);
            }
            final blob = info.contentType != null
                ? web.Blob(
                    <web.BlobPart>[bytes.toJS].toJS,
                    web.BlobPropertyBag(type: info.contentType!),
                  )
                : web.Blob(<web.BlobPart>[bytes.toJS].toJS);
            final url = web.URL.createObjectURL(blob);
            return MaterializedUri(
              uri: Uri.parse(url),
              key: key,
              isSnapshot: true,
              dispose: () async {
                web.URL.revokeObjectURL(url);
              },
            );
          }
        }
      }
      final v = await pin(key);
      try {
        final blob = v.record.contentType != null
            ? web.Blob(
                <web.BlobPart>[for (final p in v.parts) p as web.BlobPart].toJS,
                web.BlobPropertyBag(type: v.record.contentType!),
              )
            : web.Blob(
                <web.BlobPart>[for (final p in v.parts) p as web.BlobPart].toJS,
              );
        final url = web.URL.createObjectURL(blob);
        var released = false;
        return MaterializedUri(
          uri: Uri.parse(url),
          key: key,
          isSnapshot: true,
          dispose: () async {
            if (released) return;
            released = true;
            web.URL.revokeObjectURL(url);
            await v.release();
          },
        );
      } catch (error, stack) {
        await v.release();
        Error.throwWithStackTrace(error, stack);
      }
    });
  }

  // ── Delete and metadata ─────────────────────────────────────────────

  /// Removes the object at [key] in one transaction over the current store and
  /// the old spaces. The lookup before it only opens the report; the
  /// transaction decides which record it removes, so an object that moved
  /// between the two is removed where it is then, and the report closes with
  /// the size the transaction saw.
  Future<void> delete(String key, {String? ifMatch}) async {
    checkNotDisposed();
    await ensureOlder();
    await _queue.run(key, () async {
      final rung = _older;
      final found = await _lookup(key);
      final opened = found.current?.size ?? found.old?.size ?? 0;
      _reports.changing(key, before: opened);
      await debugAfterDeleteLookup?.call(key);
      var seen = opened;
      var deleted = false;
      _ParsedRecord? removed;
      try {
        await _write(
          [indexedDbObjectsStore, if (rung != null) ...rung.spaces],
          key,
          (tx) {
            final objects = tx.store(indexedDbObjectsStore);
            tx.read(objects.get(key.toJS), (raw) {
              if (raw != null) {
                final now = _parseRecord(key, raw);
                seen = now.size;
                _checkCondition(key, now, ifAbsent: false, ifMatch: ifMatch);
                removed = now;
                deleted = true;
                tx.delete(indexedDbObjectsStore, key.toJS);
                if (rung != null) rung.reapIn(tx, key);
                return;
              }
              void absent() {
                seen = 0;
                if (ifMatch != null) {
                  tx.fail(PreconditionFailedError(key, expected: ifMatch));
                  return;
                }
                if (rung != null) rung.reapIn(tx, key);
              }

              if (rung == null) {
                absent();
                return;
              }
              rung.recordIn(tx, key, (info) {
                if (info == null) {
                  absent();
                  return;
                }
                seen = info.size;
                if (ifMatch != null && info.etag != ifMatch) {
                  tx.fail(
                    PreconditionFailedError(
                      key,
                      expected: ifMatch,
                      actual: info.etag,
                    ),
                  );
                  return;
                }
                deleted = true;
                rung.removeIn(tx, key);
              });
            });
          },
          counts: !isStateKey(key),
        );
        _reports.changed(key, before: seen, after: deleted ? 0 : seen);
      } catch (error, stack) {
        _reports.changed(key, before: seen, after: seen);
        Error.throwWithStackTrace(error, stack);
      }
      final gone = removed;
      if (gone != null) await _sweepGeneration(key, gone.generation);
    });
  }

  Future<void> deletePrefix(String prefix) async {
    checkNotDisposed();
    _reports.unknown(prefix);
    try {
      await ensureOlder();
      final rung = _older;
      await _write(
        [indexedDbObjectsStore, if (rung != null) ...rung.spaces],
        prefix,
        (tx) {
          tx.deletePrefix(indexedDbObjectsStore, prefix, keysUnder(prefix));
          rung?.removeUnderIn(tx, prefix);
        },
      );
    } finally {
      _reports.unknown(prefix);
    }
    await sweepGenerations();
  }

  /// Removes every row of every store except the commit counter, which the
  /// clear raises; writes the current format mark and sweeps the parts no
  /// record names. A held generation's parts stay for its
  /// reader and go when it lets go.
  Future<void> clearStore() async {
    checkNotDisposed();
    final db = await _getDb((failure) => _writeFailed('', failure));
    _reports.unknown('');
    _born = indexedDbFormatVersion;
    _markCarried = Carried.none;
    try {
      final oldSpaces = [
        for (final reader in indexedDbReaders) ...reader.spaces,
      ];
      await _unlessSuperseded(
        () => _commit<void>(
          db,
          [
            ...[
              indexedDbObjectsStore,
              indexedDbPartsStore,
              indexedDbReservedStore,
            ],
            ...oldSpaces,
          ],
          '',
          (tx) {
            tx.clear(indexedDbObjectsStore);
            // The commit counter is kept and counts this clear, so no instance
            // reads an older count again. Every other reserved row goes.
            tx.read(
              tx.store(indexedDbReservedStore).get(indexedDbCommitsKey.toJS),
              (current) {
                final count = _commitsOf(current);
                tx.read(
                  tx.store(indexedDbReservedStore).get(indexedDbFormatKey.toJS),
                  (row) {
                    tx.clear(indexedDbReservedStore);
                    tx.put(
                      indexedDbReservedStore,
                      (count + 1).toJS,
                      indexedDbCommitsKey.toJS,
                    );
                    tx.put(
                      indexedDbReservedStore,
                      _formatMarkOver(row),
                      indexedDbFormatKey.toJS,
                    );
                  },
                );
              },
            );
            for (final space in oldSpaces) {
              tx.clear(space);
            }
          },
          durability: _durability,
          failed: _writeFailed,
        ),
      );
    } finally {
      _reports.unknown('');
    }
    _own++;
    _formatMarked = true;
    _born = indexedDbFormatVersion;
    _markCarried = Carried.none;
    _older = null;
    _olderInit = null;
    await sweepGenerations();
  }

  String? _revOf(_ParsedRecord record) =>
      record.etag.startsWith('r') ? record.etag : null;

  JSObject _recordOfParsed(
    _ParsedRecord record, {
    String? contentType,
    Map<String, String>? metadata,
    DateTime? agedFrom,
    required String? rev,
  }) => _buildRecord(
    size: record.size,
    rev: rev,
    contentType: contentType ?? record.contentType,
    metadata: metadata ?? record.metadata,
    writtenAt: record.writtenAt,
    agedFrom: agedFrom ?? record.agedFrom,
    generation: record.generation,
    lease: record.lease,
    partCount: record.partCount,
    crc32: record.crc32,
    carried: record.carried,
  );

  Future<void> replaceMetadata(
    String key, {
    String? contentType,
    Map<String, String> metadata = const {},
    String? ifMatch,
  }) async {
    checkNotDisposed();
    await ensureOlder();
    final rung = _older;
    final pre = await _lookup(key);
    if (rung != null && pre.current == null && pre.old != null) {
      await _makeCurrent(key, rung);
    }
    await _queue.run(key, () async {
      final found = await _lookup(key);
      var current = found.current;
      if (current == null && found.old != null && rung != null) {
        await _makeCurrent(key, rung);
        current = await _readRecord(key);
      }
      if (current == null) {
        if (ifMatch != null) {
          throw PreconditionFailedError(key, expected: ifMatch, actual: null);
        }
        throw ObjectNotFoundError(key);
      }
      if (ifMatch != null && current.etag != ifMatch) {
        throw PreconditionFailedError(
          key,
          expected: ifMatch,
          actual: current.etag,
        );
      }
      final before = current.size;
      _reports.changing(key, before: before);
      var seen = before;
      try {
        await _write([indexedDbObjectsStore], key, (tx) {
          final objects = tx.store(indexedDbObjectsStore);
          tx.read(objects.get(key.toJS), (raw) {
            final now = raw == null ? null : _parseRecord(key, raw);
            if (ifMatch != null) {
              _checkCondition(key, now, ifAbsent: false, ifMatch: ifMatch);
            }
            if (now == null) {
              tx.fail(ObjectNotFoundError(key));
              return;
            }
            seen = now.size;
            tx.put(
              indexedDbObjectsStore,
              _buildRecord(
                size: now.size,
                rev: newRev(),
                contentType: contentType,
                metadata: metadata,
                writtenAt: now.writtenAt,
                agedFrom: now.agedFrom,
                generation: now.generation,
                lease: now.lease,
                partCount: now.partCount,
                crc32: now.crc32,
                carried: now.carried,
              ),
              key.toJS,
            );
          });
        }, counts: !isStateKey(key));
        _reports.changed(key, before: seen, after: seen);
      } catch (error, stack) {
        _reports.changed(key, before: seen, after: seen);
        Error.throwWithStackTrace(error, stack);
      }
    });
  }

  @override
  Future<void> stamp(
    String key, {
    required DateTime agedFrom,
    required String ifMatch,
  }) async {
    checkNotDisposed();
    await ensureOlder();
    final rung = _older;
    final pre = await _lookup(key);
    if (rung != null && pre.current == null && pre.old != null) {
      await _makeCurrent(key, rung);
    }
    await _write([indexedDbObjectsStore], key, (tx) {
      final objects = tx.store(indexedDbObjectsStore);
      tx.read(objects.get(key.toJS), (raw) {
        if (raw == null) {
          tx.fail(PreconditionFailedError(key, expected: ifMatch));
          return;
        }
        final now = _parseRecord(key, raw);
        if (now.etag != ifMatch) {
          tx.fail(
            PreconditionFailedError(key, expected: ifMatch, actual: now.etag),
          );
          return;
        }
        tx.put(
          indexedDbObjectsStore,
          _recordOfParsed(now, agedFrom: agedFrom, rev: _revOf(now)),
          key.toJS,
        );
      });
    }, counts: false);
  }

  // ── List and walk ───────────────────────────────────────────────────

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
  }) async {
    checkNotDisposed();
    await ensureOlder();
    return _reading(prefix, () async {
      validatePageLimit(limit);
      final after = cursorKey(cursor, 'r', prefix);
      final rung = _older;
      final db = await _getDbToRead(prefix);
      final stores = [indexedDbObjectsStore, ...?rung?.spaces];
      final tx = transactionOn(
        db,
        [for (final store in stores) store.toJS].toJS,
        'readonly',
      );
      final objects = tx.objectStore(indexedDbObjectsStore);
      final range = keysUnder(prefix, after: after);
      final keysReq = objects.getAllKeys(range, limit);
      final valuesReq = objects.getAll(range, limit);
      final oldPage = rung?.pageIn(tx, prefix, after: after, limit: limit);
      // One wait for every request of the transaction: when it aborts, the
      // wait throws the one error, and no request's error goes unheard.
      final replies = await Future.wait<Object?>([
        _readRequest(keysReq, prefix),
        _readRequest(valuesReq, prefix),
        ?oldPage,
      ]);
      final dartKeys = (replies[0]! as JSArray<JSAny?>).toDart;
      final dartValues = (replies[1]! as JSArray<JSAny?>).toDart;
      final current = <String, ObjectEntry>{};
      for (var i = 0; i < dartKeys.length; i++) {
        final key = (dartKeys[i]! as JSString).toDart;
        final info = _infoOf(_parseRecord(key, dartValues[i]!));
        current[key] = ObjectEntry(
          key: key,
          storedBytes: info.size,
          lastModified: info.lastModified,
          info: withInfo ? info : null,
        );
      }
      final found = oldPage == null
          ? null
          : replies[2]! as ({List<OldObject> scanned, List<OldObject> probed});
      final oldInfo = <String, ObjectInfo>{
        if (found != null)
          for (final object in [...found.scanned, ...found.probed])
            object.key: rung!.infoOf(object),
      };
      final page = mergePageKeys(
        current: current.keys,
        scanned: found?.scanned.map((object) => object.key) ?? const [],
        probed: found?.probed.map((object) => object.key) ?? const [],
        limit: limit,
      );
      return ListPage(
        entries: [
          for (final key in page.keys)
            current[key] ??
                ObjectEntry(
                  key: key,
                  storedBytes: oldInfo[key]!.size,
                  lastModified: oldInfo[key]!.lastModified,
                  info: withInfo ? oldInfo[key] : null,
                ),
        ],
        cursor: page.cursor == null ? null : 'r${page.cursor}',
      );
    });
  }

  Stream<ObjectEntry> walk(String prefix, {bool withInfo = false}) async* {
    checkNotDisposed();
    await ensureOlder();
    String? cursor;
    do {
      final page = await listPage(
        prefix,
        cursor: cursor,
        limit: 64,
        withInfo: withInfo,
      );
      for (final entry in page.entries) {
        yield entry;
      }
      cursor = page.cursor;
    } while (cursor != null);
  }

  // ── Copy ────────────────────────────────────────────────────────────

  Future<void> _precheckDest(String destKey) async {
    final found = await _lookup(destKey);
    if (found.current != null || found.old != null) return;
    final conflict = await _conflictOf(destKey);
    if (conflict != null) {
      throw KeyConflictError(destKey, conflictsWith: conflict);
    }
  }

  /// Commits the copy at [destKey] and answers what it replaced, with the size
  /// the transaction saw there (0 for no object).
  Future<({_ParsedRecord? replaced, int before})> _commitCopiedRecord({
    required String destKey,
    required String token,
    required int size,
    required String? contentType,
    required Map<String, String> metadata,
    required DateTime writtenAt,
    required int partCount,
    required String? crc32,
    required int noted,
  }) async {
    _ParsedRecord? replaced;
    var before = 0;
    final rung = _older;
    await _write(
      [indexedDbObjectsStore, if (rung != null) ...rung.spaces],
      destKey,
      (tx) => partsKept(tx, destKey, token, partCount, noted, () {
        final objects = tx.store(indexedDbObjectsStore);
        tx.read(objects.get(destKey.toJS), (currentRaw) {
          final current = currentRaw == null
              ? null
              : _parseRecord(destKey, currentRaw);
          void place() {
            replaced = current;
            tx.put(
              indexedDbObjectsStore,
              _buildRecord(
                size: size,
                rev: newRev(),
                contentType: contentType,
                metadata: metadata,
                writtenAt: writtenAt,
                agedFrom: null,
                generation: token,
                lease: token,
                partCount: partCount,
                crc32: crc32,
                carried: Carried.none,
              ),
              destKey.toJS,
            );
          }

          if (current != null) {
            before = current.size;
            place();
            if (rung != null) rung.reapIn(tx, destKey);
            return;
          }
          void whenOld(ObjectInfo? old) {
            if (old != null) {
              before = old.size;
              place();
              rung!.removeIn(tx, destKey);
              return;
            }
            _checkKeyRuleInTx(tx, destKey, () {
              place();
              if (rung != null) rung.reapIn(tx, destKey);
            });
          }

          if (rung == null) {
            whenOld(null);
          } else {
            rung.recordIn(tx, destKey, whenOld);
          }
        });
      }),
      counts: !isStateKey(destKey),
    );
    return (replaced: replaced, before: before);
  }

  Future<void> copy(String sourceKey, String destKey) async {
    checkNotDisposed();
    await ensureOlder();
    final rung = _older;
    final found = await _lookup(sourceKey);
    final sourceRec = found.current;
    if (sourceRec == null) {
      final old = found.old;
      if (old == null) throw ObjectNotFoundError(sourceKey);
      final Uint8List bytes;
      try {
        bytes = old.size == 0
            ? Uint8List(0)
            : await rung!.readRange(sourceKey, start: 0, length: old.size);
      } on ObjectNotFoundError {
        // Moved under the read: a new lookup finds it in the current store.
        return copy(sourceKey, destKey);
      }
      final token = _newIncarnation();
      final letGo = await _holdWriter(token);
      var released = false;
      Future<void> releaseWriter() async {
        if (released) return;
        released = true;
        await letGo?.call();
      }

      final put = <int>[];
      try {
        await _precheckDest(destKey);
        final noted = await noteConnection(destKey);
        var partCount = 0;
        for (var offset = 0; offset < bytes.length; offset += _partSize) {
          final end = min(offset + _partSize, bytes.length);
          final piece = Uint8List.sublistView(bytes, offset, end);
          final blob = web.Blob(<web.BlobPart>[piece.toJS].toJS);
          put.add(partCount);
          await _putPartBlob(destKey, token, partCount++, blob);
        }
        await _queue.run(destKey, () async {
          final found = await _lookup(destKey);
          final before = found.current?.size ?? found.old?.size ?? 0;
          _reports.changing(destKey, before: before);
          _ParsedRecord? replaced;
          try {
            final committed = await _commitCopiedRecord(
              destKey: destKey,
              token: token,
              size: old.size,
              contentType: old.contentType,
              metadata: old.metadata,
              writtenAt: old.lastModified,
              partCount: partCount,
              crc32: null,
              noted: noted,
            );
            replaced = committed.replaced;
            _reports.changed(
              destKey,
              before: committed.before,
              after: old.size,
            );
          } catch (error, stack) {
            _reports.changed(destKey, before: before, after: before);
            Error.throwWithStackTrace(error, stack);
          }
          if (replaced != null) {
            await _sweepGeneration(destKey, replaced.generation);
          }
        });
      } catch (error, stack) {
        for (final i in put) {
          try {
            await _deletePart(destKey, token, i);
          } catch (_) {
            // The sweep removes what is left.
          }
        }
        Error.throwWithStackTrace(error, stack);
      } finally {
        await releaseWriter();
      }
      return;
    }
    final v = await pin(sourceKey);
    final token = _newIncarnation();
    final letGo = await _holdWriter(token);
    var released = false;
    Future<void> releaseWriter() async {
      if (released) return;
      released = true;
      await letGo?.call();
    }

    final put = <int>[];
    try {
      await _precheckDest(destKey);
      final noted = await noteConnection(destKey);
      for (var i = 0; i < v.parts.length; i++) {
        put.add(i);
        await _putPartBlob(
          destKey,
          token,
          i,
          await _reading(sourceKey, () => _ownedPart(v.parts[i])),
        );
      }
      await _queue.run(destKey, () async {
        final found = await _lookup(destKey);
        final before = found.current?.size ?? found.old?.size ?? 0;
        _reports.changing(destKey, before: before);
        _ParsedRecord? replaced;
        try {
          final committed = await _commitCopiedRecord(
            destKey: destKey,
            token: token,
            size: v.record.size,
            contentType: v.record.contentType,
            metadata: v.record.metadata,
            writtenAt: v.record.writtenAt,
            partCount: v.record.partCount,
            crc32: v.record.crc32,
            noted: noted,
          );
          replaced = committed.replaced;
          _reports.changed(
            destKey,
            before: committed.before,
            after: v.record.size,
          );
        } catch (error, stack) {
          _reports.changed(destKey, before: before, after: before);
          Error.throwWithStackTrace(error, stack);
        }
        await v.release();
        if (replaced != null) {
          await _sweepGeneration(destKey, replaced.generation);
        }
      });
    } catch (error, stack) {
      for (final i in put) {
        try {
          await _deletePart(destKey, token, i);
        } catch (_) {
          // The sweep removes what is left.
        }
      }
      Error.throwWithStackTrace(error, stack);
    } finally {
      await releaseWriter();
      await v.release();
    }
  }

  // ── Move ────────────────────────────────────────────────────────────

  /// Commits the move of [source] to [destKey] and answers the record it
  /// replaced there, with the size the transaction saw at [destKey].
  Future<({_ParsedRecord? replaced, int before})> _commitMovedRecord({
    required String sourceKey,
    required String destKey,
    required String token,
    required _ParsedRecord source,
    required String expectedEtag,
  }) async {
    _ParsedRecord? replaced;
    var before = 0;
    final rung = _older;
    await _write(
      [indexedDbObjectsStore, if (rung != null) ...rung.spaces],
      destKey,
      (tx) {
        final objects = tx.store(indexedDbObjectsStore);
        tx.read(objects.get(sourceKey.toJS), (sourceRaw) {
          final srcNow = sourceRaw == null
              ? null
              : _parseRecord(sourceKey, sourceRaw);
          if (srcNow == null || srcNow.etag != expectedEtag) {
            tx.fail(
              PreconditionFailedError(
                sourceKey,
                expected: expectedEtag,
                actual: srcNow?.etag,
              ),
            );
            return;
          }
          tx.read(objects.get(destKey.toJS), (destRaw) {
            final dest = destRaw == null
                ? null
                : _parseRecord(destKey, destRaw);
            void place() {
              replaced = dest;
              tx.put(
                indexedDbObjectsStore,
                _buildRecord(
                  size: source.size,
                  rev: newRev(),
                  contentType: source.contentType,
                  metadata: source.metadata,
                  writtenAt: source.writtenAt,
                  agedFrom: source.agedFrom,
                  generation: token,
                  lease: token,
                  partCount: source.partCount,
                  crc32: source.crc32,
                  carried: source.carried,
                ),
                destKey.toJS,
              );
              tx.delete(indexedDbObjectsStore, sourceKey.toJS);
              if (rung != null) rung.reapIn(tx, sourceKey);
            }

            if (dest != null) {
              before = dest.size;
              place();
              if (rung != null) rung.reapIn(tx, destKey);
              return;
            }
            void whenOld(ObjectInfo? old) {
              if (old != null) {
                before = old.size;
                place();
                rung!.removeIn(tx, destKey);
                return;
              }
              _checkKeyRuleInTx(tx, destKey, () {
                place();
                if (rung != null) rung.reapIn(tx, destKey);
              });
            }

            if (rung == null) {
              whenOld(null);
            } else {
              rung.recordIn(tx, destKey, whenOld);
            }
          });
        });
      },
      counts: !isStateKey(destKey),
    );
    return (replaced: replaced, before: before);
  }

  @override
  Future<void> move(String sourceKey, String destKey) async {
    checkNotDisposed();
    await ensureOlder();
    if (sourceKey == destKey) {
      if (await exists(sourceKey)) return;
      throw ObjectNotFoundError(sourceKey);
    }
    final rung = _older;
    final pre = await _lookup(sourceKey);
    if (pre.current == null && pre.old == null) {
      throw ObjectNotFoundError(sourceKey);
    }
    if (rung != null && pre.current == null && pre.old != null) {
      await _makeCurrent(sourceKey, rung);
    }
    for (var attempt = 0; attempt < 32; attempt++) {
      final first = await _readRecord(sourceKey);
      if (first == null) throw ObjectNotFoundError(sourceKey);
      await _precheckDest(destKey);
      final v = await pin(sourceKey);
      final token = _newIncarnation();
      final letGo = await _holdWriter(token);
      var released = false;
      Future<void> releaseWriter() async {
        if (released) return;
        released = true;
        await letGo?.call();
      }

      final put = <int>[];
      var retry = false;
      String? replacedGen;
      try {
        for (var i = 0; i < v.parts.length; i++) {
          put.add(i);
          await _putPartBlob(
            destKey,
            token,
            i,
            await _reading(sourceKey, () => _ownedPart(v.parts[i])),
          );
        }
        await _queue.runAll([sourceKey, destKey], () async {
          final sourceNow = await _readRecord(sourceKey);
          if (sourceNow == null || sourceNow.etag != v.record.etag) {
            retry = true;
            return;
          }
          final destNow = await _readRecord(destKey);
          final destBefore =
              destNow?.size ??
              (rung == null ? 0 : (await rung.recordOf(destKey))?.size ?? 0);
          final sourceSize = sourceNow.size;
          _reports.changing(destKey, before: destBefore);
          _reports.changing(sourceKey, before: sourceSize);
          _ParsedRecord? replaced;
          try {
            final committed = await _commitMovedRecord(
              sourceKey: sourceKey,
              destKey: destKey,
              token: token,
              source: sourceNow,
              expectedEtag: v.record.etag,
            );
            replaced = committed.replaced;
            _reports.changed(
              destKey,
              before: committed.before,
              after: sourceSize,
            );
            _reports.changed(sourceKey, before: sourceSize, after: 0);
          } on PreconditionFailedError {
            _reports.changed(destKey, before: destBefore, after: destBefore);
            _reports.changed(sourceKey, before: sourceSize, after: sourceSize);
            retry = true;
            return;
          } catch (error, stack) {
            _reports.changed(destKey, before: destBefore, after: destBefore);
            _reports.changed(sourceKey, before: sourceSize, after: sourceSize);
            Error.throwWithStackTrace(error, stack);
          }
          replacedGen = replaced?.generation;
        });
        await v.release();
        if (retry) {
          for (final i in put) {
            try {
              await _deletePart(destKey, token, i);
            } catch (_) {
              // The sweep removes what is left.
            }
          }
          continue;
        }
        final replacedGenNow = replacedGen;
        if (replacedGenNow != null) {
          await _sweepGeneration(destKey, replacedGenNow);
        }
        await _sweepGeneration(sourceKey, v.record.generation);
        return;
      } catch (error, stack) {
        for (final i in put) {
          try {
            await _deletePart(destKey, token, i);
          } catch (_) {
            // The sweep removes what is left.
          }
        }
        Error.throwWithStackTrace(error, stack);
      } finally {
        await releaseWriter();
        await v.release();
      }
    }
    throw WriteError(sourceKey, cause: 'the object kept changing');
  }

  // ── The older-objects host ──────────────────────────────────────────

  Future<web.IDBObjectStore> _readStoreNamed(String name, String key) async {
    final db = await _getDbToRead(key);
    return transactionOn(db, name.toJS, 'readonly').objectStore(name);
  }

  @override
  Future<web.IDBDatabase> rungDatabase(String key) => _getDbToRead(key);

  @override
  Future<T> rungWrite<T>(
    List<String> stores,
    String key,
    T Function(OldTx tx) body, {
    bool counts = false,
  }) => _write(stores, key, (tx) => body(tx), counts: counts);

  @override
  String newToken() => _newIncarnation();

  @override
  int get partSize => _partSize;

  @override
  Future<Future<void> Function()?> lockGeneration(String token) async {
    final locks = globalLockManager();
    if (locks == null) return () async {};
    return holdLock(
      locks,
      generationLockName(_databaseName, token),
      ifAvailable: true,
    );
  }

  @override
  Future<Future<void> Function()?> takeExclusive(
    String lease, {
    required bool wait,
  }) async {
    final locks = globalLockManager();
    if (locks == null) return _takeInPage(lease, wait: wait);
    final name = generationLockName(_databaseName, lease);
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

  /// The take of [lease] when the page has no lock manager: the page's own
  /// counts decide. A take that waits is woken by the last release, or ends
  /// after [keyLockWait] with the lease still held.
  Future<Future<void> Function()?> _takeInPage(
    String lease, {
    required bool wait,
  }) async {
    final entry = _leases[lease];
    if (entry == null || entry.count == 0) return () async {};
    if (!wait) return null;
    final woken = Completer<void>();
    void wake() {
      if (!woken.isCompleted) woken.complete();
    }

    entry.onIdle.add(wake);
    final timer = Timer(keyLockWait, wake);
    try {
      await debugInPageWait?.call(lease);
      await woken.future;
    } finally {
      timer.cancel();
      entry.onIdle.remove(wake);
    }
    final after = _leases[lease];
    return after == null || after.count == 0 ? () async {} : null;
  }

  @override
  Future<Future<void> Function()> holdShared(String lease) async {
    final handle = await _acquireLease(lease);
    return () => _releaseLease(handle);
  }

  @override
  Future<void> putPart(String key, String token, int index, web.Blob blob) =>
      _putPartBlob(key, token, index, blob);

  @override
  Future<Uint8List> readParts(String key, String token, int partCount) async {
    final db = await _getDbToRead(key);
    final tx = transactionOn(db, indexedDbPartsStore.toJS, 'readonly');
    final store = tx.objectStore(indexedDbPartsStore);
    final requests = [
      for (var i = 0; i < partCount; i++)
        store.get(<JSAny>[key.toJS, token.toJS, i.toJS].toJS),
    ];
    final replies = await Future.wait([
      for (final request in requests) _readRequest(request, key),
    ]);
    final builder = BytesBuilder(copy: false);
    for (var i = 0; i < replies.length; i++) {
      final raw = replies[i];
      if (raw == null || !raw.isA<JSObject>()) {
        throw CorruptedObjectError(
          key,
          cause: 'part $i missing after the move',
        );
      }
      builder.add(await _blobBytes(raw as web.Blob));
    }
    return builder.takeBytes();
  }

  @override
  Future<void> sweepGeneration(String key, String generation) =>
      _sweepGeneration(key, generation);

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
  }) => _buildRecord(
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
  void notice(String message) {
    try {
      onNotice?.call(message);
    } catch (_) {
      // A notice is told, never a reason to fail the work.
    }
  }

  // ── Volume registry ─────────────────────────────────────────────────

  /// The reserved store's key of the volume at [key].
  String _volumeRowKey(String key) => '$indexedDbVolumesKind$key';

  /// The reserved store's key of the tombstone of the database [name].
  String _tombstoneRowKey(String name) =>
      '$indexedDbVolumesKind$indexedDbTombstonePrefix$name';

  Future<_VolumeRecord> volumeCreate(
    String key,
    String Function() newName,
    VolumeForm form,
  ) async {
    _VolumeRecord? made;
    final rowKey = _volumeRowKey(key);
    await _write<void>([indexedDbReservedStore], key, (tx) {
      final store = tx.store(indexedDbReservedStore);
      tx.read(store.get(rowKey.toJS), (current) {
        if (current != null) {
          made = _parseVolumeRecord(key, current);
          return;
        }
        final fresh = (name: newName(), form: form, carried: Carried.none);
        made = fresh;
        tx.put(
          indexedDbReservedStore,
          _volumeRecord(fresh.name, fresh.form),
          rowKey.toJS,
        );
      });
    });
    return made!;
  }

  Future<_VolumeRecord?> volumeName(String key) => _reading(key, () async {
    final store = await _readStoreNamed(indexedDbReservedStore, key);
    final result = await _readRequest(store.get(_volumeRowKey(key).toJS), key);
    return result == null ? null : _parseVolumeRecord(key, result);
  });

  Future<List<String>> volumeKeys(String prefix) => _reading(prefix, () async {
    final range = keysFrom(
      _volumeRowKey(prefix.isEmpty ? '0' : prefix),
      prefix: _volumeRowKey(prefix),
    );
    final store = await _readStoreNamed(indexedDbReservedStore, prefix);
    final keys = await _readRequest(store.getAllKeys(range), prefix);
    return [
      for (final key in (keys! as JSArray<JSAny?>).toDart)
        (key! as JSString).toDart.substring(indexedDbVolumesKind.length),
    ];
  });

  Future<_VolumeRecord?> deleteVolume(String key) async {
    _VolumeRecord? deleted;
    final rowKey = _volumeRowKey(key);
    await _write<void>([indexedDbReservedStore], key, (tx) {
      final store = tx.store(indexedDbReservedStore);
      tx.read(store.get(rowKey.toJS), (current) {
        if (current == null) return;
        final found = _parseVolumeRecord(key, current);
        deleted = found;
        tx.delete(indexedDbReservedStore, rowKey.toJS);
        tx.put(
          indexedDbReservedStore,
          _tombstoneRecord(found.name, _deleteKind, found.form),
          _tombstoneRowKey(found.name).toJS,
        );
      });
    });
    return deleted;
  }

  Future<void> moveVolume(String key, String destKey) => _write<void>(
    [indexedDbReservedStore],
    key,
    (tx) {
      final store = tx.store(indexedDbReservedStore);
      final rowKey = _volumeRowKey(key);
      final destRowKey = _volumeRowKey(destKey);
      tx.read(store.get(rowKey.toJS), (current) {
        if (current == null) {
          tx.fail(ObjectNotFoundError(key));
          return;
        }
        final found = _parseVolumeRecord(key, current);
        tx.read(store.count(destRowKey.toJS), (taken) {
          final present =
              wholeNumberOf(taken?.dartify()) ?? (taken! as JSNumber).toDartInt;
          if (present > 0) {
            tx.fail(KeyConflictError(destKey, conflictsWith: destKey));
            return;
          }
          tx.delete(indexedDbReservedStore, rowKey.toJS);
          tx.put(
            indexedDbReservedStore,
            _volumeRecord(found.name, found.form, carried: found.carried),
            destRowKey.toJS,
          );
        });
      });
    },
  );

  Future<void> putTombstone(String name, String key, VolumeForm form) =>
      _write<void>([indexedDbReservedStore], key, (tx) {
        tx.put(
          indexedDbReservedStore,
          _tombstoneRecord(name, _copyKind, form),
          _tombstoneRowKey(name).toJS,
        );
      }, counts: false);

  Future<void> removeTombstone(String name) =>
      _write<void>([indexedDbReservedStore], name, (tx) {
        tx.delete(indexedDbReservedStore, _tombstoneRowKey(name).toJS);
      }, counts: false);

  Future<void> commitVolumeCopy(
    String key,
    String name,
    VolumeForm form, {
    Carried carried = Carried.none,
  }) => _write<void>([indexedDbReservedStore], key, (tx) {
    final store = tx.store(indexedDbReservedStore);
    final rowKey = _volumeRowKey(key);
    final tombstoneKey = _tombstoneRowKey(name);
    tx.read(store.count(tombstoneKey.toJS), (present) {
      final tombstones =
          wholeNumberOf(present?.dartify()) ?? (present! as JSNumber).toDartInt;
      if (tombstones == 0) {
        tx.fail(
          WriteError(
            key,
            cause:
                'the copy was removed before it committed: its '
                'tombstone is gone',
          ),
        );
        return;
      }
      tx.read(store.count(rowKey.toJS), (taken) {
        final present =
            wholeNumberOf(taken?.dartify()) ?? (taken! as JSNumber).toDartInt;
        if (present > 0) {
          tx.fail(KeyConflictError(key, conflictsWith: key));
          return;
        }
        tx.put(
          indexedDbReservedStore,
          _volumeRecord(name, form, carried: carried),
          rowKey.toJS,
        );
        tx.delete(indexedDbReservedStore, tombstoneKey.toJS);
      });
    });
  });

  Future<List<({String name, bool copy, DateTime putAt, VolumeForm form})>>
  tombstones() => _reading('', () async {
    final prefix = _tombstoneRowKey('');
    final range = keysUnder(prefix);
    final store = await _readStoreNamed(indexedDbReservedStore, '');
    final keys =
        (await _readRequest(store.getAllKeys(range), ''))! as JSArray<JSAny?>;
    final values =
        (await _readRequest(store.getAll(range), ''))! as JSArray<JSAny?>;
    final dartKeys = keys.toDart;
    final dartValues = values.toDart;
    final found =
        <({String name, bool copy, DateTime putAt, VolumeForm form})>[];
    for (var i = 0; i < dartKeys.length; i++) {
      final name = (dartKeys[i]! as JSString).toDart.substring(prefix.length);
      try {
        found.add(_parseTombstone(name, dartValues[i]!));
      } on CorruptedMetadataError {
        // A row of a form this build cannot read stays where it is: the sweep
        // goes on past it, and a clear removes it with the rest.
      }
    }
    return found;
  });

  Future<bool> hasTombstone(String name) => _reading('', () async {
    final store = await _readStoreNamed(indexedDbReservedStore, '');
    final count =
        (await _readRequest(store.count(_tombstoneRowKey(name).toJS), ''))!
            as JSNumber;
    return (wholeNumberOf(count.dartify()) ?? count.toDartInt) > 0;
  });

  ({String name, bool copy, DateTime putAt, VolumeForm form}) _parseTombstone(
    String name,
    JSAny record,
  ) {
    final entry = record as _VolumeIdbRecord;
    final kind = entry.kind;
    final putAt = entry.putAt;
    return (
      name: name,
      copy: kind.isA<JSString>() && (kind! as JSString).toDart == _copyKind,
      putAt: putAt.isA<JSNumber>()
          ? DateTime.fromMillisecondsSinceEpoch(
              wholeNumberOf(putAt.dartify()) ?? (putAt! as JSNumber).toDartInt,
              isUtc: true,
            )
          : DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
      form: _formOf(name, entry.form),
    );
  }

  static const String _copyKind = 'copy';
  static const String _deleteKind = 'delete';

  JSObject _volumeRecord(
    String name,
    VolumeForm form, {
    Carried carried = Carried.none,
  }) =>
      buildRecord(indexedDbVolumeRow2_0, {
            'databaseName': name,
            if (form == VolumeForm.directory) 'form': _opfsForm,
          }, carried: carried).map.jsify()
          as JSObject;

  JSObject _tombstoneRecord(String name, String kind, VolumeForm form) =>
      buildRecord(indexedDbTombstoneRow2_0, {
            'databaseName': name,
            'kind': kind,
            'putAt': _clock
                .now() // clock-ok: stamps a date
                .toUtc()
                .millisecondsSinceEpoch,
            if (form == VolumeForm.directory) 'form': _opfsForm,
          }).map.jsify()
          as JSObject;

  static VolumeForm _formOf(String key, JSAny? word) {
    if (word.isUndefinedOrNull) return VolumeForm.indexedDb;
    if (word!.isA<JSString>()) {
      final text = (word as JSString).toDart;
      if (text == _idbForm) return VolumeForm.indexedDb;
      if (text == _opfsForm) return VolumeForm.directory;
    }
    throw CorruptedMetadataError(
      key,
      cause: 'Volume registry record has an unknown form',
    );
  }

  _VolumeRecord _parseVolumeRecord(String key, JSAny record) {
    final entry = record as _VolumeIdbRecord;
    final databaseName = entry.databaseName;
    if (!databaseName.isA<JSString>()) {
      throw CorruptedObjectError(
        key,
        cause: 'Volume registry record missing databaseName',
      );
    }
    final whole = record.dartify();
    final carried = whole is Map
        ? decodeRecord(indexedDbVolumeRow2_0, {
            for (final field in whole.entries)
              if (field.key is String)
                field.key as String: wholeNumberOf(field.value) ?? field.value,
          }).carried
        : Carried.none;
    return (
      name: (databaseName! as JSString).toDart,
      form: _formOf(key, entry.form),
      carried: carried,
    );
  }

  static const String _idbForm = 'idb';
  static const String _opfsForm = 'opfs';
}
