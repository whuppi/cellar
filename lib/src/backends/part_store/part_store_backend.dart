import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:cellar/src/backends/part_store/format/part_store_format.dart';
import 'package:cellar/src/backends/part_store/part_store.dart';
import 'package:cellar/src/backends/part_store/spec_checked_part_store.dart';
import 'package:cellar/src/contract/backend_capabilities.dart';
import 'package:cellar/src/contract/capabilities/age_stamper.dart';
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
import 'package:cellar/src/format/record_check.dart';
import 'package:cellar/src/format/specs/part_store/format_1_0.dart'
    show partStoreObjectRecord1_0;
import 'package:cellar/src/foundation/clock.dart';
import 'package:cellar/src/foundation/crc32.dart';
import 'package:cellar/src/foundation/key_queue.dart';
import 'package:cellar/src/rules/error_rekeying.dart';
import 'package:cellar/src/rules/key_validation.dart';
import 'package:cellar/src/rules/write_conditions.dart';
import 'package:meta/meta.dart';

export 'format/part_store_format.dart';

const String _fVersion = 'v';
const String _fRev = 'rev';
const String _fGeneration = 'generation';
const String _fPartCount = 'partCount';
const String _fPartSize = 'partSize';
const String _fSize = 'size';
const String _fContentType = 'contentType';
const String _fMetadata = 'metadata';
const String _fWrittenAt = 'writtenAt';
const String _fAgedFrom = 'agedFrom';
const String _fCrc32 = 'crc32';

final RegExp _crcText = RegExp(r'^[0-9a-f]{8}$');

