import 'dart:async';
import 'dart:typed_data';

import 'package:cellar/backend.dart';
import 'package:cellar/src/rules/key_validation.dart' show isStateKey;

import 'hold.dart';

/// A [ForwardingBackend] that fails on purpose and lets a test act at a
/// chosen moment, to prove what a layer above leaves behind.
class FaultyBackend extends ForwardingBackend implements ObjectMaterializer {
  FaultyBackend(super.inner);

  /// What a [ForwardingBackend] offers, and the handles this class makes.
  @override
  BackendCapabilities get capabilities => _capabilities;

  late final BackendCapabilities _capabilities = BackendCapabilities(
    volumes: null,
    mover: null,
    storedBytes: null,
    conditions: inner.capabilities.conditions,
    encryption: inner.capabilities.encryption,
    otherWriters: null,
    verifier: null,
    materializer: this,
    persistence: null,
    leftovers: null,
    ageStamps: inner.capabilities.ageStamps,
    clearer: null,
    keyLocks: null,
    storeAccess: null,
  );

  int _writes = 0;
  int _deletes = 0;
  int _reads = 0;
  int? _failWriteAt;
  int? _failDeleteAt;
  int? _failReadAt;
  int _lists = 0;
  int? _failListAt;
  bool _failReplaceMetadata = false;
  bool _failMaterialize = false;

  /// The key of every [write] that reached this backend, in order.
  final List<String> writtenKeys = [];

  /// Every prefix a [deletePrefix] call was made with.
  final List<String> deletedPrefixes = [];

  /// Whether every [write] that carries a condition fails it, as a store
  /// that another writer keeps changing does.
  bool failConditionalWrites = false;

  /// How many writes failed their condition because of
  /// [failConditionalWrites].
  int failedConditionalWrites = 0;

  Hold? _deleteHold;
  Hold? _writeHold;
  Hold? _readHold;
  Hold? _readRangeHold;
  Hold? _deletePrefixHold;
  Hold? _replaceMetadataHold;

  /// Holds the next [read] of a record whose key [matches] open, before it
  /// reads anything: `reached` completes when the call has arrived, and the
  /// read goes on when `release` is called.
  Hold holdNextRead(bool Function(String key) matches) =>
      _readHold = Hold(matches);

  /// Holds the next [readRange] open, as [holdNextRead] does a read.
  Hold holdNextReadRange() => _readRangeHold = Hold();

  /// Holds the next [delete] of a record whose key [matches] open, before it
  /// changes anything.
  Hold holdNextDelete(bool Function(String key) matches) =>
      _deleteHold = Hold(matches);

  /// Holds the next [write] of a record whose key [matches] open, after its
  /// failures are decided and before it changes anything.
  Hold holdNextWrite(bool Function(String key) matches) =>
      _writeHold = Hold(matches);

  /// Holds the next [deletePrefix] open before it removes anything.
  Hold holdNextDeletePrefix() => _deletePrefixHold = Hold();

  int _replaceMetadataArrivals = 0;

  /// Holds the next [replaceMetadata] open, as [holdNextRead] does a read.
  /// `arrivals` counts the [replaceMetadata] calls that have arrived since,
  /// the held one included.
  ({Hold hold, int Function() arrivals}) holdNextReplaceMetadata() {
    final hold = _replaceMetadataHold = Hold();
    final base = _replaceMetadataArrivals;
    return (hold: hold, arrivals: () => _replaceMetadataArrivals - base);
  }

  Hold? _writeStreamEndHold;
  int _writeStreamArrivals = 0;
  Completer<void>? _writeStreamSecondArrival;
  int _writeStreamSecondBase = 0;

  /// Holds the next [writeStream] open after the inner backend has stored the
  /// object and before the call returns. `secondArrival` completes when a
  /// second [writeStream] call has arrived at this backend since.
  ({Hold hold, Future<void> secondArrival}) holdNextWriteStreamEnd() {
    final hold = _writeStreamEndHold = Hold();
    final second = Completer<void>();
    _writeStreamSecondArrival = second;
    _writeStreamSecondBase = _writeStreamArrivals;
    return (hold: hold, secondArrival: second.future);
  }

