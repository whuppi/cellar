import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/src/contract/backend_capabilities.dart';
import 'package:cellar/src/contract/capabilities/age_stamper.dart';
import 'package:cellar/src/contract/capabilities/durable_point.dart';
import 'package:cellar/src/contract/capabilities/leftover_sweeper.dart';
import 'package:cellar/src/contract/dispose_guard.dart';
import 'package:cellar/src/contract/errors.dart';
import 'package:cellar/src/contract/list_page.dart';
import 'package:cellar/src/contract/object_info.dart';
import 'package:cellar/src/contract/storage_backend.dart';
import 'package:cellar/src/contract/storage_notice.dart';
import 'package:cellar/src/contract/store_access.dart';
import 'package:cellar/src/contract/write_options.dart';
import 'package:cellar/src/decorators/chunked_upgrade/chunked_key_holds.dart';
import 'package:cellar/src/decorators/chunked_upgrade/chunked_ladder.dart';
import 'package:cellar/src/decorators/chunked_upgrade/chunked_old_objects.dart';
import 'package:cellar/src/decorators/chunked_upgrade/chunked_pins.dart';
import 'package:cellar/src/decorators/chunked_upgrade/upgrade/key_changes.dart';
import 'package:cellar/src/decorators/chunked_upgrade/upgrade/old_side.dart';
import 'package:cellar/src/decorators/chunked_upgrade/upgrade/upgrade_drain.dart';
import 'package:cellar/src/decorators/chunked_upgrade/upgrade/upgrade_view.dart';
import 'package:cellar/src/decorators/chunked_upgrade/upgrade/upgrade_writes.dart';
import 'package:cellar/src/foundation/key_queue.dart';
import 'package:cellar/src/rules/reserved_metadata.dart' show metaCarriedEtag;
import 'package:meta/meta.dart';

/// The chunk owner's engine and public decorator: it serves and drains the
/// objects an old chunk stack left in a plain backend.
///
/// It shares no reader with the IndexedDB reader
/// (`lib/src/backends/indexed_db/format/from_1/indexed_db_from_1_reader.dart`),
/// because the two records are different formats:
/// - here the old records are objects in a [StorageBackend]: a manifest's
///   content type, metadata and date are the `ObjectInfo` of the manifest
///   object, and a chunk's bytes are the bytes of the object at its chunk
///   key; an IndexedDB row carries its body and fields in the row itself,
///   and a manifest row has no body;
/// - the old manifest metadata is read from `ObjectInfo.metadata`, while the
///   IndexedDB reader reads a JS row object where a missing number reads as 0;
/// - this layout takes canonical bounded chunk numbers, and the IndexedDB
///   reader accepts any digits;
/// - this engine has no database transaction: it removes old records by exact
///   key through the old backend, and hides the old record keys from the
///   current backend's listing by shape when both backends are the same
///   object.
///
/// The reader is frozen in `from_1/chunked_from_1_reader.dart` and reached
/// through `chunked_ladder.dart`; the engine writes new objects through
/// `current` and drains the old objects one at a time in the background. A
/// streamed write moves a visible old object first, then streams with no door
/// held. A
/// stack that names it compiles where the old layer stood: put the backend
/// that held the records as `oldStore` and the backend that holds objects
/// now as `current`; for a folder that was both, they are the same object.
///
/// Locks: when the old store offers `keyLocks` and both stores offer
/// `conditions`, a change of a key that has old records holds the key's change
/// lock, and each open stream of an old object holds a shared pin of its key.
/// Instances of one store (isolates, processes, tabs) then never interleave a
/// change with a move or a removal of the same key. The bytes and the commit of
/// a streamed write are the one exception: they hold no lock. When the old store
/// offers no `keyLocks`, or one of the two stores no `conditions`, the layer
/// takes no locks and is safe for one instance only: over a current store
/// without `conditions`, a move by a second instance can lose a streamed write.
/// A drain run says so once when it finds old objects.
///
/// A change that fails to take its lock leaves the store as it was: a
/// `WriteError` changes nothing, and the caller may try again. A read whose
/// shared pin cannot be taken goes on without it (see
/// `ChunkedKeyHolds.pinShared`).
///
/// Retirement: never (a store any released version wrote opens in every later
/// version).
///
/// Keep this layer in the stack for as long as anything of yours holds an etag
/// from before the drain, and for as long as the old store holds an object that
/// was not moved: without the layer nothing reads that object. While the layer
/// is in the stack, an object the drain moved keeps the etag it had. When you
/// take the layer out, that object shows the etag its new store gives it, with
/// nothing written; a call with the old etag fails with
/// `PreconditionFailedError` and changes nothing.
final class ChunkedBackendUpgrade with DisposeGuard implements StorageBackend {
  /// Serves and drains the old chunk records of `oldStore` into `current`.
  ChunkedBackendUpgrade({
    required StorageBackend oldStore,
    required StorageBackend current,
    void Function(StorageNotice notice)? onNotice,
  }) : _old = oldStore {
    _current = current;
    _onNotice = onNotice;
    offerDurablePoint(this, _UpgradePoint(_current));
    _drain.running = Future<void>.microtask(_drain.run);
  }