/// The engine that turns a [PartStore] into a whole [StorageBackend].
///
/// Each object is one record in the record space, naming a generation, a part
/// size and a part count, and its bytes are the parts of that generation in
/// the part space. A write puts its parts first, then commits with one
/// conditional write of the record. A replace and a delete change only the
/// record; the parts of the generation it named are removed afterwards, or by
/// the sweep. A move writes the destination's record and deletes the source's,
/// and copies no part.
class PartStoreBackend
    with DisposeGuard
    implements
        StorageBackend,
        ObjectVerifier,
        ObjectMover,
        AgeStamper,
        StoreClearer {
  /// A backend over [store].
  ///
  /// [partSize] is the largest part it writes; absent it is the store's
  /// [PartStore.maxValueBytes]. It may not exceed that limit.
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
       _conditional = store.conditions,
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

  final SpecCheckedPartStore _store;

  /// Whether the store checks conditions in its own writes.
  final bool _conditional;

  /// The largest part this engine writes.
  final int partSize;

  /// Whether every record keeps the CRC-32 of its object's bytes.
  final bool checksum;

  /// Whether a whole read is checked against the record's checksum.
  final bool verifyReads;

  final KeyQueue _queue = KeyQueue();
  final StoredBytesEmitter _reports = StoredBytesEmitter();
  final Map<String, _KeyState> _states = {};
  final Set<Future<void>> _cleanups = {};
  final Set<String> _filling = {};
  final Map<String, int> _reads = {};
  bool _closing = false;
  bool _markKnown = false;
  bool _markWritten = false;

  /// Where generations and revisions come from; a test replaces it to make
  /// two writers draw the same one.
  @visibleForTesting
  static Random random = Random.secure();

  static String _hex(int words) {
    final buffer = StringBuffer();
    for (var i = 0; i < words; i++) {
      buffer.write(
        random.nextInt(0x7fffffff).toRadixString(16).padLeft(8, '0'),
      );
    }
    return buffer.toString();
  }

  static String _newToken() => _hex(4);

  static String _newRev() => 'r${_hex(3)}';

  @override
  String get disposeLabel => 'PartStoreBackend';

  late final _PartLeftovers _leftovers = _PartLeftovers(this);

  @override
  late final BackendCapabilities capabilities = BackendCapabilities(
    volumes: null,
    mover: this,
    storedBytes: _reports,
    conditions: _conditional,
    otherWriters: null,
    verifier: this,
    materializer: null,
    persistence: null,
    leftovers: _leftovers,
    ageStamps: _conditional ? this : null,
    clearer: this,
    keyLocks: null,
    storeAccess: null,
  );

  // ── The format mark ─────────────────────────────────────────────────

  /// Reads the store's format mark once per instance. A mark of a version
  /// above this build refuses the store as newer; [create] writes the mark
  /// when it is absent.
  Future<void> _checkMark({required bool create}) async {
    if (_markKnown && (!create || _markWritten)) return;
    final rec = await _store.readRecord(partStoreFormatMarkKey);
    if (rec == null) {
      if (create) {
        try {
          await _store.writeRecord(
            partStoreFormatMarkKey,
            encodePartStoreFormatMark(born: partStoreFormatVersion),
            ifAbsent: _conditional,
          );
        } on PreconditionFailedError {
          // Another instance wrote the mark first; it is the same version.
        }
        _markWritten = true;
      }
      _markKnown = true;
      return;
    }
    decodePartStoreFormatMark(rec.value);
    _markKnown = true;
    _markWritten = true;
  }

  // ── Records ─────────────────────────────────────────────────────────

  Future<_Rec?> _readRec(String key) async {
    final PartRecord? stored;
    try {
      stored = await _store.readRecord(key);
    } on StorageError catch (error) {
      throw rekeyed(error, key);
    }
    if (stored == null) return null;
    return _parse(key, stored);
  }

  _Rec _parse(String key, PartRecord stored) {
    final Map<String, Object?> raw;
    try {
      final decoded = jsonDecode(utf8.decode(stored.value));
      if (decoded is! Map) throw const FormatException('not a map');
      raw = decoded.cast<String, Object?>();
    } on FormatException catch (error) {
      throw CorruptedObjectError(key, cause: 'unreadable record: $error');
    }
    refuseNewerPartStoreRecord(key, raw[_fVersion]);
    final decodedRecord = decodeRecord(partStoreObjectRecord1_0, raw);
    final generation = raw[_fGeneration];
    final partCount = raw[_fPartCount];
    final recordPartSize = raw[_fPartSize];
    final size = raw[_fSize];
    final writtenAt = raw[_fWrittenAt];
    final rev = raw[_fRev];
    if (generation is! String ||
        partCount is! int ||
        recordPartSize is! int ||
        size is! int ||
        writtenAt is! int ||
        rev is! String) {
      throw CorruptedObjectError(
        key,
        cause: 'the record misses a required field',
      );
    }
    final contentTypeRaw = raw[_fContentType];
    final contentType = contentTypeRaw is String ? contentTypeRaw : null;
    final metadataRaw = raw[_fMetadata];
    final metadata = <String, String>{
      if (metadataRaw is Map)
        for (final entry in metadataRaw.entries)
          '${entry.key}': '${entry.value}',
    };
    final agedRaw = raw[_fAgedFrom];
    final agedFrom = agedRaw is int
        ? DateTime.fromMicrosecondsSinceEpoch(agedRaw, isUtc: true)
        : null;
    final crcRaw = raw[_fCrc32];
    final crc32 = crcRaw is String && _crcText.hasMatch(crcRaw)
        ? int.parse(crcRaw, radix: 16)
        : null;
    return _Rec(
      key: key,
      storeRev: stored.etag,
      known: decodedRecord.known,
      carried: decodedRecord.carried,
      rev: rev,
      etag: _conditional ? rev : null,
      generation: generation,
      partCount: partCount,
      partSize: recordPartSize,
      size: size,
      contentType: contentType,
      metadata: metadata,
      writtenAt: DateTime.fromMillisecondsSinceEpoch(writtenAt, isUtc: true),
      agedFrom: agedFrom,
      crc32: crc32,
    );
  }

  Uint8List _bytesOf(BuiltRecord record) =>
      Uint8List.fromList(utf8.encode(jsonEncode(record.map)));

  /// The bytes of [rec] with [overrides] applied: its known fields as stored,
  /// and its unknown fields kept.
  Uint8List _rewritten(_Rec rec, Map<String, Object?> overrides) => _bytesOf(
    buildRecord(partStoreObjectRecord1_0, {
      ...rec.known,
      ...overrides,
    }, carried: rec.carried),
  );

  void _checkRecordSize(String key, int length) {
    final limit = _store.maxValueBytes;
    if (length <= limit) return;
    throw WriteError(
      key,
      cause:
          'the record is $length bytes, above the store limit of $limit bytes',
    );
  }

  Uint8List _newRecord(
    String key, {
    required String generation,
    required int partCount,
    required int recordPartSize,
    required int size,
    required String? contentType,
    required Map<String, String> metadata,
    required DateTime writtenAt,
    DateTime? agedFrom,
    int? crc32,
  }) {
    final bytes = _bytesOf(
      buildRecord(partStoreObjectRecord1_0, {
        _fVersion: partStoreFormatVersion,
        _fRev: _newRev(),
        _fGeneration: generation,
        _fPartCount: partCount,
        _fPartSize: recordPartSize,
        _fSize: size,
        _fContentType: contentType,
        _fMetadata: metadata,
        _fWrittenAt: writtenAt.toUtc().millisecondsSinceEpoch,
        if (agedFrom != null)
          _fAgedFrom: agedFrom.toUtc().microsecondsSinceEpoch,
        if (crc32 != null) _fCrc32: Crc32.text(crc32),
      }),
    );
    _checkRecordSize(key, bytes.length);
    return bytes;
  }

  /// Refuses a write whose record with the largest numbers could not fit the
  /// store, before any part is put.
  void _checkProjectedRecord(
    String key,
    String? contentType,
    Map<String, String> metadata,
  ) {
    final bytes = _bytesOf(
      buildRecord(partStoreObjectRecord1_0, {
        _fVersion: partStoreFormatVersion,
        _fRev: 'r${'0' * 24}',
        _fGeneration: '0' * 32,
        _fPartCount: 999999999999999,
        _fPartSize: partSize,
        _fSize: 999999999999999,
        _fContentType: contentType,
        _fMetadata: metadata,
        _fWrittenAt: 999999999999999,
        if (checksum) _fCrc32: '00000000',
      }),
    );
    if (bytes.length <= _store.maxValueBytes) return;
    throw WriteError(
      key,
      cause:
          'the record for this metadata would be ${bytes.length} bytes, '
          'above the store limit of ${_store.maxValueBytes} bytes',
    );
  }

  ObjectInfo _info(String key, _Rec rec) => ObjectInfo(
    key: key,
    size: rec.size,
    storedBytes: rec.size,
    contentType: rec.contentType,
    metadata: rec.metadata,
    lastModified: rec.writtenAt,
    encrypted: false,
    etag: rec.etag,
    agedFrom: rec.agedFrom,
  );

  // ── Holds and readers ───────────────────────────────────────────────

  Future<Future<void> Function()?> _tryExclusive(String generation) async {
    final holds = _store.holds;
    if (holds == null) return () async {};
    return holds.tryExclusive(generation);
  }

  Future<Future<void> Function()> _holdRead(String generation) async {
    final holds = _store.holds;
    if (holds == null) return () async {};
    return holds.holdRead(generation);
  }

  Future<({_Rec rec, Future<void> Function() release})> _holdRecord(
    String key,
  ) async {
    final state = _states.putIfAbsent(key, _KeyState.new);
    for (var attempt = 0; attempt < 32; attempt++) {
      final PartRecord? stored;
      try {
        stored = await _store.readRecord(key);
      } on StorageError catch (error) {
        throw rekeyed(error, key);
      }
      if (stored == null) {
        _tidy(key);
        throw ObjectNotFoundError(key);
      }
      final rec = _parse(key, stored);
      state.readers++;
      _reads[rec.generation] = (_reads[rec.generation] ?? 0) + 1;
      final Future<void> Function() holdRelease;
      try {
        holdRelease = await _holdRead(rec.generation);
      } on Object catch (error, stack) {
        state.readers--;
        _leaveRead(rec.generation);
        _tidy(key);
        Error.throwWithStackTrace(error, stack);
      }
      var released = false;
      Future<void> release() async {
        if (released) return;
        released = true;
        await holdRelease();
        state.readers--;
        _leaveRead(rec.generation);
        if (state.readers == 0 && state.owedRemovals.isNotEmpty) {
          _startCleanup(key);
        }
        _tidy(key);
      }

      final PartRecord? againStored;
      try {
        againStored = await _store.readRecord(key);
      } on StorageError catch (error) {
        throw rekeyed(error, key);
      }
      final again = againStored == null ? null : _parse(key, againStored);
      if (again != null && again.generation == rec.generation) {
        return (rec: again, release: release);
      }
      await release();
      if (again == null) throw ObjectNotFoundError(key);
    }
    _tidy(key);
    throw WriteError(key, cause: 'the object kept changing');
  }

  void _leaveRead(String generation) {
    final left = (_reads[generation] ?? 0) - 1;
    if (left <= 0) {
      _reads.remove(generation);
    } else {
      _reads[generation] = left;
    }
  }

  void _tidy(String key) {
    final state = _states[key];
    if (state != null && state.isIdle) _states.remove(key);
  }

  void _startCleanup(String key) {
    if (_closing) return;
    late final Future<void> task;
    task = _queue
        .run(key, () => _cleanupKey(key))
        .catchError((Object _) {})
        .whenComplete(() {
          _cleanups.remove(task);
          _tidy(key);
        });
    _cleanups.add(task);
  }

  Future<void> _cleanupKey(String key) async {
    final state = _states[key];
    if (_closing || state == null || state.readers > 0) return;
    final owed = Map<String, int>.of(state.owedRemovals);
    state.owedRemovals.clear();
    state.cleanupOwed = false;
    for (final entry in owed.entries) {
      await _tryRemoveGeneration(entry.key, entry.value);
    }
  }

  Future<void> _settled() async {
    while (_cleanups.isNotEmpty) {
      await Future.wait(_cleanups.toList());
    }
  }

  /// Removes the parts of [generation] when no reader and no filler holds it.
  Future<bool> _tryRemoveGeneration(String generation, int partCount) async {
    if (_filling.contains(generation)) return false;
    if ((_reads[generation] ?? 0) > 0) return false;
    final letGo = await _tryExclusive(generation);
    if (letGo == null) return false;
    try {
      if ((_reads[generation] ?? 0) > 0 || _filling.contains(generation)) {
        return false;
      }
      for (var i = 0; i < partCount; i++) {
        await _store.deletePart(generation, i);
      }
      return true;
    } finally {
      await letGo();
    }
  }

  /// Removes the parts of the generation [old] named after a change of [key]
  /// has committed. A reader of this instance, or an exclusive hold another
  /// instance keeps, leaves the parts to that reader's cleanup or the sweep.
  Future<void> _afterSwapRemove(String key, _Rec? old) async {
    if (old == null) return;
    final state = _states[key];
    if (state != null && state.readers > 0) {
      state.owedRemovals[old.generation] = old.partCount;
      state.cleanupOwed = true;
      return;
    }
    try {
      final removed = await _tryRemoveGeneration(old.generation, old.partCount);
      if (!removed && state != null) {
        state.owedRemovals[old.generation] = old.partCount;
        state.cleanupOwed = true;
        _startCleanup(key);
      }
    } on StorageError {
      final held = _states.putIfAbsent(key, _KeyState.new);
      held.owedRemovals[old.generation] = old.partCount;
      held.cleanupOwed = true;
      _startCleanup(key);
    }
  }

  // ── Write ───────────────────────────────────────────────────────────

  void _checkWriteConditions(String key, WriteOptions options) {
    if (_conditional) {
      checkConditionsExclusive(options);
    } else {
      refuseWriteConditions(key, options, runtimeType.toString());
    }
  }

  void _checkCaller(
    String key,
    _Rec? rec, {
    required bool ifAbsent,
    required String? ifMatch,
  }) {
    if (!ifAbsent && ifMatch == null) return;
    final actual = rec?.etag;
    if (ifAbsent ? rec == null : actual == ifMatch) return;
    throw PreconditionFailedError(key, expected: ifMatch, actual: actual);
  }

  Future<void> _requireFreeKey(String key) async {
    if (await _readRec(key) != null) return;
    for (final ancestor in keyAncestors(key)) {
      if (await _readRec(ancestor) != null) {
        throw KeyConflictError(key, conflictsWith: ancestor);
      }
    }
    final below = await _listAllKeys('$key/');
    if (below.isNotEmpty) {
      throw KeyConflictError(key, conflictsWith: below.first);
    }
  }

  Future<List<String>> _listAllKeys(String prefix) async {
    final keys = <String>[];
    String? cursor;
    do {
      final PartKeyPage page;
      try {
        page = await _store.listRecords(prefix, cursor: cursor, limit: 256);
      } on StorageError catch (error) {
        throw rekeyed(error, prefix);
      }
      for (final key in page.keys) {
        if (!isReservedRecordName(key)) keys.add(key);
      }
      cursor = page.cursor;
    } while (cursor != null);
    return keys;
  }

  Future<({String token, Future<void> Function() release})> _holdFill(
    String key,
  ) async {
    final state = _states.putIfAbsent(key, _KeyState.new);
    state.fills++;
    try {
      for (var draw = 0; draw < 8; draw++) {
        final token = _newToken();
        if (_filling.contains(token)) continue;
        _filling.add(token);
        Future<void> Function()? held;
        if (_store.holds != null) {
          held = await _store.holds!.tryExclusive(token);
          if (held == null) {
            _filling.remove(token);
            continue;
          }
        }
        var released = false;
        return (
          token: token,
          release: () async {
            if (released) return;
            released = true;
            try {
              await held?.call();
            } finally {
              _filling.remove(token);
              state.fills--;
              _tidy(key);
            }
          },
        );
      }
    } on Object catch (error, stack) {
      state.fills--;
      _tidy(key);
      Error.throwWithStackTrace(error, stack);
    }
    state.fills--;
    _tidy(key);
    throw WriteError(key, cause: 'no free generation');
  }

  @override
  Future<void> write(
    String key,
    Uint8List bytes, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    checkNotDisposed();
    _checkWriteConditions(key, options);
    _checkProjectedRecord(key, options.contentType, options.metadata);
    await _checkMark(create: true);
    final crc = checksum ? Crc32.of(bytes) : null;
    await _writeChunkedStream(
      key,
      contentType: options.contentType,
      metadata: options.metadata,
      agedFrom: options.agedFrom,
      ifAbsent: options.ifAbsent,
      ifMatch: options.ifMatch,
      fill: (token, put) async {
        var count = 0;
        for (var offset = 0; offset < bytes.length; offset += partSize) {
          final end = offset + partSize > bytes.length
              ? bytes.length
              : offset + partSize;
          await put(count, Uint8List.sublistView(bytes, offset, end));
          count++;
        }
        return (partCount: count, size: bytes.length, crc32: crc);
      },
    );
  }

  @override
  Future<void> writeStream(
    String key,
    Stream<List<int>> byteStream, [
    WriteOptions options = const WriteOptions(),
  ]) async {
    checkNotDisposed();
    _checkWriteConditions(key, options);
    _checkProjectedRecord(key, options.contentType, options.metadata);
    await _checkMark(create: true);
    await _writeChunkedStream(
      key,
      contentType: options.contentType,
      metadata: options.metadata,
      agedFrom: options.agedFrom,
      ifAbsent: options.ifAbsent,
      ifMatch: options.ifMatch,
      fill: (token, put) async {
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
            final remaining = partSize - buffer.length;
            final take = (chunk.length - offset) < remaining
                ? chunk.length - offset
                : remaining;
            buffer.add(chunk.sublist(offset, offset + take));
            offset += take;
            totalSize += take;
            if (buffer.length == partSize) await flush();
          }
          options.onProgress?.call(totalSize, null);
        }
        await flush();
        return (partCount: index, size: totalSize, crc32: crc?.value);
      },
    );
  }

  Future<void> _writeChunkedStream(
    String key, {
    required Future<({int partCount, int size, int? crc32})> Function(
      String token,
      Future<void> Function(int index, Uint8List bytes) put,
    )
    fill,
    required String? contentType,
    required Map<String, String> metadata,
    DateTime? agedFrom,
    bool ifAbsent = false,
    String? ifMatch,
    int? recordPartSize,
  }) async {
    if (ifAbsent || ifMatch != null) {
      _checkCaller(
        key,
        await _readRec(key),
        ifAbsent: ifAbsent,
        ifMatch: ifMatch,
      );
    }
    await _requireFreeKey(key);
    final (token: token, release: release) = await _queue.run(
      key,
      () => _holdFill(key),
    );
    final putIndexes = <int>[];
    var landed = false;
    try {
      final written = await fill(token, (index, bytes) async {
        putIndexes.add(index);
        try {
          await _store.putPart(token, index, bytes);
        } on StorageError catch (error) {
          throw rekeyed(error, key);
        }
      });
      await _queue.run(key, () async {
        for (var round = 0; round < 32; round++) {
          final replaced = await _readRec(key);
          _checkCaller(key, replaced, ifAbsent: ifAbsent, ifMatch: ifMatch);
          final bytes = _newRecord(
            key,
            generation: token,
            partCount: written.partCount,
            recordPartSize: recordPartSize ?? partSize,
            size: written.size,
            contentType: contentType,
            metadata: metadata,
            writtenAt: systemClock.now().toUtc(),
            agedFrom: agedFrom,
            crc32: written.crc32,
          );
          final before = replaced?.size ?? 0;
          _reports.changing(key, before: before);
          try {
            if (_conditional) {
              await _store.writeRecord(
                key,
                bytes,
                ifRev: replaced?.storeRev,
                ifAbsent: replaced == null,
              );
            } else {
              await _store.writeRecord(key, bytes);
            }
          } on PreconditionFailedError catch (error, stack) {
            _reports.changed(key, before: before, after: before);
            if (error.key != key) Error.throwWithStackTrace(error, stack);
            continue;
          } on StorageError catch (error) {
            _reports.changed(key, before: before, after: before);
            throw rekeyed(error, key);
          } on Object catch (error, stack) {
            _reports.changed(key, before: before, after: before);
            Error.throwWithStackTrace(error, stack);
          }
          landed = true;
          _reports.changed(key, before: before, after: written.size);
          await _afterSwapRemove(key, replaced);
          return;
        }
        throw WriteError(key, cause: 'the object kept changing');
      });
    } finally {
      if (!landed) {
        for (final index in putIndexes) {
          try {
            await _store.deletePart(token, index);
          } on Object {
            // Garbage, removed by the sweep.
          }
        }
      }
      await release();
    }
  }

  // ── Read ────────────────────────────────────────────────────────────

  Future<Uint8List> _readPart(String key, _Rec rec, int index) async {
    final Uint8List? bytes;
    try {
      bytes = await _store.readPart(rec.generation, index);
    } on StorageError catch (error) {
      throw rekeyed(error, key);
    }
    if (bytes != null) return bytes;
    final now = await _readRec(key);
    if (now == null || now.generation != rec.generation) {
      throw ObjectNotFoundError(key);
    }
    throw CorruptedObjectError(
      key,
      cause: 'Missing part $index referenced by record',
    );
  }

  void _expectChecksum(String key, int kept, int actual) {
    if (actual == kept) return;
    throw CorruptedObjectError(
      key,
      cause:
          'the stored bytes have CRC-32 ${Crc32.text(actual)}, but the '
          'checksum kept with the object is ${Crc32.text(kept)}',
    );
  }

  @override
  Future<Uint8List> read(String key) async {
    checkNotDisposed();
    await _checkMark(create: false);
    final held = await _holdRecord(key);
    try {
      final rec = held.rec;
      final builder = BytesBuilder(copy: false);
      for (var i = 0; i < rec.partCount; i++) {
        builder.add(await _readPart(key, rec, i));
      }
      final bytes = builder.takeBytes();
      final kept = rec.crc32;
      if (verifyReads && kept != null) {
        _expectChecksum(key, kept, Crc32.of(bytes));
      }
      return bytes;
    } finally {
      await held.release();
    }
  }

  @override
  Stream<List<int>> readStream(String key) async* {
    checkNotDisposed();
    await _checkMark(create: false);
    final held = await _holdRecord(key);
    try {
      final rec = held.rec;
      final kept = verifyReads ? rec.crc32 : null;
      final crc = kept == null ? null : Crc32();
      for (var i = 0; i < rec.partCount; i++) {
        final part = await _readPart(key, rec, i);
        crc?.add(part);
        yield part;
      }
      if (kept != null) _expectChecksum(key, kept, crc!.value);
    } finally {
      await held.release();
    }
  }

  @override
  Future<Uint8List> readRange(
    String key, {
    required int start,
    required int length,
  }) async {
    checkNotDisposed();
    await _checkMark(create: false);
    final held = await _holdRecord(key);
    try {
      final rec = held.rec;
      final end = (start + length).clamp(0, rec.size);
      if (end <= start) return Uint8List(0);
      final firstPart = start ~/ rec.partSize;
      final lastPart = (end - 1) ~/ rec.partSize;
      final builder = BytesBuilder(copy: false);
      for (var i = firstPart; i <= lastPart; i++) {
        final part = await _readPart(key, rec, i);
        final partStart = i * rec.partSize;
        final sliceStart = start > partStart ? start - partStart : 0;
        final sliceEnd = end < partStart + part.length
            ? end - partStart
            : part.length;
        if (sliceEnd > sliceStart) {
          builder.add(part.sublist(sliceStart, sliceEnd));
        }
      }
      return builder.takeBytes();
    } finally {
      await held.release();
    }
  }

  @override
  Future<VerifyOutcome> verify(String key) async {
    checkNotDisposed();
    await _checkMark(create: false);
    final held = await _holdRecord(key);
    try {
      final rec = held.rec;
      final kept = rec.crc32;
      if (kept == null) return VerifyOutcome.noChecksum;
      final crc = Crc32();
      for (var i = 0; i < rec.partCount; i++) {
        crc.add(await _readPart(key, rec, i));
      }
      _expectChecksum(key, kept, crc.value);
      return VerifyOutcome.verified;
    } finally {
      await held.release();
    }
  }

  // ── Metadata and presence ───────────────────────────────────────────

  @override
  Future<ObjectInfo?> head(String key) async {
    checkNotDisposed();
    await _checkMark(create: false);
    final rec = await _readRec(key);
    if (rec == null) return null;
    return _info(key, rec);
  }

  @override
  Future<bool> exists(String key) async {
    checkNotDisposed();
    await _checkMark(create: false);
    try {
      return await _store.readRecord(key) != null;
    } on StorageError catch (error) {
      throw rekeyed(error, key);
    }
  }

  @override
  Future<void> replaceMetadata(
    String key, {
    String? contentType,
    Map<String, String> metadata = const {},
    String? ifMatch,
  }) async {
    checkNotDisposed();
    if (!_conditional) {
      refuseMatchCondition(key, ifMatch, runtimeType.toString());
    }
    await _checkMark(create: false);
    await _queue.run(key, () async {
      for (var round = 0; round < 32; round++) {
        final rec = await _readRec(key);
        _checkCaller(key, rec, ifAbsent: false, ifMatch: ifMatch);
        if (rec == null) throw ObjectNotFoundError(key);
        final bytes = _rewritten(rec, {
          _fRev: _newRev(),
          _fContentType: contentType,
          _fMetadata: metadata,
        });
        _checkRecordSize(key, bytes.length);
        try {
          if (_conditional) {
            await _store.writeRecord(key, bytes, ifRev: rec.storeRev);
          } else {
            await _store.writeRecord(key, bytes);
          }
          return;
        } on PreconditionFailedError catch (error, stack) {
          if (error.key != key) Error.throwWithStackTrace(error, stack);
        } on StorageError catch (error) {
          throw rekeyed(error, key);
        }
      }
      throw WriteError(key, cause: 'the object kept changing');
    });
  }

  // ── Delete ──────────────────────────────────────────────────────────

  @override
  Future<void> delete(String key, {String? ifMatch}) async {
    checkNotDisposed();
    if (!_conditional) {
      refuseMatchCondition(key, ifMatch, runtimeType.toString());
    }
    await _checkMark(create: false);
    await _queue.run(key, () async {
      for (var round = 0; round < 32; round++) {
        final rec = await _readRec(key);
        _checkCaller(key, rec, ifAbsent: false, ifMatch: ifMatch);
        if (rec == null) return;
        final before = rec.size;
        _reports.changing(key, before: before);
        try {
          if (_conditional) {
            await _store.deleteRecord(key, ifRev: rec.storeRev);
          } else {
            await _store.deleteRecord(key);
          }
        } on PreconditionFailedError catch (error, stack) {
          _reports.changed(key, before: before, after: before);
          if (error.key != key) Error.throwWithStackTrace(error, stack);
          continue;
        } on StorageError catch (error) {
          _reports.changed(key, before: before, after: before);
          throw rekeyed(error, key);
        } on Object catch (error, stack) {
          _reports.changed(key, before: before, after: before);
          Error.throwWithStackTrace(error, stack);
        }
        _reports.changed(key, before: before, after: 0);
        await _afterSwapRemove(key, rec);
        return;
      }
      throw WriteError(key, cause: 'the object kept changing');
    });
  }

  @override
  Future<void> deletePrefix(String prefix) async {
    checkNotDisposed();
    await _checkMark(create: false);
    _reports.unknown(prefix);
    try {
      await _queue.runPrefix(prefix, () async {
        final keys = await _listAllKeys(prefix);
        for (final key in keys) {
          if (isReservedRecordName(key)) continue;
          final rec = await _readRec(key);
          if (rec == null) continue;
          try {
            if (_conditional) {
              await _store.deleteRecord(key, ifRev: rec.storeRev);
            } else {
              await _store.deleteRecord(key);
            }
          } on StorageError catch (error) {
            throw rekeyed(error, prefix);
          }
          await _afterSwapRemove(key, rec);
        }
      });
    } finally {
      _reports.unknown(prefix);
    }
  }

  /// Removes every record and part, the format mark included, without reading
  /// a record's layout; the store starts again at this build's version. A
  /// store whose mark is newer than this build is refused with
  /// [IncompatibleStoreError] before anything is removed.
  @override
  Future<void> clear() async {
    checkNotDisposed();
    await _checkMark(create: false);
    // The mark goes with the records; it is written back after them, with the
    // minor and the fields a later build wrote into it.
    final stored = await _store.readRecord(partStoreFormatMarkKey);
    final existing = stored == null
        ? null
        : decodePartStoreFormatMark(stored.value);
    _reports.unknown('');
    try {
      await _queue.runPrefix('', () async {
        String? cursor;
        do {
          final page = await _store.listRecords('', cursor: cursor, limit: 256);
          for (final key in page.keys) {
            try {
              await _store.unchecked.deleteRecord(key);
            } on StorageError catch (error) {
              throw rekeyed(error, '');
            }
          }
          cursor = page.cursor;
        } while (cursor != null);
        cursor = null;
        do {
          final page = await _store.listGenerations(cursor: cursor, limit: 256);
          for (final generation in page.keys) {
            for (var index = 0; ; index++) {
              final part = await _store.readPart(generation, index);
              if (part == null) break;
              await _store.deletePart(generation, index);
            }
          }
          cursor = page.cursor;
        } while (cursor != null);
      });
    } finally {
      _reports.unknown('');
    }
    _states.clear();
    _filling.clear();
    _reads.clear();
    _markKnown = false;
    _markWritten = false;
    if (existing != null) {
      await _store.writeRecord(
        partStoreFormatMarkKey,
        encodePartStoreFormatMark(existing: existing),
        ifAbsent: _conditional,
      );
      _markKnown = true;
      _markWritten = true;
    }
  }

  // ── List ────────────────────────────────────────────────────────────

  @override
  Future<ListPage> listPage(
    String prefix, {
    String? cursor,
    required int limit,
    bool withInfo = false,
  }) async {
    checkNotDisposed();
    validatePageLimit(limit);
    await _checkMark(create: false);
    final PartKeyPage page;
    try {
      page = await _store.listRecords(prefix, cursor: cursor, limit: limit);
    } on StorageError catch (error) {
      throw rekeyed(error, prefix);
    }
    final entries = <ObjectEntry>[];
    for (final key in page.keys) {
      if (isReservedRecordName(key)) continue;
      final rec = await _readRec(key);
      if (rec == null) continue;
      entries.add(
        ObjectEntry(
          key: key,
          storedBytes: rec.size,
          lastModified: rec.writtenAt,
          info: withInfo ? _info(key, rec) : null,
        ),
      );
    }
    return ListPage(entries: entries, cursor: page.cursor);
  }

  @override
  Stream<ObjectEntry> walk(String prefix, {bool withInfo = false}) async* {
    checkNotDisposed();
    await _checkMark(create: false);
    String? cursor;
    do {
      final page = await listPage(
        prefix,
        cursor: cursor,
        limit: 256,
        withInfo: withInfo,
      );
      for (final entry in page.entries) {
        yield entry;
      }
      cursor = page.cursor;
    } while (cursor != null);
  }

  // ── Copy and move ───────────────────────────────────────────────────

  @override
  Future<void> copy(String sourceKey, String destKey) async {
    checkNotDisposed();
    await _checkMark(create: true);
    final held = await _holdRecord(sourceKey);
    try {
      final rec = held.rec;
      await _writeChunkedStream(
        destKey,
        contentType: rec.contentType,
        metadata: rec.metadata,
        recordPartSize: rec.partSize,
        fill: (token, put) async {
          for (var i = 0; i < rec.partCount; i++) {
            await put(i, await _readPart(sourceKey, rec, i));
          }
          return (partCount: rec.partCount, size: rec.size, crc32: rec.crc32);
        },
      );
    } finally {
      await held.release();
    }
  }

  @override
  Future<void> move(String sourceKey, String destKey) async {
    checkNotDisposed();
    await _checkMark(create: true);
    await _queue.runAll([sourceKey, destKey], () async {
      for (var round = 0; round < 8; round++) {
        final source = await _readRec(sourceKey);
        if (source == null) throw ObjectNotFoundError(sourceKey);
        if (sourceKey == destKey) return;
        await _requireFreeKey(destKey);
        final destOld = await _readRec(destKey);
        final bytes = _rewritten(source, {_fRev: _newRev()});
        _checkRecordSize(destKey, bytes.length);
        final destBefore = destOld?.size ?? 0;
        _reports.changing(sourceKey, before: source.size);
        _reports.changing(destKey, before: destBefore);
        try {
          if (_conditional) {
            await _store.writeRecord(
              destKey,
              bytes,
              ifRev: destOld?.storeRev,
              ifAbsent: destOld == null,
            );
          } else {
            await _store.writeRecord(destKey, bytes);
          }
        } on PreconditionFailedError catch (error, stack) {
          _reports.changed(sourceKey, before: source.size, after: source.size);
          _reports.changed(destKey, before: destBefore, after: destBefore);
          if (error.key != destKey) Error.throwWithStackTrace(error, stack);
          continue;
        } on StorageError catch (error) {
          _reports.changed(sourceKey, before: source.size, after: source.size);
          _reports.changed(destKey, before: destBefore, after: destBefore);
          throw rekeyed(error, destKey);
        } on Object catch (error, stack) {
          _reports.changed(sourceKey, before: source.size, after: source.size);
          _reports.changed(destKey, before: destBefore, after: destBefore);
          Error.throwWithStackTrace(error, stack);
        }
        try {
          if (_conditional) {
            await _store.deleteRecord(sourceKey, ifRev: source.storeRev);
          } else {
            await _store.deleteRecord(sourceKey);
          }
        } on PreconditionFailedError {
          _reports.changed(sourceKey, before: source.size, after: source.size);
          _reports.changed(destKey, before: destBefore, after: source.size);
          await _afterSwapRemove(destKey, destOld);
          continue;
        } on StorageError catch (error) {
          _reports.changed(sourceKey, before: source.size, after: source.size);
          _reports.changed(destKey, before: destBefore, after: source.size);
          throw rekeyed(error, sourceKey);
        }
        _reports.changed(sourceKey, before: source.size, after: 0);
        _reports.changed(destKey, before: destBefore, after: source.size);
        await _afterSwapRemove(destKey, destOld);
        return;
      }
      throw WriteError(sourceKey, cause: 'the object kept changing');
    });
  }

  // ── Age stamp ───────────────────────────────────────────────────────

  @override
  Future<void> stamp(
    String key, {
    required DateTime agedFrom,
    required String ifMatch,
  }) async {
    checkNotDisposed();
    await _checkMark(create: false);
    await _queue.run(key, () async {
      for (var round = 0; round < 32; round++) {
        final rec = await _readRec(key);
        if (rec == null || rec.etag != ifMatch) {
          throw PreconditionFailedError(
            key,
            expected: ifMatch,
            actual: rec?.etag,
          );
        }
        final bytes = _rewritten(rec, {
          _fAgedFrom: agedFrom.toUtc().microsecondsSinceEpoch,
        });
        try {
          await _store.writeRecord(key, bytes, ifRev: rec.storeRev);
          return;
        } on PreconditionFailedError catch (error, stack) {
          if (error.key != key) Error.throwWithStackTrace(error, stack);
        } on StorageError catch (error) {
          throw rekeyed(error, key);
        }
      }
      throw WriteError(key, cause: 'the object kept changing');
    });
  }

  // ── Sweep ───────────────────────────────────────────────────────────

  Future<void> _sweepAll() {
    checkNotDisposed();
    final run = _sweep();
    late final Future<void> tracked;
    tracked = run.then((_) {}, onError: (Object _) {}).whenComplete(() {
      _cleanups.remove(tracked);
    });
    _cleanups.add(tracked);
    return run;
  }

  Future<Set<String>> _namedGenerations() async {
    final named = <String>{};
    for (final key in await _listAllKeys('')) {
      final rec = await _readRec(key);
      if (rec != null) named.add(rec.generation);
    }
    return named;
  }

  /// Removes the parts of generations no record names. The record set is read
  /// again after each candidate's exclusive hold is taken, so a writer that
  /// committed before releasing its hold is seen; a generation token is never
  /// reused, so no later commit can name it.
  Future<void> _sweep() async {
    await _checkMark(create: false);
    final named = await _namedGenerations();
    final generations = <String>[];
    String? cursor;
    do {
      final page = await _store.listGenerations(cursor: cursor, limit: 256);
      generations.addAll(page.keys);
      cursor = page.cursor;
    } while (cursor != null);
    final held = <(String, Future<void> Function())>[];
    try {
      for (final generation in generations) {
        if (_closing) return;
        if (named.contains(generation)) continue;
        if (_filling.contains(generation)) continue;
        if ((_reads[generation] ?? 0) > 0) continue;
        final letGo = await _tryExclusive(generation);
        if (letGo == null) continue;
        held.add((generation, letGo));
      }
      if (held.isEmpty) return;
      final namedNow = await _namedGenerations();
      for (final (generation, _) in held) {
        if (_closing) return;
        if (namedNow.contains(generation)) continue;
        if (_filling.contains(generation)) continue;
        if ((_reads[generation] ?? 0) > 0) continue;
        for (var index = 0; ; index++) {
          final part = await _store.readPart(generation, index);
          if (part == null) break;
          await _store.deletePart(generation, index);
        }
      }
    } finally {
      for (final (_, letGo) in held.reversed) {
        await letGo();
      }
    }
  }

  @override
  Future<void> dispose() async {
    _closing = true;
    await _settled();
    markDisposed();
  }
}