  bool Function(String key)? _failWriteOf;

  /// Fails the next [write] of a record whose key [matches] with a
  /// [WriteError] that stores nothing.
  void failNextWriteOf(bool Function(String key) matches) =>
      _failWriteOf = matches;

  /// Fails the [n]th [write] or [writeStream] from now on (1 is the next
  /// one) with a [WriteError] that stores nothing.
  void failWriteAt(int n) {
    _writes = 0;
    _failWriteAt = n;
  }

  /// Fails the [n]th [delete] or [deletePrefix] from now on (1 is the next
  /// one) with a [WriteError] that removes nothing.
  void failDeleteAt(int n) {
    _deletes = 0;
    _failDeleteAt = n;
  }

  /// Fails the [n]th [read] from now on (1 is the next one) with a
  /// [ReadError].
  void failReadAt(int n) {
    _reads = 0;
    _failReadAt = n;
  }

  /// Fails the [n]th page of a listing from now on (1 is the next one)
  /// with a [ReadError] naming the prefix.
  void failListAt(int n) {
    _lists = 0;
    _failListAt = n;
  }

  /// Fails the next [replaceMetadata] with a [WriteError] that changes
  /// nothing.
  void failReplaceMetadata() {
    _failReplaceMetadata = true;
  }

  /// Fails the next [materialize] of an object that exists with a
  /// [WriteError], as a copy of the object that a full disk stops does.
  void failMaterialize() {
    _failMaterialize = true;
  }

  /// Stops failing.
  void heal() {
    _failMaterialize = false;
    _failWriteAt = null;
    _failDeleteAt = null;
    _failReadAt = null;
    _failListAt = null;
    _failReplaceMetadata = false;
  }

  /// Whether the armed failure has fired.
  bool get failed =>
      (_failWriteAt != null && _writes >= _failWriteAt!) ||
      (_failDeleteAt != null && _deletes >= _failDeleteAt!) ||
      (_failReadAt != null && _reads >= _failReadAt!);

  @override
  Future<Uint8List> read(String key) async {
    if (isStateKey(key)) return inner.read(key);
    _reads++;
    if (_reads == _failReadAt) throw ReadError(key, cause: 'injected');
    final hold = _readHold;
    if (hold != null && hold.matches(key)) {
      _readHold = null;
      await hold.arrive();
    }
    return inner.read(key);
  }

  @override
  Future<Uint8List> readRange(
    String key, {
    required int start,
    required int length,
  }) async {
    final hold = _readRangeHold;
    if (hold != null) {
      _readRangeHold = null;
      await hold.arrive();
    }
    return inner.readRange(key, start: start, length: length);
  }

  @override
  Future<void> replaceMetadata(
    String key, {
    String? contentType,
    Map<String, String> metadata = const {},
    String? ifMatch,
  }) async {
    _replaceMetadataArrivals++;
    if (_failReplaceMetadata) {
      _failReplaceMetadata = false;
      throw WriteError(key, cause: 'injected');
    }
    final hold = _replaceMetadataHold;
    if (hold != null) {
      _replaceMetadataHold = null;
      await hold.arrive();
    }
    await inner.replaceMetadata(
      key,
      contentType: contentType,
      metadata: metadata,
      ifMatch: ifMatch,
    );
  }

  @override
  Future<void> write(
    String key,
    Uint8List bytes, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    if (isStateKey(key)) return inner.write(key, bytes, options);
    _writes++;
    writtenKeys.add(key);
    if (_writes == _failWriteAt) throw WriteError(key, cause: 'injected');
    final failing = _failWriteOf;
    if (failing != null && failing(key)) {
      _failWriteOf = null;
      throw WriteError(key, cause: 'injected');
    }
    if (failConditionalWrites &&
        (options.ifAbsent || options.ifMatch != null)) {
      failedConditionalWrites++;
      throw PreconditionFailedError(
        key,
        expected: options.ifMatch,
        actual: 'changed-by-another',
      );
    }
    final hold = _writeHold;
    if (hold != null && hold.matches(key)) {
      _writeHold = null;
      await hold.arrive();
    }
    await inner.write(key, bytes, options);
  }