  late final OldSide _oldSide = OldSide(
    alone: _alone,
    old: _old,
    current: _current,
    reader: _reader,
    pins: _pins,
    holds: _holds,
  );
  late final KeyChanges _alone = KeyChanges(
    old: _old,
    reader: _reader,
    holds: _holds,
  );
  late final UpgradeView _view = UpgradeView(
    alone: _alone,
    drain: _drain,
    oldSide: _oldSide,
    current: _current,
    pins: _pins,
    doors: _doors,
    checkNotDisposed: checkNotDisposed,
    holds: _holds,
  );
  late final UpgradeDrain _drain = UpgradeDrain(
    alone: _alone,
    oldSide: _oldSide,
    current: _current,
    pins: _pins,
    finishing: _finishing,
    holds: _holds,
    doors: _doors,
    onNotice: _onNotice,
  );
  late final UpgradeWrites _writes = UpgradeWrites(
    alone: _alone,
    drain: _drain,
    oldSide: _oldSide,
    view: _view,
    current: _current,
    checkNotDisposed: checkNotDisposed,
    doors: _doors,
    reader: _reader,
    old: _old,
  );

  final StorageBackend _old;
  late final OldChunkReader _reader = openChunkedReader();
  late final StorageBackend _current;
  late final void Function(StorageNotice notice)? _onNotice;

  /// One door per key: every change of a key, and the drain's move of it, runs
  /// inside it, so a user's change and a move of the same key never interleave
  /// within this instance. A read takes no door. The bytes of a streamed write
  /// are the one exception: the caller paces them, so they flow with no door
  /// held.
  final KeyQueue _doors = KeyQueue();

  /// The pins of open streams of old objects, and the removals they owe.
  final OldPins _pins = OldPins();

  /// The key locks over the old store, when both stores can check conditions.
  late final ChunkedKeyHolds _holds = ChunkedKeyHolds(
    _old.capabilities.conditions && _current.capabilities.conditions
        ? _old.capabilities.keyLocks
        : null,
  );

  /// Removals finished after a pin ended, which [dispose] waits for.
  final Set<Future<void>> _finishing = {};

  @override
  String get disposeLabel => 'ChunkedBackendUpgrade';

  late final _UpgradeLeftovers _leftovers = _UpgradeLeftovers(this);

  /// The age stamps of the current store, or null when it keeps none.
  late final _UpgradeStamps? _ageStamps =
      switch (_current.capabilities.ageStamps) {
        final stamps? => _UpgradeStamps(this, stamps),
        null => null,
      };