/// Completes when every cleanup [backend] left owed has finished. Only the
/// VM tests call it, through this library's src path.
@visibleForTesting
Future<void> partStoreSettled(PartStoreBackend backend) => backend._settled();

/// The sweeper the engine offers as `capabilities.leftovers`.
final class _PartLeftovers implements LeftoverSweeper {
  _PartLeftovers(this._backend);

  final PartStoreBackend _backend;

  @override
  Future<void> sweep({DateTime? deletionNow}) => _backend._sweepAll();
}

final class _Rec {
  _Rec({
    required this.key,
    required this.storeRev,
    required this.known,
    required this.carried,
    required this.rev,
    required this.etag,
    required this.generation,
    required this.partCount,
    required this.partSize,
    required this.size,
    required this.contentType,
    required this.metadata,
    required this.writtenAt,
    required this.agedFrom,
    required this.crc32,
  });

  final String key;
  final String? storeRev;
  final Map<String, Object?> known;

  /// The fields of the stored record this build does not know.
  final Carried carried;
  final String rev;

  /// The etag the engine exposes, or null when its store has no conditions.
  final String? etag;
  final String generation;
  final int partCount;
  final int partSize;
  final int size;
  final String? contentType;
  final Map<String, String> metadata;
  final DateTime writtenAt;
  final DateTime? agedFrom;
  final int? crc32;
}

final class _KeyState {
  int readers = 0;
  int fills = 0;
  final Map<String, int> owedRemovals = {};
  bool cleanupOwed = false;

  bool get isIdle => readers == 0 && fills == 0 && owedRemovals.isEmpty;
}