  @override
  Future<void> writeStream(
    String key,
    Stream<List<int>> byteStream, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    if (isStateKey(key)) return inner.writeStream(key, byteStream, options);
    _writes++;
    _writeStreamArrivals++;
    final second = _writeStreamSecondArrival;
    if (second != null &&
        _writeStreamArrivals - _writeStreamSecondBase >= 2 &&
        !second.isCompleted) {
      _writeStreamSecondArrival = null;
      second.complete();
    }
    if (_writes == _failWriteAt) throw WriteError(key, cause: 'injected');
    final hold = _writeStreamEndHold;
    _writeStreamEndHold = null;
    await inner.writeStream(key, byteStream, options);
    if (hold != null) await hold.arrive();
  }

  @override
  Stream<ObjectEntry> walk(String prefix, {bool withInfo = false}) {
    _lists++;
    if (_lists == _failListAt) {
      return Stream.error(ReadError(prefix, cause: 'injected'));
    }
    return inner.walk(prefix, withInfo: withInfo);
  }

  @override
  Future<ListPage> listPage(
    String prefix, {
    String? cursor,
    required int limit,
    bool withInfo = false,
  }) async {
    _lists++;
    if (_lists == _failListAt) throw ReadError(prefix, cause: 'injected');
    return inner.listPage(
      prefix,
      cursor: cursor,
      limit: limit,
      withInfo: withInfo,
    );
  }

  @override
  Future<void> copy(String sourceKey, String destKey) async {
    _writes++;
    if (_writes == _failWriteAt) throw WriteError(destKey, cause: 'injected');
    await inner.copy(sourceKey, destKey);
  }

  /// A handle on the key itself: this backend has no files. A missing key is
  /// a [ObjectNotFoundError], and an armed [failMaterialize] a [WriteError].
  @override
  Future<MaterializedFile> materialize(
    String key, {
    bool decrypt = true,
    bool privateCopy = false,
  }) async {
    if (!await inner.exists(key)) throw ObjectNotFoundError(key);
    if (_failMaterialize) {
      _failMaterialize = false;
      throw WriteError(key, cause: 'injected');
    }
    return MaterializedFile(
      path: key,
      uri: Uri.file(key),
      key: key,
      isSnapshot: false,
      dispose: () async {},
    );
  }

  /// A fill of a handle is a write: it counts as one, so [failWriteAt] stops it
  /// as it stops a write of the same count.
  @override
  Future<MaterializedFile> materializeStream(
    Stream<List<int>> stream, {
    required String key,
  }) async {
    _writes++;
    if (_writes == _failWriteAt) throw WriteError(key, cause: 'injected');
    throw UnsupportedError('FaultyBackend makes no handle of bytes');
  }

  @override
  Future<void> delete(String key, {String? ifMatch}) async {
    _deletes++;
    if (_deletes == _failDeleteAt) throw WriteError(key, cause: 'injected');
    final hold = _deleteHold;
    if (hold != null && hold.matches(key)) {
      _deleteHold = null;
      await hold.arrive();
    }
    await inner.delete(key, ifMatch: ifMatch);
  }

  @override
  Future<void> deletePrefix(String prefix) async {
    deletedPrefixes.add(prefix);
    _deletes++;
    if (_deletes == _failDeleteAt) throw WriteError(prefix, cause: 'injected');
    final hold = _deletePrefixHold;
    if (hold != null) {
      _deletePrefixHold = null;
      await hold.arrive();
    }
    await inner.deletePrefix(prefix);
  }

  @override
  Future<ObjectInfo?> head(String key) => inner.head(key);
}