  /// The worse of the two stores' access: an old store that an older build
  /// holds is a hold of this layer too.
  late final StoreAccessReporter? _storeAccess = worseStoreAccess(
    _old.capabilities.storeAccess,
    _current.capabilities.storeAccess,
  );

  @override
  late final BackendCapabilities capabilities = BackendCapabilities(
    volumes: _current.capabilities.volumes,
    mover: null,
    storedBytes: null,
    conditions: _current.capabilities.conditions,
    encryption: _current.capabilities.encryption,
    otherWriters: null,
    verifier: null,
    materializer: null,
    persistence: _current.capabilities.persistence,
    leftovers: _leftovers,
    ageStamps: _ageStamps,
    clearer: null,
    keyLocks: null,
    storeAccess: _storeAccess,
  );

  @override
  Future<void> write(
    String key,
    Uint8List bytes, [
    WriteOptions options = const WriteOptions(),
  ]) => _writes.write(key, bytes, _withoutCarriedIn(options));

  @override
  Future<void> writeStream(
    String key,
    Stream<List<int>> byteStream, [
    WriteOptions options = const WriteOptions(),
  ]) => _writes.writeStream(key, byteStream, _withoutCarriedIn(options));

  /// The options a write goes down with, without the carried name in their
  /// metadata: a map read from a raw head and written back cannot keep an old
  /// etag. A condition is named in the store's terms under the change lock
  /// (see `conditionIn`), never here.
  WriteOptions _withoutCarriedIn(WriteOptions options) {
    final metadata = _withoutCarried(options.metadata);
    if (metadata.length == options.metadata.length) return options;
    return WriteOptions(
      encrypt: options.encrypt,
      contentType: options.contentType,
      metadata: metadata,
      onProgress: options.onProgress,
      ifAbsent: options.ifAbsent,
      ifMatch: options.ifMatch,
      agedFrom: options.agedFrom,
    );
  }

  /// [metadata] without the name that carries an etag.
  Map<String, String> _withoutCarried(Map<String, String> metadata) => {
    for (final entry in metadata.entries)
      if (entry.key != metaCarriedEtag) entry.key: entry.value,
  };

  /// The object as a caller sees it: an etag a drain carried is its etag, and
  /// the name that carries it is not in its metadata.
  ObjectInfo? _seen(ObjectInfo? info) {
    if (info == null) return null;
    final carried = info.metadata[metaCarriedEtag];
    if (carried == null) return info;
    return info.copyWith(
      metadata: _withoutCarried(info.metadata),
      etag: carried,
    );
  }

  /// Reads [key] under its pin, so no chunk of the manifest that is read can
  /// go while the read runs. A read takes no door: a pin is what another
  /// instance must respect, and a rewrite of the manifest by another instance
  /// leaves the chunks of the manifest read here in place.
  @override
  Future<Uint8List> read(String key) => _view.read(key);

  @override
  Stream<List<int>> readStream(String key) => _view.readStream(key);

  @override
  Future<Uint8List> readRange(
    String key, {
    required int start,
    required int length,
  }) => _view.readRange(key, start: start, length: length);

  @override
  Future<ObjectInfo?> head(String key) async => _seen(await _view.head(key));

  @override
  Future<bool> exists(String key) async {
    checkNotDisposed();
    return _view.exists(key);
  }

  @override
  Future<void> delete(String key, {String? ifMatch}) =>
      _writes.delete(key, ifMatch: ifMatch);

  @override
  Future<void> deletePrefix(String prefix) => _writes.deletePrefix(prefix);

  @override
  Future<ListPage> listPage(
    String prefix, {
    String? cursor,
    required int limit,
    bool withInfo = false,
  }) async {
    final page = await _view.listPage(
      prefix,
      cursor: cursor,
      limit: limit,
      withInfo: withInfo,
    );
    return ListPage(
      cursor: page.cursor,
      entries: [
        for (final entry in page.entries)
          ObjectEntry(
            key: entry.key,
            storedBytes: entry.storedBytes,
            lastModified: entry.lastModified,
            info: _seen(entry.info),
          ),
      ],
    );
  }

  @override
  Stream<ObjectEntry> walk(String prefix, {bool withInfo = false}) async* {
    checkNotDisposed();
    String? cursor;
    do {
      final page = await listPage(
        prefix,
        cursor: cursor,
        limit: 1000,
        withInfo: withInfo,
      );
      for (final entry in page.entries) {
        yield entry;
      }
      cursor = page.cursor;
    } while (cursor != null);
  }

  @override
  Future<void> copy(String sourceKey, String destKey) =>
      _writes.copy(sourceKey, destKey);

  @override
  Future<void> replaceMetadata(
    String key, {
    String? contentType,
    Map<String, String> metadata = const {},
    String? ifMatch,
  }) => _writes.replaceMetadata(
    key,
    contentType: contentType,
    metadata: _withoutCarried(metadata),
    ifMatch: ifMatch,
  );

  @override
  Future<void> dispose() async {
    if (isDisposed) return;
    _drain.closing = true;
    // A fault of the program that ends the drain while this waits is thrown here,
    // and the layer is disposed all the same.
    try {
      await _drain.running;
    } finally {
      try {
        await Future.wait(_finishing.toList());
      } finally {
        markDisposed();
      }
    }
  }

  void _checkForStamps() => checkNotDisposed();
}

/// Stamps the objects of the current store. Their etags are the ones a caller
/// sees: a moved object shows the etag it had in the old layout. An object that
/// is still there has no place for a stamp and is refused as one that changed:
/// the drain moves it, and a later pass of the age rule stamps it.
final class _UpgradeStamps implements AgeStamper {
  _UpgradeStamps(this._upgrade, this._stamps);

  final ChunkedBackendUpgrade _upgrade;
  final AgeStamper _stamps;

  @override
  Future<void> stamp(
    String key, {
    required DateTime agedFrom,
    required String ifMatch,
  }) async {
    _upgrade._checkForStamps();
    final current = await _upgrade._view.currentVisible(key);
    final condition = conditionIn(current, ifMatch);
    if (current == null || condition == null) {
      throw PreconditionFailedError(key, expected: ifMatch);
    }
    try {
      await _stamps.stamp(key, agedFrom: agedFrom, ifMatch: condition);
    } on PreconditionFailedError {
      throw PreconditionFailedError(
        key,
        expected: ifMatch,
        actual: _upgrade._seen(current)?.etag,
      );
    }
  }
}

/// The sweeper this upgrade offers as `capabilities.leftovers`.
final class _UpgradeLeftovers implements LeftoverSweeper {
  _UpgradeLeftovers(this._upgrade);

  final ChunkedBackendUpgrade _upgrade;

  @override
  Future<void> sweep({DateTime? deletionNow}) async {
    await _upgrade._drain.running;
    await _upgrade._drain.again();
    // A layer that is disposed meanwhile begins no sweep of the store below. One
    // that is under way there is a call of the caller's store, not one begun
    // after the dispose, which does not wait for it.
    if (_upgrade._drain.closing) return;
    await _upgrade._current.capabilities.leftovers?.sweep(
      deletionNow: deletionNow,
    );
  }
}

/// Completes when the upgrade's first drain run has finished. Only the tests
/// call it, through this library's src path.
@visibleForTesting
Future<void> chunkedBackendUpgradeDrained(ChunkedBackendUpgrade upgrade) =>
    upgrade._drain.running;

/// The durable point of a stack of two stores. A copy into the stack lands in
/// its current store. As a source it is never known to be on the device of
/// another store: a removal may change both of its own.
final class _UpgradePoint implements DurablePoint {
  _UpgradePoint(this._current);

  final StorageBackend _current;

  @override
  Future<void> reach({required DurablePoint? source}) async =>
      durablePointOf(_current)?.reach(source: source);
}
